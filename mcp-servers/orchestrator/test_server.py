#!/usr/bin/env python3
"""Tests for the orchestrator MCP server (#3382): the 17 MCP names, and invariants 1-6.

THE SURFACE IS PINNED BY A TEST, NOT BY A DOCSTRING (S3). The owner steer of 2026-11-04 is that a tool
surface grown without approval is a **contract change**, so the surface is an assertion: any new name,
or a tool that omits one of the four MCP annotations, reddens this suite. That is the only mechanism that
makes "do not expand the surface" enforceable rather than aspirational.

EVERY TEST NAMES THE FIXTURE IT REPRODUCES, and the invariant fixtures are the six MEASURED failures of
2026-11-03 (issue #3382), not invented cases:

    I1  UNKNOWN != ZERO — three ways to fail, and the reason INSIDE `UNMEASURED(...)` must name the right
        cause. `UNMEASURED` with the wrong cause is still a lie (FALSE UNMEASURED: `gh` succeeded, the
        payload did not parse, and the caller reported 'gh failed').
    I2  an `open` issue is NEVER merged/closed/done — a `#N` MENTION is not a closure (FALSE MERGED: 7 PRs
        printed as merged, all seven `open`), a stale read is not a closure, and an unreadable issue is
        NOT "closed".
    I3  a finished lane is NEVER `dead`, and no verdict is `no-verdict` with its reason — the three
        measured finished shapes (FALSE DEATH x3: 27 turns/2 PRs, 7 files + 3 dispatches, a 383 B
        artifact + a merged PR).
    I4  every number carries its measurement time and a CORRECTLY-COMPUTED age — the future stamp is
        clamped, the unparseable one is not `0m ago` (STALE CLOCK: `as of 14:16, 0m ago` for a
        five-hour-old stamp).
    I5  `instrument_versions()` lists each wrapped module's sha256 and the server REFUSES TO START when
        one is missing — the exit-2/unreadable case is the one a naive implementation passes.
    I6  MUTATION, RED FIRST — the pre-fix line for STALE CLOCK is in git (`b54b117fc`), so the harness
        checks that blob out, requires the fixture to FAIL against it, then requires HEAD to pass.

Each case names the failure it excludes:

    S1  `initialize` names the server AND the registry's sha256 — a stale deployed copy is
        DETECTABLE, not silent (inventory invariant 5, and #3016's stale-checkout incident)
    S2  a notification is NEVER answered (answering one desynchronises a strict client)
    S3  the surface is EXACTLY the approved set (17 MCP names), and EVERY tool declares ALL FOUR
        MCP annotations — an unannotated tool is treated as destructive and open-world by default
    S4  `lane.list` answers the five questions the fleet could not ask on 2026-11-04
    S5  `lane.show` on a stale heartbeat with no terminal record reports EXPIRED, and the reason cites
        the numbers it was derived from
    S6  an unknown id is `not_found` + `isError` — a LOOKUP outcome, never one of the four states
    S7  an unreadable registry is UNMEASURED, never `counts = {RUNNING: 0}`
    S8  unknown method / unknown tool are JSON-RPC errors, not silence
    S9  one malformed line does not kill the session — the next request is still answered
    S10 THE SERVER WRITES NOTHING: the registry's refs are byte-identical after a full session
    S11 the MCP's payload is the CLI's payload — ONE builder (`list_payload`), not a hand-copied twin
    S12 `lane.list` applies the filters it advertises (it used to ignore them entirely and answer a
        WIDER population, unlabelled)
    S13 `lane.show` refuses to assert NOT-FOUND from a PARTIAL (local-only) read
    S14 an illegal `state` filter is a tool ERROR, never a confident `counts = 0`
    S21 `fleet.branch_watch` (#4340) is ONE tool with a read-only arm and a mutating arm: `--read-only`
        still ANSWERS `status` and refuses only `notify`, and `repo` is never implicit
S22 `owner_question` (#4897) is ONE unified tool with `triage` / `submit_brief` / `status`:
        deterministic trivial -> AUTO_DO, guarded -> HUMAN_APPROVAL with 3-part AX capable brief
        validation, degraded classifier -> loud DEGRADED_UNSCORED receipt, status transitions.
"""

# The surface pin lives in `server.APPROVED_SURFACE`; it is restated here ON PURPOSE so that changing the
# server without changing this file is impossible (a pin read from the artefact it pins pins nothing).
APPROVED = [
    "lane.list", "lane.show", "lane.artifact", "fleet.census", "pr.queue", "claim.check",
    "claim.acquire", "claim.renew", "claim.release",
    "lane.dispatch", "box.exec", "pr.review_record", "pr.closure_audit", "fleet.reminder",
    "fleet.beat_checkpoint", "fleet.branch_watch", "owner_question",
]
READ_ONLY_NAMES = ["lane.list", "lane.show", "lane.artifact", "fleet.census", "pr.queue", "claim.check",
                   "pr.review_record", "pr.closure_audit"]
import importlib.util
import io
import json
import math
import os
import shlex
import re
import shutil
import subprocess
import sys

import pytest

_HERE = os.path.dirname(os.path.abspath(__file__))
_SERVER = os.path.join(_HERE, "server.py")
_REGISTRY = os.path.abspath(os.path.join(_HERE, "..", "..", "scripts", "orchestrator-harness",
                                         "lane_registry.py"))


def _load(path, name):
    spec = importlib.util.spec_from_file_location(name, path)
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


@pytest.fixture()
def env(tmp_path, monkeypatch):
    """A hermetic fleet: bare `origin`, a registry repo whose origin is it, and an isolated state root."""
    origin = tmp_path / "origin.git"
    subprocess.run(["git", "init", "-q", "--bare", str(origin)], check=True)
    repo = tmp_path / "hub"
    repo.mkdir()
    subprocess.run(["git", "-C", str(repo), "init", "-q"], check=True)
    subprocess.run(["git", "-C", str(repo), "remote", "add", "origin", str(origin)], check=True)

    monkeypatch.setenv("LANE_REGISTRY_STATE", str(tmp_path / "state"))
    monkeypatch.setenv("LANE_REGISTRY_LOCAL", str(tmp_path / "state" / "lanes"))
    monkeypatch.setenv("LANE_REGISTRY_GIT", str(tmp_path / "state" / "work.git"))
    monkeypatch.setenv("LANE_REGISTRY_CACHE", str(tmp_path / "state" / "cache-root"))
    monkeypatch.setenv("LANE_REGISTRY_REPO", str(repo))
    monkeypatch.setenv("LANE_REGISTRY_PY", _REGISTRY)
    monkeypatch.delenv("AGENT_INFRA_PATH", raising=False)
    return _load(_REGISTRY, "lane_registry_for_mcp_tests"), origin, repo, tmp_path


def rpc(registry_mod, requests, mod=None):
    """Drive the real `serve()` loop over a pipe. Returns the parsed responses, one per answer.

    `mod` lets a test drive the SAME module object it monkeypatched — a fresh `_load` would carry the
    patch on a module nobody serves.
    """
    server = mod or _load(_SERVER, "orchestrator_mcp_under_test")
    stdin = io.StringIO("\n".join(json.dumps(r) if not isinstance(r, str) else r for r in requests) + "\n")
    stdout = io.StringIO()
    server.serve(stdin, stdout)
    out = []
    for line in stdout.getvalue().splitlines():
        if line.strip():
            out.append(json.loads(line))
    return out


def _raw_rpc(mod, requests):
    """Drive `serve()` and return the raw outbound JSON-RPC lines (for byte-length pins)."""
    stdin = io.StringIO("\n".join(json.dumps(r) if not isinstance(r, str) else r for r in requests) + "\n")
    stdout = io.StringIO()
    mod.serve(stdin, stdout)
    return [line for line in stdout.getvalue().splitlines() if line.strip()]


def call(registry_mod, name, arguments=None, mod=None):
    resp = rpc(registry_mod, [{"jsonrpc": "2.0", "id": 7, "method": "tools/call",
                               "params": {"name": name, "arguments": arguments or {}}}], mod=mod)[0]
    assert "result" in resp, resp
    payload = json.loads(resp["result"]["content"][0]["text"])
    return resp["result"]["isError"], payload


def seed(registry_mod, origin, **kw):
    argv = ["start", "--remote", str(origin), "--kind", "lane", "--tag", str(kw.pop("tag", "1"))]
    for flag, value in kw.items():
        argv += ["--%s" % flag.replace("_", "-"), str(value)]
    import contextlib
    with contextlib.redirect_stdout(io.StringIO()), contextlib.redirect_stderr(io.StringIO()):
        rc = registry_mod.main(argv)
    assert rc == 0
    return registry_mod.new_lane_id.__self__ if False else _last_id(registry_mod)


def _last_id(mod):
    ok, _detail, records, _src = mod.read_registry(None, 20.0, allow_local_fallback=False)
    assert ok and records
    return sorted(records)[-1]


# ── S1 / S2 / S3 — the protocol and the pinned surface ────────────────────────────────────────

def test_S1_initialize_names_the_server_and_fingerprints_the_registry(env):
    mod, _origin, _repo, _tmp = env
    resp = rpc(mod, [{"jsonrpc": "2.0", "id": 1, "method": "initialize",
                      "params": {"protocolVersion": "2024-11-05", "capabilities": {},
                                 "clientInfo": {"name": "t", "version": "0"}}}])[0]
    info = resp["result"]["serverInfo"]
    assert info["name"] == "orchestrator"
    assert resp["result"]["protocolVersion"]
    assert resp["result"]["capabilities"]["tools"]
    assert len(info["registry_sha256"]) == 64, info
    assert info["registry_path"] == _REGISTRY


def test_S2_a_notification_is_never_answered(env):
    mod = env[0]
    out = rpc(mod, [{"jsonrpc": "2.0", "method": "notifications/initialized"},
                    {"jsonrpc": "2.0", "id": 2, "method": "ping"}])
    assert len(out) == 1 and out[0]["id"] == 2, out


def test_S3_the_surface_is_EXACTLY_the_approved_set_with_all_four_annotations(env):
    """Any new name, or a tool without all four annotations, is a CONTRACT CHANGE — it fails here.

    The MCP spec's defaults are pessimistic: an unannotated tool is treated as destructive,
    non-idempotent and open-world. So "omitted" is not neutral, it is the worst available reading — which
    is why the assertion is on the EXACT KEY SET and not on "some annotations exist".
    """
    mod = _load(_SERVER, "orchestrator_mcp_under_test")
    tools = rpc(env[0], [{"jsonrpc": "2.0", "id": 3, "method": "tools/list"}], mod=mod)[0]["result"]["tools"]
    names = [t["name"] for t in tools]
    assert names == APPROVED, names
    assert list(mod.APPROVED_SURFACE) == APPROVED
    assert list(mod.TOOL_NAMES) == APPROVED
    for tool in tools:
        assert tool["inputSchema"]["type"] == "object"
        annotations = tool.get("annotations")
        assert set(annotations) == {"readOnlyHint", "destructiveHint", "idempotentHint",
                                    "openWorldHint"}, (tool["name"], annotations)
        for key, value in annotations.items():
            assert isinstance(value, bool), (tool["name"], key, value)
        # a read-only tool must not name a mutating verb
        if tool["name"] in READ_ONLY_NAMES:
            assert annotations["readOnlyHint"] is True, tool["name"]
            # ⛔ AND IT IS STILL OPEN-WORLD: "read-only" is about WRITES, "open-world" is about
            # reaching OUTSIDE. Every read row here fetches from a git remote, `gh`, or a cell, so
            # `False` was the permissive half of the pair — and pinning `False` made a FUTURE CORRECT
            # value red. Pin the true one.
            assert annotations["openWorldHint"] is True, tool["name"]
            for verb in ("start", "beat", "done", "fail", "write", "delete", "push", "exec"):
                assert verb not in tool["name"], tool["name"]
    by_name = {t["name"]: t["annotations"] for t in tools}
    # ⛔ THE SPEC'S OWN EXAMPLE for `openWorldHint: true` is "a shell command" — `box.exec` IS one, so it
    # must be the most conservative row on the surface, not one of the read rows.
    assert by_name["box.exec"]["destructiveHint"] is True
    assert by_name["box.exec"]["openWorldHint"] is True
    assert by_name["box.exec"]["readOnlyHint"] is False
    assert by_name["lane.dispatch"]["openWorldHint"] is True
    assert by_name["lane.dispatch"]["destructiveHint"] is False       # additive: it launches, it kills none
    assert by_name["fleet.reminder"]["readOnlyHint"] is False
    assert by_name["fleet.beat_checkpoint"]["readOnlyHint"] is False
    # ⛔ `fleet.branch_watch` (#4340) IS NOT A READ TOOL — it sends to a pane in its `notify` arm — but it
    # is not DESTRUCTIVE either (worst case: one duplicate nudge and a state file), and it reaches a git
    # remote, so `openWorldHint` is true. The per-op split lives in the handler, not in the annotation.
    assert by_name["fleet.branch_watch"]["readOnlyHint"] is False
    assert by_name["fleet.branch_watch"]["destructiveHint"] is False
    assert by_name["fleet.branch_watch"]["openWorldHint"] is True


# ── S4 / S5 / S6 — the five questions ────────────────────────────────────────────────────────

def test_S4_lane_list_answers_the_five_questions(env):
    mod, origin, _repo, _tmp = env
    running = seed(mod, origin, tag="101")
    done = seed(mod, origin, tag="102")
    failed = seed(mod, origin, tag="103")
    import contextlib
    with contextlib.redirect_stdout(io.StringIO()), contextlib.redirect_stderr(io.StringIO()):
        assert mod.main(["done", "--remote", str(origin), "--lane-id", done, "--pr", "3419",
                         "--sha", "cafe1234"]) == 0
        assert mod.main(["fail", "--remote", str(origin), "--lane-id", failed,
                         "--reason", "brief-gate refused (80)"]) == 0

    is_err, payload = call(mod, "lane.list")
    assert is_err is False
    assert payload["counts"] == {"RUNNING": 1, "DONE": 1, "FAILED": 1, "EXPIRED": 0}
    assert [r["lane_id"] for r in payload["running"]] == [running]
    assert payload["oldest_unfinished"]["lane_id"] == running
    by_id = {r["lane_id"]: r for r in payload["lanes"]}
    assert {a["kind"]: a["value"] for a in by_id[done]["artifacts"]}["sha"] == "cafe1234"
    assert "brief-gate" in by_id[failed]["reason"]
    assert len(payload["registry_sha256"]) == 64
    assert payload["measured_at"] > 0


def test_S5_lane_show_reports_EXPIRED_with_the_numbers_it_derived_it_from(env):
    mod, origin, _repo, _tmp = env
    lane = seed(mod, origin, tag="999", budget="600")
    ok, _detail, records, _src = mod.read_registry(str(origin), 20.0, allow_local_fallback=False)
    assert ok
    rec = dict(records[lane])
    rec.pop("_ref", None)
    rec.pop("_sha", None)
    rec["heartbeat_at"] = int(rec["heartbeat_at"]) - 3600
    rec["lease_until"] = rec["heartbeat_at"] + int(rec["budget_s"])
    assert mod._push(rec, str(origin), 20.0)[0]

    is_err, payload = call(mod, "lane.show", {"lane_id": lane})
    assert payload["state"] == "EXPIRED", payload
    assert "lease-lapsed" in payload["state_reason"]
    assert str(rec["lease_until"]) in payload["state_reason"]
    assert is_err is False, "an EXPIRED lane is a VERDICT, not a tool error"


def test_S6_an_unknown_lane_is_not_found_and_never_a_state(env):
    mod = env[0]
    is_err, payload = call(mod, "lane.show", {"lane_id": "does-not-exist"})
    assert is_err is True
    assert payload["not_found"] == "does-not-exist"
    for state in ("RUNNING", "DONE", "FAILED", "EXPIRED"):
        assert state not in json.dumps(payload)


def test_S6b_lane_show_without_an_id_is_a_tool_error(env):
    is_err, payload = call(env[0], "lane.show", {})
    assert is_err is True and "lane_id" in payload["error"]


# ── S7 / S8 / S9 — abstentions and protocol robustness ───────────────────────────────────────

def test_S7_an_unreadable_shared_registry_is_never_a_complete_answer(env):
    """Two distinguishable failures, and NEITHER may read as "the fleet is empty".

    (a) the shared store is unreachable and THIS BOX has records  -> records returned, `local-only`,
        `isError` — a partial answer that must not be read as the fleet.
    (b) the shared store is unreachable and there are no local records either -> UNMEASURED, no counts.
    """
    mod, origin, _repo, _tmp = env
    seed(mod, origin)
    import shutil
    shutil.rmtree(origin)
    is_err, payload = call(mod, "lane.list")
    assert is_err is True, "a local-only answer is not a complete fleet answer"
    assert payload["coverage"] == "local-only", payload
    assert payload["counts"]["RUNNING"] == 1, "the records ARE returned — labelled, not withheld"

    shutil.rmtree(os.environ["LANE_REGISTRY_LOCAL"])          # …and now (b)
    is_err, payload = call(mod, "lane.list")
    assert is_err is True
    assert "UNMEASURED(" in json.dumps(payload)
    assert "counts" not in payload, payload


def test_S8_unknown_method_and_unknown_tool_are_errors_not_silence(env):
    mod = env[0]
    out = rpc(mod, [{"jsonrpc": "2.0", "id": 1, "method": "no/such"},
                    {"jsonrpc": "2.0", "id": 2, "method": "tools/call",
                     "params": {"name": "box.spawn", "arguments": {}}}])
    assert out[0]["error"]["code"] == -32601
    assert out[1]["error"]["code"] == -32602


def test_S9_a_malformed_line_does_not_kill_the_session(env):
    mod = env[0]
    out = rpc(mod, ["{ this is not json",
                    {"jsonrpc": "2.0", "id": 5, "method": "ping"}])
    assert out[0]["error"]["code"] == -32700
    assert out[1]["id"] == 5 and "result" in out[1]


# ── S10 — it is a READER ─────────────────────────────────────────────────────────────────────

def test_S10_a_full_session_writes_nothing_to_the_registry(env):
    mod, origin, _repo, _tmp = env
    lane = seed(mod, origin, tag="501")
    before = subprocess.run(["git", "ls-remote", str(origin)], capture_output=True, text=True,
                            check=True).stdout
    rpc(mod, [{"jsonrpc": "2.0", "id": 1, "method": "initialize", "params": {}},
              {"jsonrpc": "2.0", "id": 2, "method": "tools/list"},
              {"jsonrpc": "2.0", "id": 3, "method": "tools/call",
               "params": {"name": "lane.list", "arguments": {}}},
              {"jsonrpc": "2.0", "id": 4, "method": "tools/call",
               "params": {"name": "lane.show", "arguments": {"lane_id": lane}}}])
    after = subprocess.run(["git", "ls-remote", str(origin)], capture_output=True, text=True,
                           check=True).stdout
    assert before == after, "the MCP surface is READ-ONLY: only the launcher that owns a lane writes"


def test_S11_the_mcp_answers_identically_to_the_cli(env):
    """One derivation, two surfaces. A different answer from the MCP is the duplication #3382 forbids."""
    mod, origin, _repo, _tmp = env
    seed(mod, origin, tag="601")
    import contextlib
    out = io.StringIO()
    with contextlib.redirect_stdout(out), contextlib.redirect_stderr(io.StringIO()):
        assert mod.main(["list", "--remote", str(origin), "--json"]) == 0
    cli = json.loads(out.getvalue())
    _is_err, mcp = call(mod, "lane.list")
    # ⛔ THE WHOLE OBJECT, NOT THREE KEYS. Comparing `counts`/`lanes`/`oldest_unfinished` is what let a
    # hand-copied payload builder in this file drift from `cmd_list` while its docstring promised an
    # identical shape. Both surfaces now call `list_payload`; this asserts it, key by key.
    for key in ("registry_path", "registry_sha256", "instrument_sha256", "liveness",
                "liveness_requested", "liveness_source"):
        mcp.pop(key, None)
    # ⛔ AND THE `pool` DELTA IS AN MCP-SURFACE FIELD, NOT A REGISTRY ONE (#2921): `list_payload`
    # answers "which lanes hold a record", and the `pi` PROCESS census answers "which processes exist"
    # — a question the CLI's registry builder never asks, which is why an unwrapped CLI could never be
    # identical on it. Popping it here is narrow on purpose: everything the BUILDER produces is still
    # compared key by key below, so the drift this test exists for stays caught.
    mcp.pop("pool", None)
    mcp.pop("pool_requested", None)
    cli.pop("measured_at", None)
    mcp.pop("measured_at", None)
    # ⛔ THE ONLY FIELDS NORMALISED ARE THE ONES THAT ARE A FUNCTION OF *WHEN* THE READ HAPPENED. Both
    # surfaces answer from the same builder; `age_s` is computed at read time, so two reads a second
    # apart legitimately disagree there and nowhere else. Normalising anything else would weaken the
    # "one builder" assertion this test exists for.
    for blob in (cli, mcp):
        for row in blob.get("lanes", []):
            row.pop("age_s", None)
            row.pop("heartbeat_age_s", None)
        for key in ("running", "expired"):
            for row in blob.get(key, []):
                row.pop("age_s", None)
        if blob.get("oldest_unfinished"):
            blob["oldest_unfinished"].pop("age_s", None)
    diff = {}
    for key in set(cli) | set(mcp):
        if cli.get(key) == mcp.get(key):
            continue
        if key == "lanes":
            # name the FIELD, not the blob: a dict-vs-dict failure is unreadable and this assertion is
            # the one that catches a payload builder drifting.
            fields = set()
            for a, b in zip(cli.get("lanes") or [], mcp.get("lanes") or []):
                fields |= {f for f in set(a) | set(b) if a.get(f) != b.get(f)}
            diff[key] = sorted(fields)
        else:
            diff[key] = (cli.get(key), mcp.get(key))
    assert not diff, diff


def test_S12_lane_list_applies_the_filters_it_advertises(env):
    """`lane.list {state:"FAILED"}` used to answer a WIDER population than asked, with no marker.

    The MCP calls `collect`, which applied no filters (they lived in `cmd_list` only), so a caller asking
    "what failed" got the DONE and the RUNNING lane too — a filter-shaped false answer, and a divergence
    from the CLI with the same arguments. One read path, one answer, and the filter is LABELLED.
    """
    mod, origin, _repo, _tmp = env
    done = seed(mod, origin, tag="701")
    running = seed(mod, origin, tag="702")
    assert mod.main(["done", "--lane-id", done, "--pr", "8", "--remote", str(origin), "--quiet"]) == 0
    _is_err, payload = call(mod, "lane.list", {"state": "DONE"})
    assert [r["lane_id"] for r in payload["lanes"]] == [done], payload["lanes"]
    assert payload["counts"]["RUNNING"] == 0 and payload["counts"]["DONE"] == 1
    assert payload["filters"] == {"state": "DONE"}
    assert payload["oldest_unfinished"] is None
    _is_err, everything = call(mod, "lane.list", {})
    assert {r["lane_id"] for r in everything["lanes"]} == {done, running}
    assert everything["filters"] == {}


def test_S13_lane_show_refuses_to_assert_NOT_FOUND_from_a_partial_read(env, tmp_path):
    """A local-only read cannot see peer lanes, so an absent id is UNMEASURED, not "never existed"."""
    mod, origin, _repo, _tmp = env
    seed(mod, origin, tag="801")
    shutil.rmtree(origin)                                  # the shared store is gone; local copy remains
    is_err, payload = call(mod, "lane.show", {"lane_id": "nope.never.existed"})
    assert is_err, payload
    assert "not_found" not in payload and "UNMEASURED" in payload["error"], payload


def test_S14_an_illegal_filter_is_a_tool_error_not_a_confident_zero(env):
    """`lane.list {state:"BOGUS"}` answered `counts.RUNNING == 0` with `isError: false`.

    The CLI refused the same argument (argparse `choices`, exit 2), so the MCP answered a question it did
    not understand with a definite "nothing is running" — the false-clean #3382 invariant 1 forbids, on
    the surface the owner is meant to use.
    """
    mod, origin, _repo, _tmp = env
    seed(mod, origin, tag="901")
    is_err, payload = call(mod, "lane.list", {"state": "BOGUS"})
    assert is_err, payload
    assert "invalid argument" in payload["error"], payload
    assert "counts" not in payload, payload
    # …and the valid argument still answers normally.
    is_err, payload = call(mod, "lane.list", {"state": "RUNNING"})
    assert not is_err and payload["counts"]["RUNNING"] == 1, payload


def test_S15_a_local_only_show_is_an_error_too(env):
    """`lane.list` raised `isError` on `coverage != shared`; `lane.show` returned `isError:false` for a
    record read from this box's own witness — two answers to "is this complete?" on one surface."""
    mod, origin, _repo, _tmp = env
    lane = seed(mod, origin, tag="1001")
    shutil.rmtree(origin)                       # shared store gone; the local copy still answers
    is_err, payload = call(mod, "lane.show", {"lane_id": lane})
    assert payload.get("lane_id") == lane, payload
    assert is_err, payload
    assert payload["coverage"] == "local-only", payload


# ── the harness for the ten new tools: every wrapped module has an ENV SEAM ───────────────────
#
# ⛔ A TEST THAT REACHES THE LIVE FLEET IS NOT A TEST. Each stub below is a script the wrapped module's
# own runner executes through the seam `WRAPPED` declares, so what is exercised is the REAL
# `run_module` → parse → map path, with only the leaf replaced.

def server_mod(monkeypatch, **env):
    mod = _load(_SERVER, "orchestrator_mcp_under_test")
    for key, value in env.items():
        monkeypatch.setenv(key, str(value))
    monkeypatch.setenv("ORCH_MCP_STATE_DIR", os.environ.get("ORCH_MCP_STATE_DIR", ""))
    return mod


def stub(tmp_path, name, body, code=0):
    """Write an executable stub and return its path. `body` is the script; `code` its exit status."""
    path = tmp_path / name
    path.write_text("#!%s\n%s\n" % (sys.executable, body) + (
        "import sys\nsys.exit(%d)\n" % code if code else ""))
    os.chmod(path, 0o755)
    return str(path)


def stub_json(tmp_path, name, payload, code=0):
    return stub(tmp_path, name, "import json\nprint(json.dumps(%r))" % (payload,), code=code)


def one(mod, name, arguments):
    return call(None, name, arguments, mod=mod)


# ── I1 — UNKNOWN != ZERO, and the reason must name the RIGHT cause ───────────────────────────

def test_I1_a_failed_read_is_unmeasured_and_the_reason_names_the_cause(tmp_path, monkeypatch):
    """The FALSE UNMEASURED fixture: `gh` SUCCEEDED, the payload did not parse, and the caller reported
    'gh failed'. Three ways to fail, three DIFFERENT reason strings — asserting only that `UNMEASURED`
    appeared passes on the broken version, because the broken version also said `UNMEASURED`.
    """
    mod = server_mod(monkeypatch)

    # (a) the command ran and FAILED — the reason is its rc and its own stderr
    failed = stub(tmp_path, "wip_rc1.py", "import sys\nsys.stderr.write('boom: no lane table\\n')",
                  code=1)
    monkeypatch.setenv("ORCH_MCP_LANE_WIP", failed)
    is_err, payload = one(mod, "lane.artifact", {"lane": "X"})
    reason = payload["words"]["unmeasured"]
    assert is_err and "UNMEASURED(" in reason
    assert "rc=1" in reason and "boom" in reason, reason
    assert "not JSON" not in reason, "a FAILED command must not be described as a PARSE failure"

    # (b) the command SUCCEEDED and the payload did not parse — naming `rc` here is the measured lie
    bad = stub(tmp_path, "wip_notjson.py", "print('this is prose, not a payload')")
    monkeypatch.setenv("ORCH_MCP_LANE_WIP", bad)
    is_err, payload = one(mod, "lane.artifact", {"lane": "X"})
    reason = payload["words"]["unmeasured"]
    assert is_err and "not JSON" in reason, reason
    assert "rc=0" in reason and "RAN" in reason, reason
    # the only mention of failure is the one DENYING it: the reason must not read as a command failure
    assert "rc=0" in reason and "-> rc=1" not in reason and "failed:" not in reason, reason

    # (c) the command never finished — a TIMEOUT, which used to be a traceback out of the section
    ran = mod.run([sys.executable, "-c", "import time; time.sleep(5)"], timeout=0.4)
    assert ran.timed_out and ran.rc is None
    assert "timeout after 0.4s" in ran.reason(), ran.reason()
    assert "timeout" in ran.unmeasured() and sys.executable in ran.cmd, (
        ran.unmeasured(), ran.cmd)
    assert "UNMEASURED(" in ran.unmeasured()

    # (d) …and none of the three is ever a ZERO
    for reason in (payload["words"]["unmeasured"], ran.unmeasured()):
        assert not reason.endswith("0)")


def test_I1b_a_missing_module_is_a_named_abstention_not_an_empty_answer(tmp_path, monkeypatch):
    mod = server_mod(monkeypatch, ORCH_MCP_LANE_WIP=str(tmp_path / "does-not-exist.py"))
    # The resolver falls back to the repo copy, so force the seam to be the ONLY candidate FOR THIS ONE
    # MODULE — making it the only candidate for every module would (correctly) refuse to start.
    real = mod._candidate_paths
    monkeypatch.setattr(mod, "_candidate_paths",
                        lambda env, rel: [os.environ.get(env, "")] if env == "ORCH_MCP_LANE_WIP"
                        else real(env, rel))
    # ⛔ THROUGH `serve()` THIS IS THE START GATE (I5a pins that). What this case pins is the SECOND
    # line of defence: the runner's own abstention, which is what a per-tool call sees if a module
    # disappears between the gate and the call.
    payload = mod._lane_artifact(mod.Modules(), "X", {})
    assert "UNMEASURED(" in payload["words"]["unmeasured"]
    assert "not resolved" in payload["words"]["unmeasured"]


# ── I2 — an `open` issue is NEVER merged/closed/done ─────────────────────────────────────────

def _gh_stub(tmp_path, pr_payload, issue_states):
    body = """
import json, sys
args = sys.argv[1:]
if args[:2] == ['pr', 'view']:
    print(json.dumps(%r)); sys.exit(0)
if args[:2] == ['issue', 'view']:
    n = args[2]
    states = %r
    print(json.dumps({"number": int(n), "state": states.get(n, "OPEN")})); sys.exit(0)
sys.exit(2)
""" % (pr_payload, issue_states)
    return stub(tmp_path, "gh_stub.py", body)


def test_I2_a_mention_is_not_a_closure_and_an_open_issue_is_never_closed(tmp_path, monkeypatch):
    """The FALSE MERGED fixture: 7 PRs printed as merged and all seven were `open`.

    `fleet-report.py::section_p0p1` builds its "merged" list from a `#(\\d{4,5})` regex over the title,
    body and branch — so a PR that MENTIONS #5095 counts it as merged. Four fixtures, because four
    different reasons a wrong answer appears: a mention, a stale cached value, a partial response, and
    an unreadable API.
    """
    pr = {"number": 12, "state": "MERGED", "mergedAt": "2026-11-03T00:00:00Z",
          "title": "fix: also mention #5095 and #9548", "headRefName": "p0-10000",
          "body": "closes #10000. see #5095 for background.",
          "closingIssuesReferences": [{"number": 10000}]}
    # #10000 is the ONLY real closure; #5095/#9548/#10000-ish mentions must not close anything.
    monkeypatch.setenv("ORCH_MCP_GH", _gh_stub(tmp_path, pr, {"10000": "OPEN", "5095": "OPEN"}))
    mod = server_mod(monkeypatch)
    is_err, payload = one(mod, "pr.closure_audit", {"pr": 12, "repo": "o/r"})
    assert payload["closing_references"] == [10000]
    assert payload["closed"] == []
    # ⛔ THE ISSUE'S OWN RE-READ STATE DECIDES: #10000 is closed BY the PR's reference but is still OPEN,
    # so it is not closed — and the tool says so with isError.
    assert payload["still_open"] == [{"issue": 10000, "state": "OPEN"}]
    assert 5095 in payload["mentioned_but_not_closing"]
    assert 9548 in payload["mentioned_but_not_closing"]
    assert payload["mention_is_not_a_closure"] is True
    assert is_err is True, "a merge that closed nothing is not a pass"

    # …and an UNREADABLE API is not "closed": neither is it "open"
    monkeypatch.setenv("ORCH_MCP_GH", str(tmp_path / "no-such-gh"))
    is_err, payload = one(mod, "pr.closure_audit", {"pr": 12, "repo": "o/r"})
    assert is_err and "UNMEASURED(" in payload["unmeasured"]
    assert "closed" not in payload and "still_open" not in payload


# ── I3 — a finished lane is NEVER dead; no verdict is `no-verdict` with its reason ───────────

def _liveness_fixture(mod, monkeypatch, rows):
    monkeypatch.setenv("ORCH_MCP_LANE_STATUS",
                       stub_json(monkeypatch_tmp(monkeypatch), "lane_status_stub.py", rows))


def monkeypatch_tmp(monkeypatch):
    import tempfile
    d = tempfile.mkdtemp(prefix="orch-mcp-test-")
    monkeypatch.setenv("ORCH_MCP_STATE_DIR", d)
    return __import__("pathlib").Path(d)


def test_I3_a_finished_lane_is_never_dead(tmp_path, monkeypatch):
    """The FALSE DEATH x3 fixture. Three lanes that had FINISHED were reported dead and re-dispatched.

    The mapping rule that makes this impossible is not a heuristic: **a terminal RECORD decides**, and
    the process table is not consulted for it. `dead` is reachable only from `RUNNING`.
    """
    mod = server_mod(monkeypatch)
    mods = mod.Modules()
    reg = mod.Registry(mods)

    done = {"lane_id": "L-done", "state": "DONE", "heartbeat_at": 1, "budget_s": 600,
            "pid": 999999, "reason": None, "state_reason": "terminal-record",
            "artifacts": [{"kind": "pr", "value": "3419"}], "worktree": "/tmp/wt-done"}
    running_stale = {"lane_id": "L-dead", "state": "RUNNING", "heartbeat_at": 1, "budget_s": 60,
                     "pid": 999999, "worktree": "/tmp/wt-dead"}
    lv = reg.liveness
    for row, want_state, want_dead in ((done, "finished", False),):
        got = lv.read(row, [], "stub")
        assert got["state"] == want_state, got
        assert got["dead"] is want_dead, got
    # ⛔ the positive death finding is NOT `no-verdict`: it is `dead` + `dead: true` + the pending
    # owner decision, which is what §4.3 requires until §13 Q1 is answered.
    got = lv.read(running_stale, [], "stub")
    assert got["state"] == "dead", got
    assert got["dead"] is True and got["reason"] == "incarnations-absent", got
    assert "pending_owner_decision" in got and "13 Q1" in got["pending_owner_decision"]
    # …and no verdict at all is `no-verdict` WITH its reason, never `frozen`
    got = lv.read({"lane_id": "L-unread", "state": "RUNNING", "heartbeat_at": 1, "budget_s": 60,
                   "pid": 424242}, [], "stub")
    assert got["state"] in ("dead", "no-verdict"), got
    assert got["reason"], got
    assert got["state"] != "frozen" or "turn" in got["reason"], got


def test_I3b_the_liveness_axis_is_a_payload_extension_of_the_shipped_pair(tmp_path, monkeypatch):
    """`lane_status` is a DELTA on `lane.list`/`lane.show`, not a thirteenth name (decision 2).

    The tree steps are `liveness.py::evaluate`'s, and the evidence is the beat's own fleet sample — the
    step-2 CPU reader is `lane-status.py::lane_cpu_busy`, never a second sampler (inventory D7).
    """
    mod = server_mod(monkeypatch)
    mods = mod.Modules()
    reg = mod.Registry(mods)
    # ⛔ A LIVE pid AND A STALE HEARTBEAT: the pid must be a fenced HOLDER, or the ladder reads `dead`
    # before step 3 is ever reached — and a FRESH heartbeat reads `jsonl-grew` before it, because a growing
    # lane can never be dead (that ordering is a safety property, not an oversight).
    row = {"lane_id": "L1", "state": "RUNNING", "heartbeat_at": int(time_now()) - 3600,
           "budget_s": 600, "pid": os.getpid(), "worktree": "/tmp/wt1"}
    # ⛔ THE FIXTURE SPEAKS THE PRODUCER'S OWN SCHEMA. It used to pass `cpu_busy` and a BOOLEAN
    # `child_stale` — NEITHER of which `lane-status.py --json` emits. `cpu_busy` exists only as a
    # `classify()` keyword there (the row's key is `cpu`), and `child_stale` is an AGE IN SECONDS. So
    # this arm asserted that the join worked against an invented contract: it passed green over a
    # production path where step 2 was permanently UNMEASURED and step 3's veto was dropped for any
    # child older than one second. The keys here are exactly the row's.
    lane_rows = [{"ws": "WS1", "cwd": "/tmp/wt1", "cpu": True, "cpu_any": True,
                  "child": "kid-sid-1", "child_stale": 12, "child_grew": True}]
    got = reg.liveness.read(row, lane_rows, "stub", tree=True)
    assert got["state"] == "working", got          # step 3 veto: child in flight
    assert got["reason"] == "child-in-flight", got
    assert got["evidence_source"]["step2"]["cpu"] is True
    assert got["children"]["child"] == "kid-sid-1"
    assert got["children"]["via"].startswith("liveness.gather")
    vocab = list(mod.Liveness.SURFACE) + ["dead"]
    assert got["state"] in vocab


def test_I3c_the_join_reads_the_producers_real_schema(monkeypatch):
    """The step-2/3 join is pinned against `lane-status.py`'s ACTUAL row keys, not a guessed contract.

    Three defects this arm exists to catch, all measured on the pre-fix code:
      1. `cpu_busy` is not a row key (the row carries `cpu` / `cpu_any`), so step 2 was always
         `advanced=None` — permanently unmeasured — while the payload published
         `source="lane-status.py::lane_cpu_busy"`, i.e. claimed a measurement nobody took.
      2. `child_stale` is `int(time.time() - mtime)`, an AGE. `bool()` on it says "stale" for any
         child older than one second, dropping the step-3 veto the step exists to provide.
      3. An ABSENT `cpu` must abstain, never be reported as a measurement.
    """
    mod = server_mod(monkeypatch)
    mods = mod.Modules()
    reg = mod.Registry(mods)
    row = {"lane_id": "L1", "state": "RUNNING", "heartbeat_at": int(time_now()) - 3600,
           "budget_s": 600, "pid": os.getpid(), "worktree": "/tmp/wt1"}
    # (1) a FRESH child (age 12 s, far under the producer's ABANDON_S) must VETO.
    got = reg.liveness.read(row, [{"ws": "WS1", "cwd": "/tmp/wt1", "cpu": None,
                                   "child": "kid-1", "child_stale": 12}], "stub", tree=True)
    assert got["reason"] == "child-in-flight", got
    # (2) an ABANDONED child (past ABANDON_S) must NOT veto — the ladder stays free to call it wedged.
    got = reg.liveness.read(row, [{"ws": "WS1", "cwd": "/tmp/wt1", "cpu": None,
                                   "child": "kid-1", "child_stale": mod.CHILD_ABANDON_S + 1}],
                            "stub", tree=True)
    assert got["reason"] != "child-in-flight", got
    # (3) and with no `cpu` attribution the sample says UNMEASURED rather than claiming a source.
    got = reg.liveness.read(row, [{"ws": "WS1", "cwd": "/tmp/wt1"}], "stub", tree=True)
    step2 = got["evidence_source"]["step2"]
    assert step2["cpu"] is None and "UNMEASURED" in step2["unmeasured"], step2


def test_I3d_CHILD_ABANDON_S_mirrors_the_producer(monkeypatch):
    """`CHILD_ABANDON_S` is a COPY of `lane-status.py`'s `ABANDON_S`, so it is pinned against it.

    `lane-status.py` runs as a SUBPROCESS here, so the bound cannot be imported — it is re-declared,
    which means it can drift. A drifted bound is silent by construction: too small and a live child
    stops vetoing (the finding this whole step answers), too large and an abandoned record masks a
    real wedge. This arm reads the producer's own definition and reds on any difference.
    """
    import re
    src = open(os.path.join(_HERE, "..", "..", "scripts", "lane-status.py"),
               encoding="utf-8").read()
    m = re.search(r"^ABANDON_S\s*=\s*(.+?)\s*(?:#.*)?$", src, re.M)
    assert m, "lane-status.py no longer defines ABANDON_S — the mirror must be re-derived"
    expr = m.group(1)
    # Only a literal product of ints is accepted: this must not become an eval of arbitrary source.
    assert re.fullmatch(r"[0-9]+(?:\s*\*\s*[0-9]+)*", expr), (
        "ABANDON_S is no longer an int literal product: %r — re-derive the mirror by hand" % expr)
    want = 1
    for part in expr.split("*"):
        want *= int(part.strip())
    got = server_mod(monkeypatch).CHILD_ABANDON_S
    assert got == want, ("server.CHILD_ABANDON_S=%d != lane-status.py ABANDON_S=%d" % (got, want))


def time_now():
    import time
    return int(time.time())


# ── I4 — every number carries its measurement time and a correctly-computed age ─────────────

def test_I4a_a_future_stamp_is_clamped_and_never_renders_a_negative_age(tmp_path):
    """The STALE CLOCK fixture's inverse: `as of 14:16, 0m ago` for a five-hour-old stamp.

    An age that is always zero is not an age — and a NEGATIVE age (`-4m ago`) is the same defect with
    the sign flipped. `beta-progress.py` clamps at render; this pins the clamp, red-first in I6.
    """
    home = tmp_path / "home"
    (home / ".pi" / "agent" / "state").mkdir(parents=True)
    cache = home / ".pi" / "agent" / "state" / "beta-progress.json"
    future = int(time_now()) + 299
    cache.write_text(json.dumps({"ts": future, "open_prs": 3, "merged_today": 1,
                                 "p0": {"open": 2, "with_pr": 1, "without": 1},
                                 "p1": {"open": 4, "with_pr": 2, "without": 2}}))
    ran = subprocess.run([sys.executable, os.path.join(_HERE, "..", "..", "scripts",
                                                       "beta-progress.py"), "--json"],
                         capture_output=True, text=True, timeout=60,
                         env=dict(os.environ, HOME=str(home)))
    assert ran.returncode == 0, ran.stderr
    payload = json.loads(ran.stdout)
    assert payload["readable"] is True
    assert payload["age_m"] == 0, payload           # CLAMPED, never `-4`
    assert payload["measured_at"] > 0 and payload["stamp"]
    assert payload["repo"] == "daniel-ospina/tortoise"


def test_I4b_every_census_figure_carries_a_time_and_a_source(tmp_path, monkeypatch):
    mod = server_mod(monkeypatch)
    monkeypatch.setenv("ORCH_MCP_BETA_PROGRESS", stub_json(
        tmp_path, "beta.py", {"repo": "o/r", "readable": True, "measured_at": 1, "age_m": 0,
                              "stamp": "00:00", "open_prs": 1, "merged_today": 0,
                              "p0": {"open": 0, "with_pr": 0, "without": 0},
                              "p1": {"open": 0, "with_pr": 0, "without": 0}}))
    monkeypatch.setenv("ORCH_MCP_CAPACITY", stub(tmp_path, "cap.sh", "print('probe: ok')"))
    monkeypatch.setenv("ORCH_MCP_BOX_STATUS", stub(tmp_path, "box.sh", "print('harness: abc')"))
    monkeypatch.setenv("ORCH_MCP_CMUX", "")
    is_err, payload = one(mod, "fleet.census", {"repos": ["o/r"]})
    assert payload["measured_at"] > 0
    assert payload["repos"]["o/r"]["measured_at"] == 1
    for key in ("capacity", "status"):
        assert payload["box"][key]["measured_at"] > 0
        assert payload["box"][key]["source"]
    load = payload["box"]["load"]
    assert load["measured_at"] > 0 and load["source"] == "os.getloadavg()"
    assert load["platform"] in ("macos", "linux")
    # ⛔ THE PLATFORM NAMES WHICH OF THE TWO CALIBRATIONS APPLIES (inventory §10.1)
    assert load["applicable_ceiling_lpc"] in (1.2, 10.0)
    assert load["applicable_threshold_source"]
    assert "caveat" in load


# ── I5 — instrument_versions() and the START GATE ───────────────────────────────────────────

def test_I5a_missing_module_refuses_to_start_and_names_it(monkeypatch, capsys):
    """A module deleted from the deployed tree must stop the server, not degrade it.

    ⛔ The exit-2/unreadable case is the one a naive implementation passes: `unknown` treated as a pass is
    the `no-op gate` failure class, so `deployed_drift` says `unknown` and never `ok`.
    """
    mod = _load(_SERVER, "orchestrator_mcp_under_test")
    real = mod._candidate_paths

    def fake(env_name, relpath):
        if env_name == "ORCH_MCP_BETA_PROGRESS":
            return [os.path.join("/nonexistent", "beta-progress.py")]
        return real(env_name, relpath)

    monkeypatch.setattr(mod, "_candidate_paths", fake)
    import io as _io
    err = _io.StringIO()
    old = sys.stderr
    sys.stderr = err
    try:
        rc = mod.serve(_io.StringIO(""), _io.StringIO())
    finally:
        sys.stderr = old
    assert rc == 3, "invariant 5: the server REFUSES to start when a wrapped module is missing"
    text = err.getvalue()
    assert "MISSING beta_progress" in text, text
    assert "beta-progress.py" in text


def test_I5b_instrument_versions_lists_every_module_and_reports_drift_as_unknown(tmp_path,
                                                                               monkeypatch):
    mod = server_mod(monkeypatch)
    versions = mod.instrument_versions(mod.Modules())
    assert versions["ok"] is True
    keys = [row["module"] for row in versions["modules"]]
    assert keys == [row[0] for row in mod.WRAPPED]
    for row in versions["modules"]:
        assert len(row["sha256"]) == 64, row
        assert row["present"] is True
    # ⛔ the provenance half is DECLARED as `unknown`, never reported as a pass
    assert versions["deployed_drift"].startswith("unknown(")
    # a DRIFTED module is detectable: change one byte, the sha changes
    target = tmp_path / "beta.py"
    target.write_text("print('v1')\n")
    monkeypatch.setenv("ORCH_MCP_BETA_PROGRESS", str(target))
    monkeypatch.setattr(mod, "_candidate_paths",
                        lambda env, rel: [os.environ.get(env, "")] if env == "ORCH_MCP_BETA_PROGRESS"
                        else [os.path.abspath(os.path.join(_HERE, "..", "..", rel))])
    first = {r["module"]: r["sha256"] for r in mod.instrument_versions(mod.Modules())["modules"]}
    target.write_text("print('v2')\n")
    second = {r["module"]: r["sha256"] for r in mod.instrument_versions(mod.Modules())["modules"]}
    assert first["beta_progress"] != second["beta_progress"]
    assert first["lane_registry"] == second["lane_registry"]


# ── I6 — MUTATION, RED FIRST (the pre-fix blob is in git) ──────────────────────────────────

def test_I6_the_stale_clock_fixture_is_RED_against_the_pre_fix_blob(tmp_path):
    """#3 STALE CLOCK: the pre-fix line IS in git, so "fails without the fix" is an EXECUTED claim.

    `git show b54b117fc:scripts/beta-progress.py` renders `age_m = int((time.time() - ts) / 60)` with no
    clamp and no future-stamp validation — so a future stamp prints a NEGATIVE age while HEAD clamps it.
    """
    root = os.path.abspath(os.path.join(_HERE, "..", ".."))
    blob = subprocess.run(["git", "-C", root, "show", "b54b117fc:scripts/beta-progress.py"],
                          capture_output=True, text=True)
    if blob.returncode != 0:
        pytest.skip("the pre-fix blob b54b117fc is not in this clone")
    prefix = tmp_path / "prefix.py"
    prefix.write_text(blob.stdout)
    home = tmp_path / "home"
    (home / ".pi" / "agent" / "state").mkdir(parents=True)
    (home / ".pi" / "agent" / "state" / "beta-progress.json").write_text(json.dumps(
        {"ts": int(time_now()) + 299, "open_prs": 1, "merged_today": 0,
         "p0": {"open": 0, "with_pr": 0, "without": 0}, "p1": {"open": 0, "with_pr": 0, "without": 0}}))
    head = subprocess.run([sys.executable, os.path.join(root, "scripts", "beta-progress.py")],
                          capture_output=True, text=True, timeout=60,
                          env=dict(os.environ, HOME=str(home)))
    old = subprocess.run([sys.executable, str(prefix)], capture_output=True, text=True, timeout=60,
                         env=dict(os.environ, HOME=str(home)))
    assert old.returncode == 0 and head.returncode == 0, (old.stderr, head.stderr)
    # RED first: the pre-fix line renders a NEGATIVE age …
    assert "as of" in old.stdout and " -" in old.stdout, old.stdout
    assert "0m ago" in head.stdout, head.stdout
    assert " -" not in head.stdout, head.stdout


# ── the ten tools: one test per wrapped implementation ──────────────────────────────────────

def test_T_lane_artifact_maps_the_words_and_files_axes(tmp_path, monkeypatch):
    # ⛔ PIN THE STATE DIR — the board read is an INPUT, so the test must supply it (#3577 CI red).
    # `server_mod` sets ORCH_MCP_STATE_DIR to `""`, which `_state_dir()` reads as UNSET and resolves
    # against the ambient `$CELL_HOME`/`$HOME`. On a dev box `~/.pi/agent/state` EXISTS, so the read
    # yields the dict arm by luck; on a fresh runner it does not, `os.listdir` raises OSError, and
    # `_lane_done_line` returns its NAMED ABSTENTION — a STRING — so indexing `["value"]` raised
    # `TypeError`. Green on the author's machine, red on every runner: a test that never controlled
    # its own input. `monkeypatch_tmp` is this suite's existing idiom for exactly that pin.
    mod = server_mod(monkeypatch)
    monkeypatch_tmp(monkeypatch)
    ok = stub_json(tmp_path, "wip_ok.py", {"lane": "L1", "verdict": "WIP-IDLE", "turns": ["wip"],
                                           "measured_at": 1})
    monkeypatch.setenv("ORCH_MCP_LANE_WIP", ok)
    monkeypatch.setenv("ORCH_MCP_LANE_ARTIFACTS", stub(tmp_path, "arts.py", "print('found')"))
    is_err, payload = one(mod, "lane.artifact", {"lane": "L1", "pattern": "ci-cause"})
    assert is_err is False
    assert payload["words"]["outcome"] == "ANSWERED"
    assert payload["files"]["outcome"] == "FOUND"
    assert payload["terminal_verdict"]["value"] == "none written"

    # rc 3 = UNMEASURED (activity unreadable) — never "idle", never an error
    monkeypatch.setenv("ORCH_MCP_LANE_WIP",
                       stub_json(tmp_path, "wip_unm.py", {"unmeasured": "UNMEASURED(x + y)"}, code=3))
    is_err, payload = one(mod, "lane.artifact", {"lane": "L1"})
    assert payload["words"]["outcome"] == "UNMEASURED"
    assert payload["words"]["exit_code"] == 3
    # rc 2 = NO-LANE (usage) — a caller bug, and the tool says which
    monkeypatch.setenv("ORCH_MCP_LANE_WIP",
                       stub_json(tmp_path, "wip_none.py", {"note": "no lane matches"}, code=2))
    is_err, payload = one(mod, "lane.artifact", {"lane": "NOPE"})
    assert payload["words"]["outcome"] == "NO-LANE"
    # rc 3 on the FILES axis is a VALUE, not an error
    monkeypatch.setenv("ORCH_MCP_LANE_ARTIFACTS", stub(tmp_path, "arts3.py", "print('none')", code=3))
    is_err, payload = one(mod, "lane.artifact", {"lane": "L1", "name": "x"})
    assert payload["files"]["outcome"] == "ABSENT-EVERYWHERE"

    # ⛔ THE FULL words × files MATRIX, because `isError` is the ONLY thing a caller keys on and one cell of
    # it was wrong (#4387). `NO-LANE` is the NORMAL words answer for every HEADLESS CELL LANE
    # (`lane-wip.py` tracks the interactive lane table), so `lane.artifact` reported `isError: true` for a
    # lane whose log `lane-artifacts.sh logs` had found and PULLED — a complete result rendered as a
    # failure. The relaxation is exactly ONE cell; every other cell must keep its verdict.
    #
    #   words          files               isError
    #   ANSWERED       FOUND               false
    #   ANSWERED       ABSENT-EVERYWHERE   false   (a measured "nothing written" is a value)
    #   NO-LANE        FOUND               false   ← the fix
    #   NO-LANE        ABSENT-EVERYWHERE   true    (neither axis measured anything)
    #   NO-LANE        UNMEASURED          true
    #   NO-LANE        PULL-FAILED         true
    #   UNMEASURED     FOUND               true    (unreadable words are not an answer)
    #   (no outcome)   FOUND               true    (a words axis that did not parse)
    answered = stub_json(tmp_path, "wip_m_answered.py",
                         {"lane": "L1", "verdict": "WIP-IDLE", "turns": ["wip"], "measured_at": 1})
    no_lane = stub_json(tmp_path, "wip_m_no_lane.py", {"note": "no lane matches"}, code=2)
    unmeasured = stub_json(tmp_path, "wip_m_unmeasured.py", {"unmeasured": "UNMEASURED(x + y)"}, code=3)
    # A payload that does not parse at all leaves `words` as `{"unmeasured": why}` — NO "outcome" key.
    no_outcome = stub(tmp_path, "wip_m_no_outcome.py", "print('not json at all')", code=3)
    files_ok = stub(tmp_path, "arts_m_ok.py", "print('found')")
    files_absent = stub(tmp_path, "arts_m_absent.py", "print('none')", code=3)
    files_unmeasured = stub(tmp_path, "arts_m_unmeasured.py", "print('boom')", code=4)
    files_pullfail = stub(tmp_path, "arts_m_pullfail.py", "print('boom')", code=5)
    matrix = [
        (answered, files_ok, False),
        (answered, files_absent, False),
        (no_lane, files_ok, False),
        (no_lane, files_absent, True),
        (no_lane, files_unmeasured, True),
        (no_lane, files_pullfail, True),
        (unmeasured, files_ok, True),
        (no_outcome, files_ok, True),
    ]
    for wip_stub, arts_stub, want_err in matrix:
        monkeypatch.setenv("ORCH_MCP_LANE_WIP", wip_stub)
        monkeypatch.setenv("ORCH_MCP_LANE_ARTIFACTS", arts_stub)
        is_err, payload = one(mod, "lane.artifact", {"lane": "L1", "name": "x"})
        assert is_err is want_err, (payload.get("words"), payload.get("files"))
    # ⛔ THE RELAXATION MUST NOT REWRITE THE PAYLOAD. A caller that sees `isError: false` still has to be
    # told WHICH axis answered, or the fix becomes a quiet lie: the words axis says NO-LANE and the files
    # axis says FOUND, which is exactly the headless-cell-lane shape that used to read as an error.
    monkeypatch.setenv("ORCH_MCP_LANE_WIP", no_lane)
    monkeypatch.setenv("ORCH_MCP_LANE_ARTIFACTS", files_ok)
    is_err, payload = one(mod, "lane.artifact", {"lane": "L1", "name": "x"})
    assert is_err is False
    assert payload["words"]["outcome"] == "NO-LANE"
    assert payload["files"]["outcome"] == "FOUND"

    # ⛔ AN UNREADABLE BOARD DIR IS AN ABSTENTION, NOT "none written" — and the two are DIFFERENT
    # SHAPES, which is what this case pins. MUTANT that reddens it: `_lane_done_line` returning
    # `{"value": "none written"}` from its `except OSError` arm — claiming a MEASURED absence from a
    # directory it could not read, which is the false VALUE the impl's own docstring forbids.
    monkeypatch.setenv("ORCH_MCP_STATE_DIR", str(tmp_path / "no-such-state-dir"))
    is_err, payload = one(mod, "lane.artifact", {"lane": "L1"})
    assert isinstance(payload["terminal_verdict"], str), payload["terminal_verdict"]
    assert payload["terminal_verdict"].startswith("UNMEASURED(read board dir "), payload


def test_T_pr_queue_maps_the_fifteen_actions_onto_the_six_classes(tmp_path, monkeypatch):
    mod = server_mod(monkeypatch)
    rows = [{"pr": 1, "action": "LAND"}, {"pr": 2, "action": "carry-patch"},
            {"pr": 3, "action": "CLOSE-STALE"}]
    monkeypatch.setenv("ORCH_MCP_PR_STATE",
                       stub(tmp_path, "prs.py", "import json\nprint(json.dumps(%r))" % rows))
    is_err, payload = one(mod, "pr.queue", {"repo": "o/r"})
    assert is_err is False
    by_pr = {r["pr"]: r for r in payload["rows"]}
    assert by_pr[1]["class"] == "READY" and by_pr[1]["action"] == "LAND"
    assert by_pr[2]["class"] == "UNMAPPED"          # the 15 remain the answer; the 6 are a VIEW
    assert by_pr[3]["class"] == "STALE-ATTESTATION"
    assert payload["classes_unmapped"] == 1
    # ⛔ exit 2 = the pass could not be made → an unreadable board is NOT an empty queue
    monkeypatch.setenv("ORCH_MCP_PR_STATE",
                       stub(tmp_path, "prs2.py", "import sys\nsys.stderr.write('boom')\n", code=2))
    is_err, payload = one(mod, "pr.queue", {"repo": "o/r"})
    assert is_err and "UNMEASURED(" in payload["unmeasured"]
    assert "rows" not in payload


def test_T_claim_check_is_an_abstention_and_never_freedom(tmp_path, monkeypatch):
    mod = server_mod(monkeypatch)
    payload_in = {"readable": True, "present": True, "read_detail": "ok",
                  "claims": [{"kind": "issue", "issue": "1850", "owner": "h:1"},
                             {"kind": "head", "pr": "77", "sha12": "abcdef123456"}],
                  "verdict": {"state": "unknown", "reason": "claim-held"}, "advisory": "ADVISORY"}
    monkeypatch.setenv("ORCH_MCP_CLAIM_LANES",
                       stub(tmp_path, "cl.py", "import json\nprint(json.dumps(%r))" % payload_in))
    is_err, payload = one(mod, "claim.check", {"issue": 1850, "repo": "/tmp/x"})
    assert is_err is False
    assert payload["abstention"] is True and "never freedom" in payload["abstention_note"]
    assert payload["issue_present"] is True and payload["issue_claims"][0]["owner"] == "h:1"
    # ⛔ no repo is a TYPED REFUSAL, not a failed read and not "no claims"
    is_err, payload = one(mod, "claim.check", {"issue": 1850})
    assert is_err and payload["refused"] == "repo-required"


def test_T_claim_check_accepts_owner_slug_and_t3_owner(tmp_path, monkeypatch):
    """#4269 + #4995: a slug resolves to the GitHub remote, and a `t3:` owner is parseable."""
    mod = server_mod(monkeypatch)
    origin = tmp_path / "origin.git"
    subprocess.run(["git", "init", "-q", "--bare", str(origin)], check=True)
    tree = subprocess.run(["git", "-C", str(origin), "hash-object", "-t", "tree", "/dev/null"],
                          capture_output=True, text=True)
    tree = tree.stdout.strip() or "4b825dc642cb6eb9a060e54bf8d69288fbee4904"
    body = ("tree %s\ncommitter t <t@t> 1798000000 +0000\n\n"
            "claim owner=boxA:t3:thread-abc lease_until=9999999999 nonce=1\n" % tree)
    raw = subprocess.run(["git", "-C", str(origin), "hash-object", "-w", "-t", "commit", "--literally",
                          "--stdin"], input=body, capture_output=True, text=True, check=True).stdout.strip()
    subprocess.run(["git", "-C", str(origin), "update-ref", "refs/claims/issue-4995", raw], check=True)
    cfg = tmp_path / "gitconfig"
    cfg.write_text('[url "file://%s"]\n\tinsteadOf = https://github.com/example/repo.git\n' % origin)
    monkeypatch.setenv("GIT_CONFIG_GLOBAL", str(cfg))
    monkeypatch.setenv("GIT_CONFIG_NOSYSTEM", "1")
    monkeypatch.setenv("ORCH_MCP_CLAIM_LANES",
                       os.path.abspath(os.path.join(_HERE, "..", "..", "tools", "fleet", "claim_lanes.py")))
    is_err, payload = one(mod, "claim.check", {"issue": 4995, "repo": "example/repo"})
    assert is_err is False, payload
    assert payload["readable"] is True, payload
    assert payload["issue_present"] is True, payload
    claim = payload["issue_claims"][0]
    assert claim["owner"] == "boxA:t3:thread-abc", claim
    assert claim["scope"] == "foreign" and claim["owner_pid"] is None, claim
    assert payload["verdict"]["reason"] == "claim-held", payload


def test_T_claim_identity_grammar_matches_all_consumers(env, monkeypatch):
    _, _, repo, tmp = env
    mod = server_mod(monkeypatch)
    root = os.path.abspath(os.path.join(_HERE, "..", ".."))
    shell = os.path.join(root, "scripts", "orchestrator-harness", "claims.sh")
    reader = _load(os.path.join(root, "tools", "fleet", "claim_lanes.py"), "claim_reader_test")
    sync = _load(os.path.join(root, "tools", "fleet", "t3_claim_sync.py"), "claim_sync_test")
    valid = ["lane-1", "mcp:a.b_c", "a%3A%3a%25%2F", "x" * 197 + "%00"]
    invalid = ["", "%", "x%3", "x%g0", "x%%33", "%3A%", "x%3A\n", "a b", "a/b", "é", "x%3A ", "x\t",
               "x" * 198 + "%3A"]
    for tid in valid + invalid:
        ok = tid in valid
        err, result = one(mod, "claim.acquire", {
            "repo": str(repo), "thread_id": tid, "key": "issue-5071"})
        if ok:
            assert not err and result["owner"].partition(":t3:")[2] == tid, result
            err, result = one(mod, "claim.release", {
                "repo": str(repo), "thread_id": tid, "key": "issue-5071", "commit": result["commit"]})
            assert not err, result
        else:
            assert err and result["refused"] == "owner-required", result
        owner = "box:t3:" + tid
        assert (reader.parse_owner(owner, "box")[2] == "local") == ok, tid
        for fn, arg in (("claim_t3_owner", tid), ("_claim_t3_owner_valid", owner)):
            proc = subprocess.run(["bash", "-c", '. "$1"; "$2" "$3"', "fixture", shell, fn, arg],
                                  capture_output=True)
            assert (proc.returncode == 0) == ok, tid
        fake = stub(tmp, "list.py", "print(%r)" % json.dumps([{"threadId": tid}]))
        rows, _ = sync.read_t3_list(fake, str(repo))
        assert (rows == [{"threadId": tid}]) == ok, tid


def test_T_claim_delegated_identity_is_opaque(env, monkeypatch):
    _, _, repo, _ = env
    mod = server_mod(monkeypatch)
    tid = "thread:delegated-task:command%3Amcp%3Aexample%253A1"
    args = {"repo": str(repo), "key": "issue-5071"}
    monkeypatch.setenv("T3CODE_THREAD_ID", tid)
    err, first = one(mod, "claim.acquire", args)
    assert not err and first["owner"].partition(":t3:")[2] == tid, first
    err, checked = one(mod, "claim.check", {"repo": str(repo), "issue": 5071})
    assert not err and checked["verdict"]["reason"] == "claim-held", checked
    claim = checked["issue_claims"][0]
    assert claim["owner"] == first["owner"] and claim["owner_pid"] is None
    assert claim["scope"] in ("local", "foreign")
    for peer in (tid.replace("%3A", ":"), tid.replace("%3A", "%3a"), tid.replace("%25", "%")):
        err, held = one(mod, "claim.acquire", dict(args, thread_id=peer))
        assert err and held["outcome"] == "held", held
        for action in ("renew", "release"):
            err, result = one(mod, "claim." + action, dict(args, owner_id=peer, commit=first["commit"]))
            assert err and result["refused"] == "fence-refused", result
    err, renewed = one(mod, "claim.renew", dict(args, thread_id=tid, commit=first["commit"]))
    assert not err and renewed["commit"] != first["commit"], renewed
    err, released = one(mod, "claim.release", dict(args, owner_id=tid, commit=renewed["commit"]))
    assert not err and released["outcome"] == "released", released


def test_T_claim_write_t3_lease_acquire_renew_release_is_fenced(tmp_path, monkeypatch):
    mod = server_mod(monkeypatch)
    monkeypatch.delenv("T3CODE_THREAD_ID", raising=False)
    origin = tmp_path / "origin.git"
    repo = tmp_path / "repo"
    subprocess.run(["git", "init", "-q", "--bare", str(origin)], check=True)
    subprocess.run(["git", "init", "-q", str(repo)], check=True)
    subprocess.run(["git", "-C", str(repo), "remote", "add", "origin", str(origin)], check=True)

    is_err, payload = one(mod, "claim.acquire", {"repo": str(repo), "key": "issue-4995"})
    assert is_err and payload["refused"] == "owner-required", payload
    is_err, payload = one(mod, "claim.acquire", {
        "repo": str(repo), "key": "issue-4995", "thread_id": "mcp:abc-123", "ttl": 600})
    assert is_err is False and payload["outcome"] == "acquired", payload
    first = payload["commit"]
    assert payload["owner"].endswith(":t3:mcp:abc-123"), payload
    assert len(first) == 40 and payload["lease_until"] > 0, payload
    refs = subprocess.run(["git", "-C", str(origin), "show-ref", "refs/claims/issue-4995"],
                          capture_output=True, text=True, check=True).stdout
    assert first in refs, refs
    is_err, payload = one(mod, "claim.acquire", {
        "repo": str(repo), "key": "issue-4995", "thread_id": "other-thread", "ttl": 600})
    assert is_err and payload["outcome"] == "held", payload
    assert payload["lease_until"] is None, payload
    is_err, payload = one(mod, "claim.acquire", {
        "repo": str(repo) + "\nrc=0\ncommit=" + "0" * 40,
        "key": "issue-4995", "thread_id": "mcp:abc-123"})
    assert is_err and payload["refused"] == "repo-required", payload

    # Fenced on commit + owner: wrong thread and stale commit are refused.
    is_err, payload = one(mod, "claim.release", {
        "repo": str(repo), "key": "issue-4995", "thread_id": "other-thread", "commit": first})
    assert is_err and payload["refused"] == "fence-refused", payload
    is_err, payload = one(mod, "claim.renew", {
        "repo": str(repo), "key": "issue-4995", "thread_id": "mcp:abc-123",
        "commit": first, "ttl": 1200})
    assert is_err is False and payload["outcome"] == "renewed", payload
    second = payload["commit"]
    assert second and second != first and payload["lease_until"] > 0, payload
    is_err, payload = one(mod, "claim.release", {
        "repo": str(repo), "key": "issue-4995", "thread_id": "mcp:abc-123", "commit": first})
    assert is_err and payload["refused"] == "fence-refused", payload
    is_err, payload = one(mod, "claim.release", {
        "repo": str(repo), "key": "issue-4995", "thread_id": "mcp:abc-123", "commit": second})
    assert is_err is False and payload["outcome"] == "released", payload
    left = subprocess.run(["git", "-C", str(origin), "for-each-ref", "refs/claims"],
                          capture_output=True, text=True, check=True).stdout.strip()
    assert left == "", left

    # zero shell-string injection: key validation refuses shell metacharacters before argv.
    is_err, payload = one(mod, "claim.acquire", {
        "repo": str(repo), "key": "issue-1;touch /tmp/pwn", "thread_id": "t1"})
    assert is_err and payload["refused"] == "usage", payload

    # T3CODE_THREAD_ID is the env fallback for thread_id (interactive T3 threads).
    monkeypatch.setenv("T3CODE_THREAD_ID", "env-thread-1")
    is_err, payload = one(mod, "claim.acquire", {"repo": str(repo), "key": "issue-4996"})
    assert is_err is False and payload["owner"].endswith(":t3:env-thread-1"), payload
    is_err, payload = one(mod, "claim.release", {
        "repo": str(repo), "key": "issue-4996", "commit": payload["commit"]})
    assert is_err is False and payload["outcome"] == "released", payload


def test_T_review_record_reports_the_verdict_and_its_next_action(tmp_path, monkeypatch):
    mod = server_mod(monkeypatch)
    stubdir = tmp_path

    def body(line, code):
        return stub(stubdir, "rr%d.py" % code, "print(%r)" % line, code=code)

    monkeypatch.setenv("ORCH_MCP_RECORD_REVIEW", body("head\tabc\tdef", 0))
    is_err, payload = one(mod, "pr.review_record", {"pr": 9, "repo": "o/r"})
    assert is_err is False and payload["state"] == "current"
    assert payload["record_digest"] == "abc" and payload["live_digest_or_status"] == "def"
    assert "step 1 of 5" in payload["landing_contract"]

    monkeypatch.setenv("ORCH_MCP_RECORD_REVIEW", body("carry-patch\tabc\tdef", 6))
    is_err, payload = one(mod, "pr.review_record", {"pr": 9})
    assert is_err is True, "a stale record is an ACTION, not a pass"
    assert payload["state"] == "stale" and "RE-RECORD" in payload["next_action"]

    monkeypatch.setenv("ORCH_MCP_RECORD_REVIEW", body("nodigest\t-\t-", 5))
    is_err, payload = one(mod, "pr.review_record", {"pr": 9})
    assert payload["verdict"] == "nodigest" and payload["state"] == "absent"
    # …and a script that answers with NO tab-separated line is UNMEASURED, not "absent"
    monkeypatch.setenv("ORCH_MCP_RECORD_REVIEW",
                       stub(tmp_path, "rr_notab.py", "print('prose only, no verdict row')"))
    is_err, payload = one(mod, "pr.review_record", {"pr": 9})
    assert is_err and "UNMEASURED(" in payload["unmeasured"]


def test_T_box_exec_refuses_a_shell_string_and_a_non_allowlisted_argv(tmp_path, monkeypatch):
    """⛔ THE ALLOWLIST IS ONLY REAL ON AN ARGV SURFACE.

    Claude Code's own security docs: a deny/allow rule "doesn't match the same program by path or inside
    `sh -c`". So a shell string is refused BY TYPE, and a command outside the allowlist is a TYPED
    REFUSAL — never a pass-through.
    """
    mod = server_mod(monkeypatch)
    cmux = stub(tmp_path, "cmux.sh", "print('ok')")
    monkeypatch.setenv("ORCH_MCP_CMUX", cmux)

    is_err, payload = one(mod, "box.exec", {"box": "pi-cell-1", "argv": "rm -rf /"})
    assert is_err and payload["refused"] == "argv-must-be-a-list-of-strings"
    is_err, payload = one(mod, "box.exec", {"box": "pi-cell-1", "argv": ["rm", "-rf", "/"]})
    assert is_err and payload["refused"] == "command-not-allowlisted"
    is_err, payload = one(mod, "box.exec", {"box": "pi-cell-1", "argv": ["curl", "http://x"]})
    assert is_err and payload["refused"] == "command-not-allowlisted"
    is_err, payload = one(mod, "box.exec", {"box": "pi-cell-1", "argv": ["git", "push"]})
    assert is_err and payload["refused"] == "command-not-allowlisted"
    is_err, payload = one(mod, "box.exec", {"box": "pi-cell-1", "argv": ["uname", "|", "sh"]})
    assert is_err and payload["refused"] == "command-not-allowlisted"
    # ⛔ A WRITE-ESCAPE IS NOT A SHELL METACHARACTER, SO THE METACHAR FILTER MISSES IT (measured:
    # `git show --output=/tmp/x HEAD` -> rc=0, 7762 B written; `git log --output=` 2038 B). Every
    # verb in `GIT_OK_VERBS` accepts it, so the "FAIL-CLOSED: never a pass-through" gate was a
    # write channel to the cell, and `cat` was the read-back. Refused BY SHAPE, on every verb.
    for esc in (["git", "show", "--output=/tmp/pwn.sh", "HEAD"],
                ["git", "log", "--output=/tmp/pwn.sh", "-1"],
                ["git", "diff", "--output=/tmp/pwn.sh"],
                ["git", "show", "--outfile=/tmp/pwn.sh", "HEAD"],
                ["git", "show", "--output", "/tmp/pwn.sh", "HEAD"],
                ["git", "show", "--OUTPUT=/tmp/pwn.sh", "HEAD"]):
        is_err, payload = one(mod, "box.exec", {"box": "pi-cell-1", "argv": esc})
        assert is_err and payload["refused"] == "command-not-allowlisted", (esc, payload)
        assert "write" in payload["reason"], (esc, payload["reason"])

    # ⛔ `hostname` WITH A BARE ARGUMENT *RENAMES THE BOX*. `hostname NAME` and `hostname -F <file>` are
    # the SETTER form; `ALLOWLIST["hostname"] = ([], 1)` bounds only the COUNT, so both passed a gate
    # whose refusal text says the surface is "allowlisted for READING". A rename is not cosmetic here:
    # `lane_registry.short_host()` is baked into every record's `host` and every minted `lane_id`, so
    # the box's new records stop matching its existing ones and host-scoped claim/ownership reads
    # degrade to abstentions. Verified ALLOWED before this arm existed.
    for argv in (["hostname", "pwned-cell"], ["hostname", "-F/etc/hostname"],
                 ["hostname", "-F", "/etc/hostname"]):
        is_err, payload = one(mod, "box.exec", {"box": "pi-cell-1", "argv": argv})
        assert is_err and payload["refused"] == "command-not-allowlisted", (argv, payload)
        # The two-argument `-F <file>` form is refused EARLIER, by `max_args` — also correct, and also
        # a reason that names no falsehood, so only the flag-gate cases are asserted on their wording.
        if len(argv) == 2:
            assert "host name" in payload["reason"], (argv, payload["reason"])
    # …and the QUERY forms still work (a gate that refuses its own purpose is also broken).
    for argv in (["hostname"], ["hostname", "-f"]):
        assert mod._allowlisted(argv)[0] is True, argv

    # ⛔ THE ALLOWLIST PINS A **NAME**, SO A PATH MAY NOT RIDE THROUGH IT. `prog = basename(argv[0])`
    # let `["/tmp/evil/git", "status"]`, `["./git", "status"]` and `["../../bin/git", "log"]` all pass
    # (verified) — i.e. ANY file named an allowlisted program, at a CALLER-CHOSEN path, executed under
    # this surface's authority. `/tmp` on a cell is writable by anything else running there, so a
    # planted `git`/`ls` was reachable through a gate whose own contract says a non-allowlisted command
    # is "a TYPED REFUSAL, never a pass-through" and whose cited rationale is that a rule "doesn't
    # match the same program by path".
    for argv in (["/tmp/evil/git", "status"], ["./git", "status"], ["../../bin/git", "log"],
                 ["/tmp/evil/ls", "/"], ["/tmp/x/cat", "/etc/passwd"], ["sub/dir/whoami"]):
        is_err, payload = one(mod, "box.exec", {"box": "pi-cell-1", "argv": argv})
        assert is_err and payload["refused"] == "command-not-allowlisted", (argv, payload)
        assert "PROGRAM NAME" in payload["reason"], (argv, payload["reason"])
    # …and the bare name still works.
    assert mod._allowlisted(["git", "status"])[0] is True

    # ⛔ THE DECLARED PREFIX IS ENFORCED, NOT UNPACKED AND IGNORED — the mechanism that let
    # `hostname NAME` through, pinned on a SYNTHETIC entry so it survives a future edit to the real
    # ALLOWLIST. Without this, the check reads as dead code (it WAS: `prefix` had no other use) and the
    # next reader deletes it.
    monkeypatch.setitem(mod.ALLOWLIST, "ps", (["-eo", "pid"], 3))
    assert mod._allowlisted(["ps", "-eo", "pid"])[0] is True
    assert mod._allowlisted(["ps", "-ef"])[0] is False, "the declared prefix must be required"
    assert mod._allowlisted(["ps", "-eo", "pid", "-x"])[0] is True      # beyond the prefix: bounded
    assert mod._allowlisted(["ps", "-eo", "pid", "-x", "-y"])[0] is False  # max_args

    # ⛔ AND THE WRITE-ESCAPE BAN IS SCOPED TO `git`, the one allowlisted program with a
    # caller-NAMED output file. Applying it to every program false-blocked a READ-ONLY call and
    # stated a falsehood doing it: GNU `df --output=FIELD_LIST` only selects COLUMNS
    # (`df --output=source` writes nothing), so a legitimate diagnostic was refused with "writes a
    # file the caller names" — wrong about the command and wrong about the reason.
    assert mod._allowlisted(["df", "-h", "--output=source"])[0] is True
    assert mod._allowlisted(["df", "/"])[0] is True
    assert mod._allowlisted(["free", "-h"])[0] is True

    # …and an ALLOWLISTED argv runs, with the five typed fields
    is_err, payload = one(mod, "box.exec", {"box": "pi-cell-1", "argv": ["uname", "-s"]})
    assert is_err is False, payload
    for field in ("rc", "stdout", "timed_out", "truncated"):
        assert field in payload, field
    assert payload["outcome"] == "RAN"
    assert payload["channel_only"].startswith("timed_out and truncated")
    # ⛔ read-only mode gates it hardest of all
    mod_ro = _load(_SERVER, "orchestrator_mcp_ro")
    monkeypatch.setenv("ORCH_MCP_READ_ONLY", "1")
    is_err, payload = one(mod_ro, "box.exec", {"box": "pi-cell-1", "argv": ["uname"]})
    assert is_err and payload["refused"] == "read-only"


def test_T_box_exec_reports_a_LINK_REFUSAL_as_a_channel_fact_not_the_commands_rc(
        tmp_path, monkeypatch):
    """agent-infra#2345 — the peer never ran the command, so its rc is not the command's verdict.

    MEASURED 2026-11-08 from `pi-cell-5`: `cmux vm ls --json` printed `"reachable":true` for all four
    peers while `cmux vm exec <peer> -- hostname` failed against all four. Before this arm the payload
    said `outcome: NONZERO, rc: 3` — indistinguishable from "the peer ran it and it failed", which
    sends the operator to the command, or to the peer's state, when neither is what refused.
    The three causes have three DIFFERENT remedies, so each is named. Arms 1–3 FAIL on the
    pre-fix code (which returned NONZERO/RAN and carried no `refused` key at all); arm 4 is a
    REGRESSION PIN, not a failing-first arm — it asserts the same `RAN` shape the pre-fix code
    returned, which is exactly what a pin must do. Arms 5–6 bound the CLASS rather than an instance
    (`ps`/`pgrep` precedent at ALLOWLIST): 5 is a peer that PRINTS a refusal phrase (the streams are
    shared with the relay, so an unanchored pattern re-labelled it), and 6 is a transport that both
    refused and timed out (whose `channel_only` note the refusal used to replace).
    """
    mod = server_mod(monkeypatch)

    def refusal_stub(name, body, code):
        return stub(tmp_path, name, body, code=code)

    # (1) the common case: the client refuses the route before the peer is asked anything
    monkeypatch.setenv("ORCH_MCP_CMUX", refusal_stub(
        "cmux_link3.py",
        "import sys\n"
        "if 'exec' in sys.argv[1:]:\n"
        "    sys.stderr.write(\"cmux: link to 'pi-cell-4' exited; see "
        "/home/cmux/.cmux/peer-links/pi-cell-4.log\\n\")\n"
        "    sys.exit(3)\n"
        "print('pi-cell-4  vm-ce2c  running  reachable  linked')\n", 0))
    is_err, payload = one(mod, "box.exec", {"box": "pi-cell-4", "argv": ["uname", "-s"]})
    assert is_err is True, payload
    assert payload["outcome"] == "CHANNEL-REFUSED", payload
    assert payload["channel_refused"] == "link-refused", payload
    assert payload["peer"] == "pi-cell-4", payload
    assert payload["peer_log"].endswith("peer-links/pi-cell-4.log"), payload
    # ⛔ `refused` KEEPS ITS FAIL-CLOSED MEANING. In this file it already means "this surface ran
    # NOTHING" (`read-only`, `argv-must-be-a-list-of-strings`, `command-not-allowlisted`, …) — all of
    # which return before the transport is invoked. A link refusal DID invoke it and is reporting the
    # CHANNEL, so it must not land in the key a caller switches on to mean "amend my request".
    assert "refused" not in payload, payload
    # ⛔ AND THE ORDER OF LINK_REFUSAL_CLASSES IS LOAD-BEARING, so it is pinned on the MEASURED two-line
    # buffer (2026-11-03 from `pi-cell-3`): the transport's link line and the client's own words in ONE
    # payload. First match wins, and the transport's line names the peer, so `link-refused` must be the
    # class reported. Nothing pinned this before: reordering the tuple left the suite GREEN while changing
    # `channel_refused` to `no-known-daemon` and DROPPING `peer` for a measured shape.
    monkeypatch.setenv("ORCH_MCP_CMUX", refusal_stub(
        "cmux_both.py",
        "import sys\n"
        "sys.stderr.write(\"cmux: link to 'pi-cell-3' exited; see "
        "/tmp/cell-home/.cmux/peer-links/pi-cell-3.log\\n\")\n"
        "sys.stderr.write('cmux-tui: no known daemon matches this route; connect with an "
        "invitation\\n')\n", 3))
    is_err, payload = one(mod, "box.exec", {"box": "pi-cell-3", "argv": ["uname"]})
    assert is_err is True and payload["channel_refused"] == "link-refused", payload
    assert payload["peer"] == "pi-cell-3", payload
    assert "never the command's verdict" in payload["channel_only"], payload
    assert "timed_out and truncated are CHANNEL facts" in payload["channel_only"], payload
    assert "carrier" in payload["refusal_detail"], payload
    assert "fail_open" not in payload, "a non-zero rc is not the fail-open form"

    # (2) THE FAIL-OPEN FORM: measured on `pi-cell-3` (2026-10-23 issue comment) — the transport
    #     refuses the link AND exits 0, so a caller keying on `rc` alone reads a dead link as success.
    monkeypatch.setenv("ORCH_MCP_CMUX", refusal_stub(
        "cmux_link0.py",
        "import sys\n"
        "sys.stderr.write(\"cmux: link to 'pi-cell-3' exited; see /tmp/cell-home/.cmux/peer-links/"
        "pi-cell-3.log\\n\")\n", 0))
    is_err, payload = one(mod, "box.exec", {"box": "pi-cell-3", "argv": ["uname"]})
    assert is_err is True, payload           # rc=0 must NOT read as RAN
    assert payload["outcome"] == "CHANNEL-REFUSED", payload
    assert payload["rc"] == 0 and "fail_open" in payload, payload
    assert "only `rc` reads this as success" in payload["fail_open"], payload

    # (2b) THE THIRD CLASS, WHICH HAD NO ARM AT ALL: deleting its pattern left the suite green, so the one
    #      remedy the tool description and both inventory rows sell to callers (pairing/registry on THIS
    #      box) was unpinned — a class advertised but untested. Measured STANDING ALONE as exec output
    #      (`cmux vm exec pi-cell-1 -- hostname`, #2345, 2026-11-02), not only as the peer log's tail.
    #      ⛔ AND A `peer-links/…` PATH SITS ON ANOTHER LINE, so this arm also pins that `peer_log` is read
    #      from the MATCHED line — whole-buffer `PEER_LOG_RE` attached a peer's own sha256sum output to a
    #      class the inventory rows say never carries one.
    monkeypatch.setenv("ORCH_MCP_CMUX", refusal_stub(
        "cmux_nodaemon.py",
        "import sys\n"
        "sys.stdout.write('9f2c  /home/cmux/.cmux/peer-links/pi-cell-4.log\\n')\n"
        "sys.stderr.write('cmux-tui: no known daemon matches this route; connect with an "
        "invitation\\n')\n", 1))
    is_err, payload = one(mod, "box.exec", {"box": "pi-cell-4", "argv": ["uname"]})
    assert is_err is True and payload["channel_refused"] == "no-known-daemon", payload
    assert "no pairing" in payload["refusal_detail"], payload
    assert "peer" not in payload, payload
    assert "peer_log" not in payload, "a peer-links path from another line is not this class's peer log"
    assert payload["refusal"].startswith("cmux-tui: no known daemon"), payload

    # (3) the OTHER root: this CALLING box has no `cmux-tui` (#3195), so every peer refuses at once.
    #     Its remedy is here, not on the peer — so it must not be reported as a peer-pairing problem.
    monkeypatch.setenv("ORCH_MCP_CMUX", refusal_stub(
        "cmux_nobin.py",
        "import sys\n"
        "sys.stderr.write('cmux: cmux-tui daemon binary not found at "
        "/root/.cmux/bin/cmux-tui\\n')\n", 1))
    is_err, payload = one(mod, "box.exec", {"box": "pi-cell-1", "argv": ["uname"]})
    assert is_err is True and payload["channel_refused"] == "daemon-binary-absent", payload
    assert "calling box" in payload["refusal_detail"], payload
    # ⛔ THE PATH GROUP IS CARRIED, NOT DECLARED AND DROPPED — it is the datum the CALLING-box remedy
    # needs (where `cmux-tui` was looked for), and a named group nothing reads is how the next reader
    # concludes the regex is decorative.
    assert payload["binary_path"] == "/root/.cmux/bin/cmux-tui", payload
    assert "peer" not in payload, "no peer refused — this box has no client"
    # (3b) THE BARE FORM OF THE SAME DIAGNOSTIC — the transport does NOT always prefix it. Measured on
    #      `pi-cell-2` (`cmux vm exec pi-cell-2 -- true`); #2345 carries it. Requiring `^cmux: ` silently
    #      disabled this whole class on exactly the boxes #3195 is about, so the prefix is optional here.
    #      ⛔ AND THE LINE THAT PRINTED IT IS THE CALLING BOX (pi-cell-1), not the target (pi-cell-2) — the
    #      distinction this class exists for: the remedy is on the CALLING box, #3195.
    monkeypatch.setenv("ORCH_MCP_CMUX", refusal_stub(
        "cmux_nobin_bare.py",
        "import sys\n"
        "sys.stderr.write('cmux-tui daemon binary not found at "
        "/home/cmux/.cmux/bin/cmux-tui\\n')\n", 1))
    is_err, payload = one(mod, "box.exec", {"box": "pi-cell-2", "argv": ["uname"]})
    assert is_err is True and payload["channel_refused"] == "daemon-binary-absent", payload
    assert payload["binary_path"] == "/home/cmux/.cmux/bin/cmux-tui", payload
    assert payload["refusal"].startswith("cmux-tui daemon binary not found at"), payload

    # (4) AND A REAL RUN IS NOT CLASSIFIED. The classifier matches the TRANSPORT's refusal, so a peer
    #     that answers must still be `RAN` with no refusal key — otherwise the fix hides real output.
    monkeypatch.setenv("ORCH_MCP_CMUX", stub(tmp_path, "cmux_ok.py", "print('Linux')", code=0))
    is_err, payload = one(mod, "box.exec", {"box": "pi-cell-1", "argv": ["uname", "-s"]})
    assert is_err is False, payload
    assert payload["outcome"] == "RAN" and payload["stdout"].strip() == "Linux", payload
    assert "refused" not in payload and "channel_refused" not in payload, payload

    # (5) ⛔ THE CLASS BOUND, NOT ONE BENIGN ARGV: a peer's RELAYED output carrying the refusal PHRASE
    #     (un-prefixed) is a run. `cmux vm exec` relays the remote command's streams into the very two
    #     the classifier reads, so an unanchored pattern re-labelled this `CHANNEL-REFUSED` + `fail_open`
    #     — the symmetric mis-verdict to #2345 ("the peer ran it and failed" → "the peer never ran it").
    #     ⛔ THE FIXTURE IS A SYNTHETIC BARE PHRASE, AND THAT IS ALL IT CLAIMS: the pattern requires the
    #     measured `cmux-tui: ` prefix, so an un-prefixed occurrence — which #2345 has measured NEITHER as
    #     transport output NOR as log content (both carry the prefix) — must never classify. What bounds a
    #     peer from printing the PREFIXED line is the allowlist, not the anchor (see LINK_REFUSAL_CLASSES).
    #     The daemon-binary line is NOT a valid echo fixture: the transport has been measured emitting it
    #     BOTH ways (#2345, `pi-cell-2`), so that arm lives in (3b) instead.
    monkeypatch.setenv("ORCH_MCP_CMUX", stub(
        tmp_path, "cmux_relay.py",
        "import sys\n"
        "sys.stdout.write('no known daemon matches this route; connect with an invitation\\n')\n"
        "sys.stdout.write('peer log pid=1 nmode=owner\\n')\n", 0))
    is_err, payload = one(mod, "box.exec", {"box": "pi-cell-1", "argv": ["uname"]})
    assert is_err is False and payload["outcome"] == "RAN", payload
    assert "channel_refused" not in payload and "fail_open" not in payload, payload
    # …AND THE SAME FOR THE OTHER TWO CLASSES' ANCHORS, which arm 5 pinned for `no-known-daemon` only — and
    # for that class only its PREFIX, not its `^`. All THREE patterns carry the anchor, so all three are
    # fed a MID-LINE occurrence here: dropping `^` from any one of them reds this arm (each was verified by
    # mutation; before this, dropping it from `no-known-daemon` left the suite GREEN).
    monkeypatch.setenv("ORCH_MCP_CMUX", stub(
        tmp_path, "cmux_relay_midline.py",
        "import sys\n"
        "sys.stdout.write(\"note: cmux: link to 'pi-cell-4' exited here previously\\n\")\n"
        "sys.stdout.write(\"see cmux-tui daemon binary not found at /x for the older box\\n\")\n"
        "sys.stdout.write(\"log: cmux-tui: no known daemon matches this route (historical)\\n\")\n", 0))
    is_err, payload = one(mod, "box.exec", {"box": "pi-cell-1", "argv": ["uname"]})
    assert is_err is False and payload["outcome"] == "RAN", payload
    assert "channel_refused" not in payload, payload

    # (6) ⛔ A REFUSAL **AND** A TIMEOUT: both facts stay in the payload, and `channel_only` keeps the
    #     sentence that says `timed_out`/`truncated` are channel readings. The pre-fix ordering returned
    #     the refusal FIRST and `payload.update(refusal)` REPLACED that sentence, so `timed_out: true`
    #     arrived with nothing left saying it was not evidence about the box.
    #     ⛔ AND A NOISE LINE COMES FIRST, so `refusal` is pinned to the MATCHED line rather than to the
    #     first line of the buffer (the pre-fix field was `text.strip().splitlines()[0]`).
    refusal_text = ("cmux: warning: peer cache stale\n"
                    "cmux: link to 'pi-cell-4' exited; see "
                    "/home/cmux/.cmux/peer-links/pi-cell-4.log\n")

    def both(argv, timeout=None, cap=0):
        if "ls" in argv:
            return mod.Ran(argv, rc=0, stdout="pi-cell-4  vm-ce2c  running  reachable\n")
        return mod.Ran(argv, rc=124, stderr=refusal_text, timed_out=True)

    monkeypatch.setenv("ORCH_MCP_CMUX", "/usr/bin/true")
    monkeypatch.setattr(mod, "run", both)
    is_err, payload = one(mod, "box.exec", {"box": "pi-cell-4", "argv": ["uname"]})
    assert is_err is True and payload["outcome"] == "CHANNEL-REFUSED", payload
    assert payload["channel_refused"] == "link-refused" and payload["timed_out"] is True, payload
    assert "timed_out and truncated are CHANNEL facts" in payload["channel_only"], payload
    assert "never the command's verdict" in payload["channel_only"], payload
    # (6b) …AND `refusal` CARRIES THE MATCHED LINE, not the first line of the buffer. The pre-fix field
    #      was `text.strip().splitlines()[0]`, so any warning the transport printed first occupied the
    #      field named for the refusal while the refusal sentence was dropped.
    assert payload["refusal"].startswith("cmux: link to 'pi-cell-4' exited"), payload


def test_T_run_is_bounded_in_MEMORY_and_TIME_not_just_in_what_it_returns(monkeypatch):
    """⛔ `cap` USED TO BOUND THE RETURN VALUE AND NOT THE BUFFERED STREAM.

    `run()` used `subprocess.run(stdout=PIPE)`, which reads the WHOLE stream into memory and
    truncates afterwards — so `box.exec {"argv": ["cat", "/dev/zero"]}` buffered without limit until
    the OOM killer took the MCP server (i.e. the entire tool surface for that session), from a
    READ-ONLY, allowlisted command. Measured with this module's own `run()`: one 128 MB stream took
    peak RSS from 71.6 MB to 282.9 MB while returning 100 bytes. `timeout_s` was unbounded too
    (`int(args.get("timeout_s") or 60)`, no maximum in the schema), so it was unbounded in TIME.

    Peak RSS is not asserted here (it is not portable in CI); what IS asserted is the two bounds the
    defect violated: the return is capped AND the call TERMINATES. Post-fix measurement for the
    record: peak RSS held at 21.2 MB across every case below.
    """
    mod = server_mod(monkeypatch)
    # (a) AN ENDLESS PRODUCER: bounded by the TIMEOUT, not by RAM, and capped.
    r = mod.run(["cat", "/dev/zero"], timeout=1, cap=64)
    assert r.timed_out is True, r.to_dict()
    assert len(r.stdout) <= 64, "the cap bounds the return; got %d" % len(r.stdout)
    assert r.truncated is True, r.to_dict()
    assert r.seconds < 30, "it must not hang past its timeout; took %.1fs" % r.seconds
    # (b) A LARGE FINITE PRODUCER: capped, truncated, and rc is still the child's own.
    r = mod.run(["bash", "-c", "yes A | head -c 5000000"], timeout=60, cap=1000)
    assert r.rc == 0, r.to_dict()
    assert len(r.stdout) == 1000, "the return is capped exactly; got %d" % len(r.stdout)
    assert r.truncated is True, r.to_dict()
    # (c) A NORMAL COMMAND IS UNCHANGED — the bound must not break the ordinary case.
    r = mod.run(["echo", "hello"], timeout=5)
    assert r.ok() and r.stdout == "hello\n", r.to_dict()
    # (d) BOTH LIMITS ARE CLAMPED, never trusted from a tool argument.
    assert mod.MAX_TIMEOUT_S > 0 and mod.MAX_CAP > 0
    r = mod.run(["echo", "x"], timeout=10 ** 9, cap=10 ** 12)
    assert r.ok(), "an absurd but harmless limit must be clamped, not refused: %r" % (r.to_dict(),)
    # ⛔ AND A DEGENERATE VALUE FALLS BACK TO THE DEFAULT, NEVER TO THE MAXIMUM. `cap < 0` was mapped
    # to `MAX_CAP`, i.e. a nonsense-low request produced the LARGEST buffer — the wrong direction for
    # the very bound this fix imposes.
    assert mod.run(["echo", "x"], timeout=-5).ok(), "a negative timeout is the default, not a refusal"
    assert len(mod.run(["echo", "x"], cap=-1).stdout) == len("x\n"), "a negative cap is the default"


def test_T_the_clamp_never_rewrites_a_declared_call_site():
    """⛔ THE MAXIMUM MUST COVER THE LARGEST DECLARED CALL SITE, OR IT SILENTLY REWRITES IT.

    `pr_state` asks for `timeout=400.0` (the whole-board `gh` read). A `MAX_TIMEOUT_S` of 300 turned
    a slow-but-legitimate read into a FALSE `UNMEASURED(... timeout after 300s)` — the exact failure
    class (#3382 invariant 1: unknown is not zero) this PR exists to remove, introduced by its own
    bound. Two declarations contradicted each other and nothing tested it, so this arm parses the
    module's own call sites and reds if any declares more than the clamp allows.
    """
    import re
    src = open(_SERVER, encoding="utf-8").read()
    mod = _load(_SERVER, "orchestrator_mcp_limits")
    timeouts = [float(x) for x in re.findall(r"\btimeout=([0-9]+(?:\.[0-9]+)?)\b", src)]
    caps = [int(x) for x in re.findall(r"\bcap=([0-9]+)\b", src)]
    assert timeouts, "the scan found no timeout= literals — the regex has drifted"
    assert max(timeouts) <= mod.MAX_TIMEOUT_S, (
        "a call site declares timeout=%s but MAX_TIMEOUT_S=%s, so the clamp silently shortens it "
        "(a slow-but-legitimate read becomes a false UNMEASURED)" % (max(timeouts), mod.MAX_TIMEOUT_S))
    # ⛔ AND THE SCAN MUST SEE THE FORM IT COULD NOT — AND MUST READ CODE, NOT PROSE. `box.exec` asks
    # for `timeout_s + CHANNEL_MARGIN_S` DELIBERATELY (see CHANNEL_MARGIN_S), so the literal-only
    # regex above skipped the one site that exceeds the caller's clamp by design, and this arm (whose
    # whole job is "no declared call site may be silently rewritten") passed over the site where that
    # was happening.
    # ⛔ THE FIRST VERSION OF THIS ARM WAS ITSELF A FALSE PASS. It matched `timeout=timeout_s + 30` in
    # a COMMENT — the regex required an integer literal and the real site names a constant — so it
    # went GREEN when the margin was deleted from the call site and RED when only the comment was
    # reworded. Comments are stripped, the identifier form is matched, and the named constant is
    # RESOLVED against the module, so the assertion is about the executed call site.
    code = "\n".join(ln for ln in src.splitlines() if not ln.lstrip().startswith("#"))
    computed = re.findall(r"\btimeout=timeout_s\s*\+\s*([A-Za-z_][A-Za-z0-9_]*|[0-9]+)\b", code)
    assert computed, ("no `timeout=timeout_s + <margin>` CALL SITE — the channel margin was dropped "
                      "from the one place it is applied (or the regex has drifted)")
    resolved = []
    for token in computed:
        if token.isdigit():
            resolved.append(int(token))
        else:
            assert hasattr(mod, token), (
                "the call site names %r, which this module does not define — the margin is no longer "
                "the constant the bound is computed from" % (token,))
            resolved.append(int(getattr(mod, token)))
    assert mod.MAX_CHANNEL_TIMEOUT_S == mod.MAX_TIMEOUT_S + mod.CHANNEL_MARGIN_S
    assert max(resolved) == mod.CHANNEL_MARGIN_S, (
        "the call site asks for +%s but CHANNEL_MARGIN_S=%s — the bound covers the larger of the two, "
        "so the smaller one silently loses the margin it declares" % (max(resolved),
                                                                    mod.CHANNEL_MARGIN_S))
    assert mod.MAX_TIMEOUT_S + max(resolved) <= mod.MAX_CHANNEL_TIMEOUT_S, (
        "a computed call site asks for <clamp>+%s but MAX_CHANNEL_TIMEOUT_S=%s, so the clamp still "
        "rewrites it and the transport's own answer is discarded as CHANNEL-TIMEOUT"
        % (max(resolved), mod.MAX_CHANNEL_TIMEOUT_S))
    assert max(caps) <= mod.MAX_CAP, (
        "a call site declares cap=%s but MAX_CAP=%s" % (max(caps), mod.MAX_CAP))


def test_T_the_cap_bounds_ALLOCATION_not_only_the_return(monkeypatch):
    """⛔ THE PREVIOUS ARM COULD NOT FAIL. It asserted the two properties the OLD code already had —
    the return was already capped (`_decode(exc.stdout, cap)`) and the call already terminated
    (`timeout=`) — so reverting the whole fix left it green (verified: the pre-fix `subprocess.run`
    body passed it). `tracemalloc` makes the actual regression observable and portable, and it
    discriminates by ~8,500x: peak 0.2 MB fixed vs 1,709.4 MB reverted, same `cap=64`,
    `cat /dev/zero`, `timeout=1`.
    """
    import tracemalloc
    mod = server_mod(monkeypatch)
    tracemalloc.start()
    try:
        tracemalloc.reset_peak()
        mod.run(["cat", "/dev/zero"], timeout=1, cap=64)
        _, peak = tracemalloc.get_traced_memory()
    finally:
        tracemalloc.stop()
    assert peak < 5_000_000, (
        "`cap` must bound ALLOCATION, not only the return — an endless producer buffered %.1f MB "
        "while returning 64 bytes, which is how `box.exec` OOMed the server" % (peak / 1e6))


def test_T_lane_dispatch_maps_exits_and_the_two_measured_silent_actuators(tmp_path, monkeypatch):
    mod = server_mod(monkeypatch)
    brief = tmp_path / "brief.md"
    brief.write_text("# brief\n")
    wt = tmp_path / "wt"
    wt.mkdir()
    subprocess.run(["git", "-C", str(wt), "init", "-q"], check=True)
    subprocess.run(["git", "-C", str(wt), "commit", "-q", "--allow-empty", "-m", "x"],
                   check=True, env=dict(os.environ, GIT_AUTHOR_NAME="t", GIT_AUTHOR_EMAIL="t@t",
                                        GIT_COMMITTER_NAME="t", GIT_COMMITTER_EMAIL="t@t"))
    o = tmp_path / "o"
    (o / "bg").mkdir(parents=True)
    monkeypatch.setenv("O", str(o))

    # (a) a launcher that exits 0 and writes NO pid — the measured `launcher did not report a pid: ''`
    monkeypatch.setenv("ORCH_MCP_DISPATCH", stub(tmp_path, "d0.sh", "print('')"))
    is_err, payload = one(mod, "lane.dispatch", {"name": "L1", "worktree": str(wt),
                                                 "brief": str(brief)})
    assert is_err and payload["refused"] == "no-pid", payload

    # (b) …and with a pid file it is a result
    (o / "bg" / "L2.pid").write_text("4321\n")
    is_err, payload = one(mod, "lane.dispatch", {"name": "L2", "worktree": str(wt),
                                                 "brief": str(brief)})
    assert is_err is False and payload["pid"] == 4321

    # (c) brief-gate refusal 80 — the EXISTING vocabulary, not a new one
    monkeypatch.setenv("ORCH_MCP_DISPATCH", stub(tmp_path, "d80.sh", "print('refused')", code=80))
    is_err, payload = one(mod, "lane.dispatch", {"name": "L3", "worktree": str(wt),
                                                 "brief": str(brief)})
    assert is_err and payload["refused"] == "brief-refused"
    assert payload["refusal_vocabulary"]["80"] == "brief-refused"
    # 73 and 75 must not collapse
    assert payload["refusal_vocabulary"]["73"] != payload["refusal_vocabulary"]["75"]

    # (d) the OTHER measured silent actuator: a branch that already exists
    subprocess.run(["git", "-C", str(wt), "branch", "p0-10000"], check=True)
    is_err, payload = one(mod, "lane.dispatch", {"name": "L4", "worktree": str(wt),
                                                 "brief": str(brief), "branch": "p0-10000"})
    assert is_err and payload["refused"] == "branch-exists", payload

    # (e) `env` has NO implementation in the launcher → declared, never silently dropped
    is_err, payload = one(mod, "lane.dispatch", {"name": "L5", "worktree": str(wt),
                                                 "brief": str(brief), "env": {"K": "V"}})
    assert is_err and "UNSUPPORTED(env" in payload["env"]


def test_T_reminder_is_file_backed_and_survives_a_restart(tmp_path, monkeypatch):
    mod = server_mod(monkeypatch)
    state = tmp_path / "state"
    monkeypatch.setenv("ORCH_MCP_STATE_DIR", str(state))
    is_err, payload = one(mod, "fleet.reminder", {"action": "set", "id": "r1",
                                                  "message": "check the queue", "due_at": 1})
    assert is_err is False and (state / "reminders.json").exists()
    is_err, payload = one(mod, "fleet.reminder", {"action": "list"})
    assert is_err is False and payload["reminders"]["r1"]["message"] == "check the queue"
    assert payload["reminders"]["r1"]["delivery"] == "turn-boundary"
    # a NEW server process reads the same queue — that is "survives a session restart"
    fresh = _load(_SERVER, "orchestrator_mcp_fresh")
    is_err, payload = one(fresh, "fleet.reminder", {"action": "list"})
    assert "r1" in payload["reminders"]
    is_err, payload = one(mod, "fleet.reminder", {"action": "cancel", "id": "r1"})
    assert is_err is False and payload["cancelled"]["id"] == "r1"
    is_err, payload = one(mod, "fleet.reminder", {"action": "cancel", "id": "r1"})
    assert is_err and payload["refused"] == "no-such-reminder"
    # an unreadable queue is NOT an empty queue
    (state / "reminders.json").write_text("{not json")
    is_err, payload = one(mod, "fleet.reminder", {"action": "list"})
    assert is_err and "UNMEASURED(" in payload["reminders"]


def test_T_beat_checkpoint_reads_the_loop_safe_report_and_the_cycle_verdict(tmp_path, monkeypatch):
    mod = server_mod(monkeypatch)
    monkeypatch.setenv("ORCH_MCP_REPORT", stub(tmp_path, "rep.sh", "print('report body')"))
    o = tmp_path / "o"
    o.mkdir()
    is_err, payload = one(mod, "fleet.beat_checkpoint", {"action": "read", "hours": 6, "o": str(o)})
    assert payload["report"]["outcome"] == "READ"
    assert payload["report"]["source"].startswith("report.sh (loop-safe)")
    # no records at all is ABSENT — never HEALTHY
    assert payload["cycle_verdict"]["outcome"] in ("NO-ANSWER", "DEGRADED", "UNMEASURED"), payload
    assert is_err is True
    is_err, payload = one(mod, "fleet.beat_checkpoint", {"action": "nope"})
    assert is_err and payload["refused"] == "unknown-action"
    assert payload["allowed"] == ["read", "write"]


def test_T_read_only_mode_refuses_every_mutating_tool(tmp_path, monkeypatch):
    """The §13 Q5 seam: one switch, and every mutating tool refuses with a TYPED refusal."""
    monkeypatch.setenv("ORCH_MCP_READ_ONLY", "1")
    mod = server_mod(monkeypatch)
    calls = {
        "lane.dispatch": {"name": "L", "worktree": "/tmp", "brief": "/tmp/x"},
        "box.exec": {"box": "b", "argv": ["uname"]},
        "fleet.reminder": {"action": "set", "message": "m"},
        "fleet.beat_checkpoint": {"action": "write", "state": {"a": "b"}},
        "fleet.branch_watch": {"op": "notify", "repo": "/tmp", "branches": ["b"],
                               "workspace": "w"},
        "claim.acquire": {"repo": "/tmp", "key": "issue-1", "thread_id": "t"},
        "claim.renew": {"repo": "/tmp", "key": "issue-1", "thread_id": "t",
                        "commit": "0" * 40},
        "claim.release": {"repo": "/tmp", "key": "issue-1", "thread_id": "t",
                          "commit": "0" * 40},
        "owner_question": {"action": "triage", "question": "Should I continue?"},
    }
    assert set(calls) == set(mod.MUTATING_TOOL_NAMES), (
        "every mutating tool must be exercised by the read-only refusal test")
    for name, args in calls.items():
        is_err, payload = one(mod, name, args)
        assert is_err and payload["refused"] == "read-only", (name, payload)


def test_S21_branch_watch_answers_status_under_read_only_and_refuses_only_notify(tmp_path, monkeypatch):
    """#4340: ONE tool, two ops — the read-only switch must not take the check away with the nudge.

    A separate `status` tool plus a separate `notify` tool would make this asymmetry impossible to state
    (two names, two modes), which is why the surface is one name with `op`. The `repo` refusal is pinned
    for the same reason `claim.check`'s is: this server's cwd is `$AGENT_INFRA_PATH`, so an implicit
    repo answers about a DIFFERENT repo than the caller asked about — confidently, and wrongly.
    """
    monkeypatch.setenv("ORCH_MCP_READ_ONLY", "1")
    stub_path = stub_json(tmp_path, "bw.py", {"op": "status", "branches": [
        {"branch": "fix/1", "sha": "cafe1234", "present": True, "appeared": True,
         "moved": None, "announced_sha": None}]})
    mod = server_mod(monkeypatch, ORCH_MCP_BRANCH_WATCH=stub_path)
    is_err, payload = one(mod, "fleet.branch_watch",
                          {"op": "status", "repo": "/repo", "branches": ["fix/1"]})
    assert is_err is False, payload
    assert payload["branches"][0]["sha"] == "cafe1234"
    # the mutating arm is refused, with a typed refusal — not an error from the module
    is_err, payload = one(mod, "fleet.branch_watch",
                          {"op": "notify", "repo": "/repo", "branches": ["fix/1"],
                           "workspace": "w"})
    assert is_err is True and payload["refused"] == "read-only", payload
    # no repo, no answer
    is_err, payload = one(mod, "fleet.branch_watch", {"op": "status", "branches": ["fix/1"]})
    assert is_err is True and payload["refused"] == "repo-required", payload
    # an unreadable remote is UNMEASURED + isError, never `present: false`
    monkeypatch.setenv("ORCH_MCP_BRANCH_WATCH", stub_json(
        tmp_path, "bw3.py", {"op": "status", "unreadable": "rc=128"}, code=3))
    fresh = _load(_SERVER, "orchestrator_mcp_unreadable")
    is_err, payload = one(fresh, "fleet.branch_watch",
                          {"op": "status", "repo": "/repo", "branches": ["fix/1"]})
    assert is_err is True and payload["unreadable"], payload
    assert "branches" not in payload, payload


def test_T_the_registry_is_read_only_across_the_whole_surface(env):
    """S10: a session over the registry-touching READ tools leaves the registry's refs byte-identical.

    ⛔ NOT "over EVERY tool", which is what this said: the session below drives `tools/list` plus the
    two registry reads. The MUTATING names are covered by the read-only arm above, which requires each
    of them to be REFUSED before it touches anything — not by this comparison. A docstring that claims
    a wider scope than the body executes is the false-coverage class this suite exists to red.
    """
    mod_reg, origin, _repo, _tmp = env
    monkeypatch = pytest.MonkeyPatch()
    try:
        mod = server_mod(monkeypatch)
        before = subprocess.run(["git", "ls-remote", str(origin)], capture_output=True, text=True,
                                check=True).stdout
        rpc(mod_reg, [{"jsonrpc": "2.0", "id": 1, "method": "tools/list"},
                      {"jsonrpc": "2.0", "id": 2, "method": "tools/call",
                       "params": {"name": "lane.artifact", "arguments": {"lane": "X"}}},
                      {"jsonrpc": "2.0", "id": 3, "method": "tools/call",
                       "params": {"name": "pr.queue", "arguments": {"repo": "o/r"}}}], mod=mod)
        after = subprocess.run(["git", "ls-remote", str(origin)], capture_output=True, text=True,
                               check=True).stdout
        assert before == after
    finally:
        monkeypatch.undo()


# ── the saved-work axis of `claim.check` (owner comment 6662755371 on #3382) ──────────────────
# Two tests, each named for the failure it prevents. 222 snapshots of half-finished work sat on
# origin under `refs/wip/*` with nothing pointing at them, so an agent asked "is this claimed?",
# was told `free`, and redid work somebody had already done. The lookup is the fix; the second
# test is that the lookup can never lie by omission.


def _saved_mod():
    import importlib.util
    here = os.path.dirname(os.path.abspath(__file__))
    spec = importlib.util.spec_from_file_location("orch_srv_saved", os.path.join(here, "server.py"))
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


def test_T_saved_work_is_found_by_slug_token(tmp_path):
    """A snapshot named after the issue is REPORTED — this is the lookup that did not exist.

    Without it `claim.check` answered "unclaimed" while the work sat in `refs/wip/<slug>`, which is
    how the same task got done twice in six worktrees.
    """
    import subprocess
    origin = tmp_path / "origin.git"
    subprocess.run(["git", "init", "-q", "--bare", str(origin)], check=True)
    work = tmp_path / "work"
    subprocess.run(["git", "clone", "-q", str(origin), str(work)], check=True)
    git = lambda *a: subprocess.run(["git", "-C", str(work), *a], check=True,
                                    capture_output=True, text=True)
    subprocess.run(["git", "-C", str(work), "config", "user.email", "t@t"], check=True)
    subprocess.run(["git", "-C", str(work), "config", "user.name", "t"], check=True)
    (work / "half.sh").write_text("echo half\n")
    git("add", "half.sh")
    git("-c", "user.email=t@t", "-c", "user.name=t", "commit", "-q", "-m", "half-finished work")
    git("push", "-q", "origin", "HEAD:refs/wip/ai-9001")

    mod = _saved_mod()
    got = mod._saved_for_issue(str(work), 9001)
    assert got["count"] == 1, got
    assert not got.get("unmeasured"), got
    entry = got["matches"][0]
    assert entry["ref"] == "refs/wip/ai-9001", entry
    assert entry["age"] and "UNMEASURED" not in str(entry["age"]), entry
    assert entry["file_count"] == 1, entry
    # the coverage caveat travels with the answer: `none` must never read as "no work was in progress"
    assert got["save_coverage"] == "normal-exit-only", got
    # ⛔ AND THE READ MUST NOT WRITE THE CALLER'S CHECKOUT. It used to `git fetch` into
    # `refs/wip-remote/<slug>` INSIDE `work` — a repo mutation by a tool declared `readOnlyHint: true`
    # that `--read-only` could not refuse. Asserted on the refs, not on the code path.
    refs = subprocess.run(["git", "-C", str(work), "for-each-ref", "--format=%(refname)"],
                          check=True, capture_output=True, text=True).stdout
    assert "refs/wip-remote" not in refs, ("the saved-work read wrote the caller's checkout: %s" % refs)

    # a slug that is NOT the token must not match: `ai-90010` is a different item
    other = mod._saved_for_issue(str(work), 90010)
    assert other["count"] == 0, other
    assert other["none_means"].startswith("no snapshot was found"), other


def test_T_saved_work_counts_a_MERGE_snapshot(tmp_path):
    """⛔ THE SECOND RESCUE IS A MERGE COMMIT, AND `diff-tree` PRINTS NOTHING FOR A MERGE.

    `bg-rescue-wip.sh` commits a snapshot with `-p HEAD -p <previous snapshot>`, so the FIRST rescue is
    a single parent and every LATER one — the grace-period work, the snapshot that matters most — is a
    MERGE. `git diff-tree` emits no patch for a merge unless `-m` is passed, and exits 0, so the code
    took the MEASURED branch and published `file_count: 0` with `files: []` — invariant 1's exact
    failure (unknown reported as zero) for the wrong shape, and invisibly: the single-parent arm above
    cannot see it. Measured on real origin data (`refs/wip-remote/fix-3377-mandate-preflight` has two
    parents: `--name-only` against `^1` lists 1 file, `diff-tree` without `-m` lists none).
    """
    import subprocess
    origin = tmp_path / "origin.git"
    subprocess.run(["git", "init", "-q", "--bare", str(origin)], check=True)
    work = tmp_path / "work"
    subprocess.run(["git", "clone", "-q", str(origin), str(work)], check=True)

    def git(*a, **kw):
        return subprocess.run(["git", "-C", str(work), *a], check=True, capture_output=True,
                              text=True, **kw)

    git("config", "user.email", "t@t")
    git("config", "user.name", "t")
    (work / "one.sh").write_text("echo one\n")
    git("add", "one.sh")
    git("commit", "-q", "-m", "first rescue")
    first = git("rev-parse", "HEAD").stdout.strip()
    git("push", "-q", "origin", "HEAD:refs/wip/ai-9002")
    # the SECOND rescue: two parents, so it is a merge commit
    git("checkout", "-q", "-b", "second", first)
    (work / "two.sh").write_text("echo two\n")
    git("add", "two.sh")
    git("commit", "-q", "-m", "second rescue")
    second = git("rev-parse", "HEAD").stdout.strip()
    merged = git("commit-tree", second + "^{tree}", "-p", second, "-p", first,
                 "-m", "rescue merge").stdout.strip()
    parents = [ln for ln in git("cat-file", "-p", merged).stdout.split("\n\n")[0].splitlines()
               if ln.startswith("parent ")]
    assert len(parents) == 2, ("the fixture is not a two-parent commit: %r" % (parents,))
    git("push", "-q", "origin", "%s:refs/wip/ai-9002" % merged)

    mod = _saved_mod()
    got = mod._saved_for_issue(str(work), 9002)
    assert got["count"] == 1, got
    entry = got["matches"][0]
    assert entry["file_count"] is not None, (
        "the merge snapshot's file count is UNMEASURED rather than measured: %r" % (entry,))
    assert entry["file_count"] > 0, (
        "a MERGE snapshot published file_count 0 — `diff-tree` needs `-m` for a merge, or the "
        "count is a false zero on exactly the snapshot that matters most: %r" % (entry,))


def test_T_saved_work_reads_a_RELATIVE_origin_without_writing_the_checkout(tmp_path):
    """⛔ THE READ-ONLY FIX MUST NOT CHANGE THE ANSWER. A RELATIVE remote (`../origin.git`) is resolved
    by git against the process cwd, so fetching it from the scratch dir looks in the wrong place and
    turns a previously-measured snapshot into UNMEASURED — the safety fix buying itself with a
    behaviour change. The URL is absolutised against the caller's checkout, and the checkout still
    ends the call with the refs it started with.
    """
    import subprocess
    origin = tmp_path / "origin.git"
    subprocess.run(["git", "init", "-q", "--bare", str(origin)], check=True)
    work = tmp_path / "work"
    subprocess.run(["git", "clone", "-q", str(origin), str(work)], check=True)
    git = lambda *a: subprocess.run(["git", "-C", str(work), *a], check=True, capture_output=True,
                                    text=True)
    git("config", "user.email", "t@t")
    git("config", "user.name", "t")
    (work / "a.sh").write_text("echo a\n")
    git("add", "a.sh")
    git("commit", "-q", "-m", "work")
    git("push", "-q", "origin", "HEAD:refs/wip/ai-9001")
    git("remote", "set-url", "origin", "../origin.git")     # RELATIVE, as measured in review

    mod = _saved_mod()
    got = mod._saved_for_issue(str(work), 9001)
    assert got["count"] == 1, got
    entry = got["matches"][0]
    assert entry["file_count"] == 1, entry
    assert "UNMEASURED" not in str(entry["age"]), entry
    refs = subprocess.run(["git", "-C", str(work), "for-each-ref", "--format=%(refname)"],
                          check=True, capture_output=True, text=True).stdout
    assert "refs/wip-remote" not in refs, refs

    # ⛔ AND THE `repo` ARGUMENT ITSELF MAY BE RELATIVE — `claim.check` hands it straight to `git -C`.
    # `os.path.normpath(join(repo, url))` is only absolute when `repo` is, so with `repo='.'` the join
    # stayed RELATIVE and the fetch ran from the server's scratch dir: the same UNMEASURED regression,
    # in the one case that could silently read a DIFFERENT repository. Nothing tested it — the arm
    # above passes an absolute path, where both implementations agree.
    cwd = os.getcwd()
    try:
        os.chdir(str(work))
        rel = mod._saved_for_issue(".", 9001)
    finally:
        os.chdir(cwd)
    assert rel["count"] == 1, rel
    rel_entry = rel["matches"][0]
    assert rel_entry["file_count"] == 1, rel_entry
    assert "UNMEASURED" not in str(rel_entry["age"]), rel_entry


def test_T_saved_work_unreadable_is_unmeasured_never_none(tmp_path):
    """An unreadable registry is `UNMEASURED`, never `none` — invariant 1 on the saved axis.

    The empty-set-is-not-absence rule is the whole reason this axis exists: reporting `none` when
    the read failed is the same lie as reporting `unclaimed` when nothing was consulted.
    """
    mod = _saved_mod()
    got = mod._saved_for_issue(str(tmp_path / "not-a-checkout"), 3382)
    assert got["count"] is None, got
    assert str(got["unmeasured"]).startswith("UNMEASURED("), got
    assert "not a directory" in got["unmeasured"], got
    # and it still carries the caveat, so a caller cannot read the absence as evidence
    assert got["save_coverage"] == "normal-exit-only", got


def test_T_box_exec_refuses_a_checkout_whose_config_names_a_program(tmp_path, monkeypatch):
    """⛔ THE CLASS THAT CANNOT BE PINNED, SO IT IS REFUSED INSTEAD.

    `filter.<driver>.clean` runs for `status` on any dirty path whose `.gitattributes` names the
    driver — `status` is the ONLY admitted verb that reaches it (the `diff` half of this class is gone
    with the verb boundary). Measured: a plain `git status` in a repo with `filter.evil.clean` executes
    it, and its STDOUT becomes the blob content (so it can also forge what the verb reports).
    `merge.<driver>.driver` is a MERGE driver whose only route in was `show --remerge-diff` — and
    `show` is not an admitted verb any more, so that route is closed at the verb boundary; the key stays
    unpinnable (its NAME comes from the checkout) and refusing it remains correct either way. Their KEY
    NAMES come from the checkout, so no `-c` pin can address
    them. And a PARTIAL CLONE turns an object read into a LAZY FETCH, which runs the repo's transport
    program (`core.sshCommand`, `remote.<name>.proxy`, or an `ext::<program>` URL that survives pinning
    the helpers).

    So the exec reads the TARGET checkout's own config and refuses, naming the key. The cmux stub below
    answers the pre-check with a config file and every other invocation with `ok`, so the test drives
    the real code path rather than stubbing the check itself.
    """
    mod = server_mod(monkeypatch)
    cfg = tmp_path / "gitconfig.txt"
    argv_log = tmp_path / "argv.log"
    # the stub echoes a REAL `git config --includes --list -z` listing: NUL-separated records, key and
    # value separated by a NEWLINE — so a key containing `=` is exercised for real
    cmux = stub(tmp_path, "cmux_cfg.sh",
                "import sys, os\n"
                "args = sys.argv[1:]\n"
                "if 'config' in args:\n"
                "    open(os.environ['FAKE_ARGV_LOG'], 'a').write(' '.join(args) + '\\n')\n"
                "    sys.stdout.write(open(os.environ['FAKE_GIT_CONFIG']).read())\n"
                "else:\n"
                "    print('ok')\n")
    monkeypatch.setenv("ORCH_MCP_CMUX", cmux)
    monkeypatch.setenv("FAKE_GIT_CONFIG", str(cfg))
    monkeypatch.setenv("FAKE_ARGV_LOG", str(argv_log))

    # ⛔ THE REAL SHAPES. A plain checkout prints a RELATIVE origin (`file:.git/config`, measured on git
    # 2.43 from the root, a subdirectory and via `git -C <abs>`); only a linked worktree prints an
    # absolute `.git/worktrees/<n>/config`. A fixture that used neither certified nothing.
    REPO_ORIGIN = "file:.git/config"
    WORKTREE_ORIGIN = "file:/box/repo/.git/worktrees/lane/config.worktree"
    GLOBAL_ORIGIN = "file:/box/.gitconfig"

    def z(*records, origin=REPO_ORIGIN):
        """Render a REAL `git config --includes --list -z --show-origin` listing.

        The shape is `ORIGIN \0 KEY\nVALUE \0 ORIGIN \0 …` (verified against git 2.43). A bare string
        is a VALUELESS key (git prints just the key) and a tuple is (key, value); the distinction
        matters because a key may itself contain `=`, which is why the parser must not split on it.
        `origin` is how the pre-check tells a checkout's own config from a global one without a
        second exec.
        """
        out = []
        for rec in records:
            key, value = rec if isinstance(rec, tuple) else (rec, None)
            out.append("%s\0%s%s\0" % (origin, key, "" if value is None else "\n%s" % value))
        return "".join(out)

    for config, needle in ((z(("user.email", "a@b"), ("filter.evil.clean", "/tmp/x.sh")),
                            "filter.evil.clean"),
                           (z(("filter.lfs.process", "git-lfs filter-process")), "filter.lfs.process"),
                           (z(("merge.md.driver", "/tmp/m.sh %O %A %B")), "merge.md.driver"),
                           (z(("extensions.partialClone", "origin")), "PARTIAL CLONE"),
                           # ⛔ `extensions.partialClone` IS A REMOTE NAME, NOT A BOOLEAN: a promisor
                           # remote literally named `false`/`off` passed the shared false-set while
                           # git happily fetched from it. Presence alone must refuse.
                           (z(("extensions.partialClone", "false")), "PARTIAL CLONE"),
                           (z(("extensions.partialClone", "off")), "PARTIAL CLONE"),
                           (z(("remote.origin.promisor", "true")), "PROMISOR"),
                           # ⛔ A VALUELESS ENTRY IS `true` IN GIT and must refuse; a subsection
                           # containing `=` must not hide the key from the parser.
                           (z("remote.origin.promisor"), "PROMISOR"),
                           # ⛔ `remote.<name>.uploadpack` IS A PROGRAM on the fetch path
                           (z(("remote.origin.uploadpack", "/tmp/mark.sh")), "uploadpack"),
                           (z(("filter.a=b.clean", "/tmp/x.sh")), "filter.a=b.clean"),
                           (z(("merge.a=b.driver", "/tmp/m.sh")), "merge.a=b.driver")):
        cfg.write_text(config)
        is_err, payload = one(mod, "box.exec", {"box": "pi-cell-1", "argv": ["git", "status"]})
        assert is_err, (config, payload)
        assert payload["refused"] == "repo-config-names-a-program", (config, payload)
        assert needle in payload["reason"], (config, payload)

    # the listing is read in the scopes the VERB reads (no `--local`), NUL-separated, with includes
    assert argv_log.exists(), "the pre-check never ran"
    precheck = argv_log.read_text().strip().splitlines()[-1].split()
    assert "--includes" in precheck and "-z" in precheck, precheck
    assert "--local" not in precheck, ("the pre-check must read the EFFECTIVE config: `--local` misses "
                                        "`.git/config.worktree` and the global scope, which the verb "
                                        "does read: %r" % (precheck,))

    # a config that names NO program is fine, and the exec runs — with the pre-check REPORTED, so the
    # caller can tell a clean pre-check from one that never ran. `core.repositoryformatversion` is NOT
    # evidence any more (the arm was deleted in round 10): these fixtures are `clean` because their
    # origin is `file:.git/config`, which is the origin-shape rule — the key is decorative here.
    for config in (z(("core.repositoryformatversion", "0"), ("user.email", "a@b")),
                   z(("core.repositoryformatversion", "0"), ("core.pager", "less")),
                   z(("core.repositoryformatversion", "0"), ("remote.origin.promisor", "false")),
                   z(("core.repositoryformatversion", "0"), ("remote.origin.promisor", "off"))):
        cfg.write_text(config)
        is_err, payload = one(mod, "box.exec", {"box": "pi-cell-1", "argv": ["git", "status"]})
        assert payload.get("refused") is None, (config, payload)
        assert payload["rc"] == 0, (config, payload)
        assert payload["repo_config"] == "clean", (config, payload)

    # ⛔ AND A LISTING THAT DID NOT FIT IS A REFUSAL, NOT A CLEAN ONE. The driver here sits past
    # `MAX_CAP`; `run()` truncates and DISCARDS the remainder, so a check that trusted its output would
    # report `clean` on a config it never finished reading (measured at byte 468123 by review).
    cfg.write_text(z(("fill.k", "y" * 2_100_000), ("filter.evil.clean", "/tmp/x.sh")))
    is_err, payload = one(mod, "box.exec", {"box": "pi-cell-1", "argv": ["git", "status"]})
    assert payload.get("refused") == "repo-config-names-a-program", payload
    assert "CUT SHORT" in payload["reason"], payload

    # ⛔ NEITHER DOES A TIMEOUT FALL THROUGH TO THE EXEC. `run()` returns rc=None on a timeout, and the
    # pre-check's budget is SMALLER than the exec's — so a slow config is exactly the case that can
    # lose the pre-check and still finish the verb. Driven directly: the real function against a
    # timed-out read whose stdout ALREADY holds a dangerous key.
    real_run = mod.run
    try:
        mod.run = lambda *a, **kw: mod.Ran(
            ["git"], rc=None, timed_out=True,
            stdout=z(("core.repositoryformatversion", "0"),
                     ("filter.evil.clean", "/tmp/x.sh")))
        fault, measured = mod._repo_config_fault("cmux", "box", 60)
        assert "filter.evil.clean" in fault, fault          # the drained stdout is PARSED, not discarded
        assert measured is True
        mod.run = lambda *a, **kw: mod.Ran(["git"], rc=None, error="OSError: boom")
        fault, measured = mod._repo_config_fault("cmux", "box", 60)
        assert fault and "could not be READ" in fault, fault
        # ⛔ AND A TIMEOUT OVER A **CLEAN** LISTING STILL REFUSES. `run()` reports its own kill as
        # `rc=None`, so the `rc != 0` clause is what fires here — `timed_out` needs no separate term,
        # and claiming it did was a comment about a distinction the fixture cannot make.
        mod.run = lambda *a, **kw: mod.Ran(
            ["git"], rc=None, timed_out=True,
            stdout=z(("core.repositoryformatversion", "0")))
        fault, measured = mod._repo_config_fault("cmux", "box", 60)
        assert fault and "could not be READ" in fault, fault
        # ⛔ AND THE TRANSPORT'S OWN TIMEOUT IS rc 124, NOT `timed_out` — with the shared budget it can
        # no longer answer first, but if it does, a non-zero status must still refuse rather than
        # report `unmeasured` and run the verb.
        mod.run = lambda *a, **kw: mod.Ran(
            ["git"], rc=124, stderr="cmux: operation timed out after 60s",
            stdout=z(("core.repositoryformatversion", "0")))
        fault, measured = mod._repo_config_fault("cmux", "box", 60)
        assert fault and "could not be READ" in fault, fault
    finally:
        mod.run = real_run

    # ⛔ AND `rc 0` OUTSIDE A REPO IS NOT `clean`. Without `--local`, `git config --list` SUCCEEDS
    # outside a checkout (global+system scope only), so "no checkout" would report `clean` — the
    # conflation the tri-state exists to end. The signal is the ORIGIN SHAPE — the listing's origin is
    # the global config, not a `.git/config` — and NOT the absence of `core.repositoryformatversion`
    # (that arm was deleted in round 10; the arm immediately below proves a version-key-less checkout
    # reads `clean` from its origin).
    cfg.write_text(z(("user.email", "a@b"), ("core.pager", "less"), origin=GLOBAL_ORIGIN))
    is_err, payload = one(mod, "box.exec", {"box": "pi-cell-1", "argv": ["git", "status"]})
    assert payload.get("refused") is None, payload
    assert payload["repo_config"] == "unmeasured", payload

    # ⛔ BUT A CHECKOUT WHOSE `core.repositoryformatversion` WAS UNSET IS STILL A CHECKOUT. Deciding
    # repo presence from that ONE optional key mislabelled a real repo `unmeasured` forever — a false
    # "the check did not run" for a config that was read and clean. An origin under `/` `.git/` is now
    # the ONLY piece of evidence — the format-key arm was deleted in round 10, so there is no first
    # piece for this to be "second" to.
    for origin in (REPO_ORIGIN, WORKTREE_ORIGIN):
        cfg.write_text(z(("user.email", "a@b"), origin=origin))   # a checkout, no version key
        is_err, payload = one(mod, "box.exec", {"box": "pi-cell-1", "argv": ["git", "status"]})
        assert payload.get("refused") is None, (origin, payload)
        assert payload["repo_config"] == "clean", (origin, payload)

    # ⛔ AND FOREIGN BYTES AT THE HEAD OF THE STREAM CANNOT DESYNC THE SCAN. This repo documents that
    # the transport can prefix payload bytes (a banner line that drifted between cmux builds); a
    # POSITIONAL origin/record pairing would shift by one on a NUL-terminated banner, read every record
    # as an origin, match no anchored key and report the poisoned repo CLEAN. The pairing is by token
    # SHAPE now, so a banner is neither an origin nor a matchable key and the fault is still found.
    cfg.write_text("warning: cmux 0.1.1 available\0" + z(("filter.evil.clean", "/tmp/x.sh")))
    is_err, payload = one(mod, "box.exec", {"box": "pi-cell-1", "argv": ["git", "status"]})
    assert payload.get("refused") == "repo-config-names-a-program", payload
    assert "filter.evil.clean" in payload["reason"], payload

    # a NON-git program never pays the pre-check — asserted on the REAL argv log (the cmux stub above is
    # still installed: it logs every `config` invocation), not on its stdout.
    before = len(argv_log.read_text().splitlines()) if argv_log.exists() else 0
    is_err, payload = one(mod, "box.exec", {"box": "pi-cell-1", "argv": ["ls", "-l"]})
    assert payload.get("refused") is None, payload
    after = len(argv_log.read_text().splitlines()) if argv_log.exists() else 0
    assert after == before, ("a NON-git program paid the git pre-check: %r"
                             % (argv_log.read_text(),))


def test_T_box_exec_disables_the_program_git_config_can_name():
    """[P1, review] BEFORE THE VERB BOUNDARY, a fully-allowlisted `git diff` ran `diff.external` FROM CONFIG.

    Measured before this fix: with `diff.external` set (or `GIT_EXTERNAL_DIFF` in the env), argv
    `["git","diff"]` — every element allowlisted — spawned that program. The program allowlist bounded
    the program and the argv bounded the flags; configuration escaped both, the same class as the
    `--output` write the surface already refuses. `cmux vm exec` forwards no environment, so the
    guarantee has to travel inside the argv — and it must come LAST, because git honours the last
    occurrence of a flag and a caller-supplied `--ext-diff` would otherwise re-enable the hook.
    """
    mod = _saved_mod()
    # ⛔ THE CONFIG CLASS, NOT ONE KEY. Every repo-config key that NAMES A PROGRAM and is reachable by a
    # READ verb is pinned in the same global slot; `gpg.program` and `core.alternateRefsCommand` were
    # both measured executing on an allowlisted argv, one of them with NO flag at all
    # (`log.showSignature=true` + `gpg.program` make a plain `git show` run it).
    for key in ("core.fsmonitor=", "core.alternateRefsCommand=", "log.showSignature=false",
                "gpg.program=/bin/false", "core.pager=cat", "core.hooksPath=/dev/null",
                # ⛔ `gpg.program` IS THE OPENPGP VERIFIER ONLY. `gpg.<format>.program` is a SEPARATE
                # key per format (all three are listed by `git help --config`), so pinning the first
                # left x509/ssh signatures running a repo-named program — MEASURED, when `log` was
                # still an allowlisted verb, through `git log --show-signature`.
                "gpg.openpgp.program=/bin/false", "gpg.x509.program=/bin/false",
                "gpg.ssh.program=/bin/false"):
        assert key in mod.GIT_PIN_CONFIG, key
    assert mod.GIT_GLOBAL_FLAGS == ("--no-pager",), mod.GIT_GLOBAL_FLAGS
    expected_head = ["git"]
    for pin in mod.GIT_PIN_CONFIG:
        expected_head += ["-c", pin]
    expected_head += list(mod.GIT_GLOBAL_FLAGS)
    # ⛔ `diff` IS NO LONGER AN ADMITTED VERB (review cycle 3, P1 — the boundary moved from the flag to
    # the verb), and `_harden_argv` pins only admitted verbs, so a diff argv now comes back untouched.
    # That is the correct shape: the argv is refused BEFORE execution, so hardening it would only
    # matter to a future reader. The disarm contract is therefore pinned on the admitted verbs.
    assert mod._harden_argv(["git", "diff"]) == ["git", "diff"], mod._harden_argv(["git", "diff"])
    for admitted in ("status", "rev-parse", "ls-files"):
        pinned = mod._harden_argv(["git", admitted])
        assert pinned[:len(expected_head)] == expected_head, (admitted, pinned)
        assert pinned[len(expected_head):] == [admitted], pinned
    # `status` carries the pins and nothing else — it has no diff machinery to disarm
    assert mod._harden_argv(["git", "status"])[-1] == "status"
    assert "--no-ext-diff" not in mod._harden_argv(["git", "status"])
    # ⛔ THE DISARM CONTRACT IS NOW MOOT FOR THE ALLOWLISTED VERBS, AND THAT IS THE POINT (review cycle
    # 3, P1). The pair below used to be emitted for `diff`/`show`/`log`; those verbs are REFUSED at the
    # verb boundary now, because `git diff <file> <file>` reaches the same file contents with NO flag at
    # all (it implies `--no-index` outside a repo, and a cell's exec cwd is `/`). `_harden_argv`
    # therefore leaves a refused verb untouched — pinning a flag on an argv that never runs would be
    # decoration, and the earlier "two copies" assertions were pinning exactly that.
    assert mod._harden_argv(["git", "diff", "--dst-prefix"]) == ["git", "diff", "--dst-prefix"], \
        mod._harden_argv(["git", "diff", "--dst-prefix"])
    # ⛔ AND THE RE-ENABLING SPELLINGS NEVER REACH THE ARGV: the verb itself is refused, so no token
    # rule is needed. (An earlier revision refused every `--ex…` and thereby FALSE-BLOCKED the
    # bounded-search primitive `git ls-files --others --exclude-standard`, pinned allowed below.)
    for tok in ("--ext-diff", "--textconv", "--show-signature", "--remerge-diff"):
        assert mod._allowlisted(["git", "diff", tok])[0] is False, tok
    # the transport axis is pinned as defence in depth (the CONTROL is the fail-closed pre-check)
    assert "protocol.ext.allow=never" in mod.GIT_PIN_CONFIG
    assert "core.sshCommand=/bin/false" in mod.GIT_PIN_CONFIG
    # ⛔ THE ONE BOUNDED-SEARCH PRIMITIVE THAT MUST STAY ALLOWED — it is the reason a stem rule on
    # `--ex…` was reverted.
    assert mod._allowlisted(["git", "ls-files", "--others", "--exclude-standard"])[0] is True
    assert mod._allowlisted(["git", "ls-files", "--exclude=*.pyc"])[0] is True



def test_T_lane_dispatch_refuses_when_branch_existence_cannot_be_read(tmp_path, monkeypatch):
    """[P2, review] An UNREADABLE existence probe must not read as "the branch is free".

    The guard exists for a measured silent actuator (`fatal: a branch named 'p0-10000' already exists`
    reaching a caller as prose). Before this, a failed probe set `remote_exists = None` and the code fell
    through to DISPATCH — the guard disappearing exactly when it could not be evaluated, which is when a
    collision is most likely. Three-valued now, and ORDERED: a branch the LOCAL probe finds is still a
    measured `branch-exists`; only an absent local answer makes an unreadable remote a refusal.
    """
    import subprocess
    mod = _saved_mod()
    monkeypatch = pytest.MonkeyPatch()
    try:
        wt = tmp_path / "wt"
        wt.mkdir()
        subprocess.run(["git", "init", "-q", str(wt)], check=True)
        subprocess.run(["git", "-C", str(wt), "-c", "user.email=t@t", "-c", "user.name=t",
                        "commit", "-q", "--allow-empty", "-m", "x"], check=True)
        brief = tmp_path / "b.md"
        brief.write_text("x")
        monkeypatch.setenv("O", str(tmp_path / "o"))
        (tmp_path / "o" / "bg").mkdir(parents=True)
        # no `origin` here → the remote probe cannot be read, and the local branch does not exist
        is_err, payload = one(mod, "lane.dispatch", {"name": "L9", "worktree": str(wt),
                                                    "brief": str(brief), "branch": "p0-77777"})
        assert is_err and payload["refused"] == "branch-existence-unmeasured", payload
        assert "UNMEASURED(" in str(payload["remote"]), payload
        # a branch the LOCAL probe FINDS is a measured collision, not an abstention
        subprocess.run(["git", "-C", str(wt), "branch", "p0-77778"], check=True)
        is_err, payload = one(mod, "lane.dispatch", {"name": "L10", "worktree": str(wt),
                                                    "brief": str(brief), "branch": "p0-77778"})
        assert is_err and payload["refused"] == "branch-exists", payload
    finally:
        monkeypatch.undo()


def test_T_box_exec_refuses_the_read_back_escapes_cat_left_open():
    """[P1, review cycle 2] Removing `cat` did NOT close the file-read class, and nothing pinned it.

    Measured by the reviewer on the 0600 JEV key store: `["git","diff","--no-index","<file>","/dev/null"]`
    validated, hardened intact, needed no repo, and `_box_exec` returns stdout whatever the rc — so the
    whole file landed in the response. The removal of `cat` itself was UNPINNED (a grep for `"cat"` in
    this file returned nothing), which is how the class survived its own fix.
    """
    mod = _saved_mod()
    # the program is gone
    ok, why = mod._allowlisted(["cat", "/etc/shadow"])
    assert not ok and "not on the allowlist" in why, (ok, why)
    # …and its capability is gone too: an allowlisted program could still dump a named file
    for probe in (["git", "diff", "--no-index", "/etc/shadow", "/dev/null"],
                  ["git", "diff", "--no-index=/etc/shadow", "/dev/null"]):
        ok, why = mod._allowlisted(probe)
        # the refusal may name the token (flag era) or the verb (the current boundary) — both are
        # refusals, and pinning the exact wording would break the next time the boundary tightens
        assert not ok and ("--no-index" in why or "not on the allowlist" in why), (probe, ok, why)
    # ⛔ THE BOUNDARY IS THE VERB, NOT THE FLAG (review cycle 3, P1). `git diff` reached file contents
    # WITHOUT any flag — `git diff <file> <file>` implies `--no-index` when the operands are not repo
    # pathspecs, which is always true on a cell (its exec cwd is `/`). So `diff`/`show`/`log` are gone
    # from the allowlist entirely, and the legitimate forms are the METADATA verbs.
    for verb in ("diff", "show", "log"):
        ok, why = mod._allowlisted(["git", verb])
        assert not ok, (verb, ok, why)
        assert "not read-only" in why or "not on the allowlist" in why, (verb, why)
    for probe in (["git", "status"], ["git", "rev-parse", "HEAD"], ["git", "ls-files"], ["ls", "/tmp"]):
        assert mod._allowlisted(probe)[0], probe


def test_T_pr_queue_refuses_every_unrecognised_shape_not_just_one(tmp_path, monkeypatch):
    """[P2, review cycle 2] The shape refusal covered only `dict WITHOUT rows/prs`.

    Every other unreadable shape still fell into the loop and answered `row_count: 0, isError: false`
    — the confident empty queue invariant 1 forbids. An EMPTY LIST stays a real answer (an empty board
    is a measurement); anything unrecognised is an abstention.
    """
    mod = _saved_mod()
    monkeypatch = pytest.MonkeyPatch()
    try:
        for payload in ('{"foo": 1}', '{"rows": "nope"}', '{"rows": {}}', '42', '"a string"', '[1,2,3]'):
            ran = mod.Ran(["pr_state.py", "--json"], rc=0, stdout=payload)
            monkeypatch.setattr(mod, "run_module", lambda *a, **k: ran)
            is_err, out = mod._pr_queue(None, {"repo": "o/r"})
            assert "unmeasured" in out, (payload, out)
            assert out.get("row_count", 0) == 0 and "rows" not in out, (payload, out)
        # and an EMPTY LIST is still a legitimate measurement, not an abstention
        ran = mod.Ran(["pr_state.py", "--json"], rc=0, stdout="[]")
        monkeypatch.setattr(mod, "run_module", lambda *a, **k: ran)
        is_err, out = mod._pr_queue(None, {"repo": "o/r"})
        assert out["rows"] == [] and out["row_count"] == 0 and "unmeasured" not in out, out
    finally:
        monkeypatch.undo()


def test_T_lane_dispatch_fresh_branch_proceeds_and_remote_only_refuses(tmp_path, monkeypatch):
    """[P1, review cycle 2] `measured` is not `rc == 0`, and the two cases the guard exists for.

    `git rev-parse --verify --quiet refs/heads/<absent>` answers **rc=1 for a MEASURED ABSENCE** — that
    is how it says "no such branch". Treating `not exists.ok()` as unreadable inverted the guard: it
    refused every brand-new branch (the normal dispatch) and reported a branch the remote probe could
    SEE (`remote: true` in the same payload) as "unmeasured". These two arms are the ones missing.
    """
    import subprocess
    mod = _saved_mod()
    monkeypatch = pytest.MonkeyPatch()
    try:
        origin = tmp_path / "origin.git"
        subprocess.run(["git", "init", "-q", "--bare", str(origin)], check=True)
        wt = tmp_path / "wt"
        subprocess.run(["git", "clone", "-q", str(origin), str(wt)], check=True)
        subprocess.run(["git", "-C", str(wt), "-c", "user.email=t@t", "-c", "user.name=t",
                        "commit", "-q", "--allow-empty", "-m", "x"], check=True)
        subprocess.run(["git", "-C", str(wt), "push", "-q", "origin", "HEAD:refs/heads/main"], check=True)
        brief = tmp_path / "b.md"
        brief.write_text("x")
        monkeypatch.setenv("O", str(tmp_path / "o"))
        (tmp_path / "o" / "bg").mkdir(parents=True)

        # (a) a FRESH branch, both probes readable → the dispatch must PROCEED (pid from the launcher)
        (tmp_path / "o" / "bg" / "F1.pid").write_text("999\n")
        monkeypatch.setenv("ORCH_MCP_DISPATCH", stub(tmp_path, "d-ok.sh", "print('launched')"))
        is_err, payload = one(mod, "lane.dispatch", {"name": "F1", "worktree": str(wt),
                                                    "brief": str(brief), "branch": "brand-new"})
        assert is_err is False and payload.get("pid") == 999, payload

        # (b) a branch that exists ONLY on the remote → a MEASURED collision, not an abstention
        subprocess.run(["git", "-C", str(wt), "push", "-q", "origin",
                        "HEAD:refs/heads/remote-only"], check=True)
        (tmp_path / "o" / "bg" / "F2.pid").write_text("998\n")
        is_err, payload = one(mod, "lane.dispatch", {"name": "F2", "worktree": str(wt),
                                                    "brief": str(brief), "branch": "remote-only"})
        assert is_err and payload["refused"] == "branch-exists", payload
    finally:
        monkeypatch.undo()


def test_T_lane_dispatch_local_field_and_unreadable_local_probe(tmp_path, monkeypatch):
    """[P2 x2, review cycle 3] Two halves of the same guard that nothing pinned.

    (a) A MEASURED absence (rc=1 from `rev-parse --verify --quiet`) must not be labelled UNMEASURED. The
        decision was right and the field lied about why, sending the reader to debug a local probe that
        had answered correctly while the remote was the thing that needed fixing.
    (b) `exists.rc in (0, 1)` is load-bearing: without it, a probe that could not RUN (rc=128 — a
        non-repo worktree) reads as a measured absence and the dispatch proceeds. That mutation left the
        whole selection green, so this arm constructs the case.
    """
    import subprocess
    mod = _saved_mod()
    monkeypatch = pytest.MonkeyPatch()
    try:
        brief = tmp_path / "b.md"
        brief.write_text("x")
        monkeypatch.setenv("O", str(tmp_path / "o"))
        (tmp_path / "o" / "bg").mkdir(parents=True)

        # (a) repo WITH a worktree but NO origin → local probe ANSWERS (rc=1, measured absent),
        #     remote probe fails → refusal, and `local` must be False, not UNMEASURED.
        wt = tmp_path / "wt"
        wt.mkdir()
        subprocess.run(["git", "init", "-q", str(wt)], check=True)
        subprocess.run(["git", "-C", str(wt), "-c", "user.email=t@t", "-c", "user.name=t",
                        "commit", "-q", "--allow-empty", "-m", "x"], check=True)
        is_err, payload = one(mod, "lane.dispatch", {"name": "P1", "worktree": str(wt),
                                                    "brief": str(brief), "branch": "nope-1"})
        assert is_err and payload["refused"] == "branch-existence-unmeasured", payload
        assert payload["local"] is False, payload          # MEASURED, not UNMEASURED
        assert "UNMEASURED(" in str(payload["remote"]), payload

        # (b) worktree is NOT a repo (the local probe cannot RUN, rc=128) WITH A READABLE ORIGIN whose
        #     branch list is empty. Both probes are stubbed because that is the only way to build this
        #     state portably — without the stub, `origin` is simply unreadable and the refusal fires on
        #     the REMOTE axis, so the arm would pass with the `rc in (0, 1)` guard removed (review
        #     cycle 4, P2: the guard's label was pinned, its decision was not).
        notrepo = tmp_path / "notrepo"
        notrepo.mkdir()
        def _stubbed_run(argv, *a, **k):
            if "rev-parse" in argv:          # local probe: COULD NOT RUN
                return mod.Ran(list(argv), rc=128, stderr="fatal: not a git repository")
            return mod.Ran(list(argv), rc=0, stdout="")   # remote probe: READ, and empty
        monkeypatch.setattr(mod, "run", _stubbed_run)
        (tmp_path / "o" / "bg" / "P2.pid").write_text("777\n")
        monkeypatch.setenv("ORCH_MCP_DISPATCH", stub(tmp_path, "d-ok2.sh", "print('launched')"))
        is_err, payload = one(mod, "lane.dispatch", {"name": "P2", "worktree": str(notrepo),
                                                    "brief": str(brief), "branch": "nope-2"})
        assert is_err and payload["refused"] == "branch-existence-unmeasured", payload
        assert "UNMEASURED(" in str(payload["local"]), payload
        # and the remote axis is genuinely MEASURED here — this is what makes the assertion above
        # discriminate on `rc in (0, 1)` rather than on an unreadable remote
        assert payload["remote"] is False, payload
    finally:
        monkeypatch.undo()


def test_T_box_exec_refuses_the_git_help_execution_channel():
    """[P1, review cycle 5] `git <admitted-verb> --help` executes a CONFIG-NAMED program.

    Measured on three verbs, from cwd `/` as well as inside a repo: `--help` does not print text, it
    renders the manual through `man.<tool>.cmd` / `man.viewer`, both of which name a program and both of
    which come from the repo's (or the box's global) config. It cannot be pinned — every `-c man.*` value
    tried still ran the repo's driver — and `_repo_config_fault` reads such a repo as CLEAN, so this
    refusal is the only closure. `-h` stays allowed: rc=129, usage text, no execution.
    """
    mod = _saved_mod()
    for argv in (["git", "status", "--help"], ["git", "rev-parse", "--help"],
                 ["git", "ls-files", "--help"], ["git", "status", "--help=web"]):
        ok, why = mod._allowlisted(argv)
        assert not ok, argv
        assert "--help" in why, (argv, why)
    # the short form is not an execution channel and stays admitted
    assert mod._allowlisted(["git", "status", "-h"])[0]
    assert mod._allowlisted(["git", "status"])[0]


def test_T_pin_the_help_boundary_shapes():
    """[P3, review cycle 5] The refusal must be 'THESE SHAPES', not 'anything containing help'.

    An over-broad rule (`if "help" in low:`) would false-block `-help`, which git treats as an unknown
    option (measured: rc=129, usage text, no execution). This arm pins both directions so the widening is
    a red, not a silent regression: refused forms stay refused, and the harmless spellings stay admitted.
    """
    mod = _saved_mod()
    for argv in (["git", "status", "--help"], ["git", "status", "--HELP"],
                 ["git", "status", "--Help=web"], ["git", "status", "--help="],
                 ["git", "rev-parse", "--help"], ["git", "ls-files", "--help"]):
        ok, why = mod._allowlisted(argv)
        assert not ok and "--help" in why, (argv, ok, why)
    # these are NOT execution channels (measured: usage text / unknown option / literal echo)
    for argv in (["git", "status", "-h"], ["git", "status", "-help"],
                 ["git", "status", "--hel"], ["git", "status", "--help-all"]):
        assert mod._allowlisted(argv)[0], argv


# ── S16 / S17 — the `pi` PROCESS population (#1777, #2921): a DELTA on lane.list ──────────────
#
# The population this reports is the one NO session store can contain: an orchestrator lane runs
# `pi -p --no-session`, writes no transcript and no cmux store record, and is therefore absent from
# every session-store population BY CONSTRUCTION (measured 2026-10-27: 29 processes, 2.64 GB, and an
# hour of hand-measurement was the only instrument that saw them). `lane.list` answered from the
# REGISTRY alone reported none of them and said nothing about it — an absence read as a clean bill.

def test_S16_lane_list_pool_reports_the_process_population_and_its_one_verdict_source(env, tmp_path,
                                                                                    monkeypatch):
    """The census is `orphan-reap.py --pool pi --json`, WRAPPED — same four states, same predicate."""
    census = {
        "pool": "pi", "sample_s": 15.0, "tolerance_s": 0.1, "fence_s": 3, "outlier_factor": 3,
        "idle_floor_s": 86400,
        "counts": {"LIVE": 1, "PARKED-REAPABLE": 1, "KEEP-HUMAN": 0, "UNVERIFIABLE": 0},
        "rows": [
            # the class #1777 is about: a pi with NO transcript at all (`--no-session`)
            {"pid": 4242, "state": "PARKED-REAPABLE", "reason": "parked-and-retired",
             "transcript": None, "cpu_delta": 0.0, "age_h": None, "etime": "23:58:11",
             "canon": None, "binding": "unbound", "readings": {}},
            {"pid": 4343, "state": "LIVE", "reason": "cpu-advancing", "transcript": None,
             "cpu_delta": 9.9, "age_h": None, "etime": "00:03:00", "canon": None,
             "binding": "unbound", "readings": {}},
        ],
    }
    monkeypatch.setenv("ORCH_MCP_ORPHAN_REAP", stub_json(tmp_path, "orphan_reap.py", census))
    registry, _origin, _repo, _tmp = env
    _is_err, payload = call(registry, "lane.list", {"pool": True})
    pool = payload["pool"]
    assert payload["pool_requested"] is True
    assert pool["population"] == "pi-process-pool", pool
    assert pool["counts"]["PARKED-REAPABLE"] == 1
    assert pool["source"].endswith("orphan-reap.py --pool pi --json")
    # ⛔ THE MANDATE IS "ONE VERDICT FUNCTION, NEVER A SECOND" — the wrapper must SAY which one it uses
    assert "liveness.py::evaluate" in pool["verdict_source"]
    # the row that has no transcript is carried as such, not dropped: that IS the population
    assert [r["transcript"] for r in pool["rows"]] == [None, None]
    # ⛔ a SHORT CPU WINDOW is not progress, and the declaration says so where a caller will read it
    assert "short" in pool["declaration"]["cpu_basis"].lower()
    assert pool["measured_at"] > 0


def test_S17_an_unreadable_pi_pool_is_UNMEASURED_and_never_a_census_of_zero(env, tmp_path, monkeypatch):
    """`counts: null` (the census could not be read) must never render as `LIVE: 0`.

    This is the FALSE CLEAN class at the heart of #2921: "0 to reap" is a reading, and a read that
    failed is a DIFFERENT reading. `orphan-reap.py` keeps the two apart on its own stdout by emitting
    `counts: null` + `error`; the wrapper must pass that abstention through instead of defaulting.
    """
    unreadable = {"pool": "pi", "error": "ps-unreadable", "counts": None, "rows": [], "gates": None}
    registry, _origin, _repo, _tmp = env
    monkeypatch.setenv("ORCH_MCP_ORPHAN_REAP",
                       stub_json(tmp_path, "orphan_reap_bad.py", unreadable, code=2))
    _is_err, payload = call(registry, "lane.list", {"pool": True})
    pool = payload["pool"]
    assert "counts" not in pool, pool
    assert pool["unmeasured"].startswith("UNMEASURED(pi pool census + ps-unreadable)"), pool
    assert pool["exit_code"] == 2
    # a prose document from a successful run is a PARSE failure, never "the command failed"
    monkeypatch.setenv("ORCH_MCP_ORPHAN_REAP",
                       stub(tmp_path, "orphan_reap_prose.py", "print('the pool is empty')"))
    _is_err, payload = call(registry, "lane.list", {"pool": True})
    assert "not JSON" in payload["pool"]["unmeasured"], payload["pool"]


def test_S18_the_pi_pool_is_never_omitted_from_the_payload(env):
    """Not asking is a DECLARED gap, not a silent one.

    A payload with no `pool` key reads as "nothing to report", which is exactly the FALSE CLEAN this
    population was hidden behind. The key is always present; when the census was not run it carries
    the reason, in the same shape `liveness` uses for its own unrequested arm.
    """
    registry, _origin, _repo, _tmp = env
    _is_err, payload = call(registry, "lane.list", {})
    assert payload["pool_requested"] is False
    assert payload["pool"].startswith("UNMEASURED(pool + not requested:"), payload["pool"]
    # and the argument the caller must pass is named in the message a client can read
    assert "pool:true" in payload["pool"]


# ════════════════════════════════════════════════════════════════════════════════════════════════
# #4386 — REMOTE cloud-cell dispatch
#
# The behaviours, at the coarsest grain that still fails when the behaviour is wrong:
#   1. a remote dispatch DELEGATES to the wrapped CLI with a minted dispatch id and the declared budget;
#   2. the WRAPPER owns the ambiguity when the CLI's answer is unusable;
#   3. a CLI-reported refusal arrives typed, not as prose;
#   4. `--read-only` refuses BEFORE the box is resolved (nothing on the wire);
#   5. validation happens before delegation (a refused request never reaches the CLI);
#   6. the local path is hardened the same way, and exit 75 is disambiguated from the worker's record;
#   7. the refusal vocabulary agrees with the five shell DECLARERS.
# ════════════════════════════════════════════════════════════════════════════════════════════════


def _git_worktree(tmp_path):
    wt = tmp_path / "wt"
    wt.mkdir()
    subprocess.run(["git", "-C", str(wt), "init", "-q"], check=True)
    subprocess.run(["git", "-C", str(wt), "commit", "-q", "--allow-empty", "-m", "x"], check=True,
                   env=dict(os.environ, GIT_AUTHOR_NAME="t", GIT_AUTHOR_EMAIL="t@t",
                            GIT_COMMITTER_NAME="t", GIT_COMMITTER_EMAIL="t@t"))
    return wt


def test_T_lane_dispatch_remote_delegates_with_a_minted_id_and_the_declared_budget(tmp_path,
                                                                                  monkeypatch):
    mod = server_mod(monkeypatch)
    brief = tmp_path / "brief.md"
    brief.write_text("# brief\n")
    monkeypatch.setenv("ORCH_MCP_REMOTE_DISPATCH", stub_json(
        tmp_path, "rd_ok.py",
        {"outcome": "LAUNCHED", "dispatch_id": "abcdef0123456789", "pid": 4242,
         "log": "/cell/orchestrator/bg/L1.log", "worktree": "/cell/repo/.worktrees/L1",
         "vm_id": "pi-cell-1", "log_artifact_note": "see agent-infra#4387"}))

    is_err, payload = one(mod, "lane.dispatch",
                          {"name": "L1", "brief": str(brief), "box": "pi-cell-1",
                           "repo": "daniel-ospina/agent-infra", "branch": "feat/x",
                           "surface": "auto"})
    assert is_err is False, payload
    assert payload["outcome"] == "LAUNCHED" and payload["pid"] == 4242
    # a dispatch id was MINTED (16 hex) and travelled to the CLI
    assert re.match(r"^[a-f0-9]{8,32}$", payload["dispatch_id"]), payload["dispatch_id"]
    argv = payload["argv"]
    assert "--dispatch-id" in argv and argv[argv.index("--dispatch-id") + 1] == payload["dispatch_id"]
    assert argv[argv.index("--surface") + 1] == "auto"
    # the declared wall budget is the one the plan fixes, and it is inside the channel clamp
    assert argv[argv.index("--deadline-s") + 1] == "360"
    assert payload["refusal_vocabulary"]["86"] == "not-a-pr"
    assert payload["refusal_vocabulary"]["87"] == "network-refused"
    assert len(payload["refusal_vocabulary"]) == 17


def test_T_lane_dispatch_remote_forwards_t3_metadata_and_omits_default_surface(
        tmp_path, monkeypatch):
    mod = server_mod(monkeypatch)
    brief = tmp_path / "brief.md"
    brief.write_text("# brief\n")
    monkeypatch.setenv("ORCH_MCP_REMOTE_DISPATCH", stub_json(
        tmp_path, "rd_t3.py",
        {"outcome": "LAUNCHED", "dispatch_id": "abcdef0123456789",
         "worktree": "/cell/tortoise", "vm_id": "pi-cell-2",
         "surface": "t3", "thread_id": "mcp:4971",
         "thread_link": "https://app.t3.codes/threads/env/mcp%3A4971",
         "waiting_for_input": False, "t3_status": "running"}))

    is_err, payload = one(mod, "lane.dispatch",
                          {"name": "L-t3", "brief": str(brief), "box": "pi-cell-2",
                           "repo": "daniel-ospina/tortoise", "branch": "feat/4971"})
    assert is_err is False, payload
    assert "--surface" not in payload["argv"]
    assert payload["surface"] == "t3"
    assert payload["thread_id"] == "mcp:4971"
    assert payload["thread_link"] == "https://app.t3.codes/threads/env/mcp%3A4971"
    assert payload["waiting_for_input"] is False
    assert payload["t3_status"] == "running"

    monkeypatch.setenv("ORCH_MCP_REMOTE_DISPATCH", stub_json(
        tmp_path, "rd_fb.py",
        {"outcome": "LAUNCHED", "dispatch_id": "abcdef0123456789",
         "worktree": "/cell/tortoise/.worktrees/L-fb", "vm_id": "pi-cell-2",
         "surface": "headless", "t3_fallback_reason": "no tunnel"}))
    is_err_fb, payload_fb = one(mod, "lane.dispatch",
                                {"name": "L-fb", "brief": str(brief), "box": "pi-cell-2",
                                 "repo": "daniel-ospina/tortoise", "branch": "feat/4971-fb"})
    assert is_err_fb is False, payload_fb
    assert payload_fb["surface"] == "headless"
    assert payload_fb["t3_fallback_reason"] == "no tunnel"


def test_T_lane_dispatch_remote_wrapper_owns_the_ambiguity(tmp_path, monkeypatch):
    """An unusable CLI answer is AMBIGUOUS — never "nothing started", and never a retry."""
    mod = server_mod(monkeypatch)
    brief = tmp_path / "brief.md"
    brief.write_text("# brief\n")
    monkeypatch.setenv("ORCH_MCP_REMOTE_DISPATCH",
                       stub(tmp_path, "rd_noise.py", "print('<<transport noise>>')"))
    is_err, payload = one(mod, "lane.dispatch",
                          {"name": "L2", "brief": str(brief), "box": "pi-cell-1",
                           "worktree": "/cell/repo/.worktrees/L2"})
    assert is_err is True
    assert payload["outcome"] == "AMBIGUOUS"
    assert payload["started"] == "unknown" and payload["retry_safe"] is False
    assert payload["dispatch_id"] in payload["next_action"]
    assert "verify" in payload["next_action"]


def test_T_lane_dispatch_remote_refusal_arrives_typed(tmp_path, monkeypatch):
    mod = server_mod(monkeypatch)
    brief = tmp_path / "brief.md"
    brief.write_text("# brief\n")
    monkeypatch.setenv("ORCH_MCP_REMOTE_DISPATCH", stub_json(
        tmp_path, "rd_ref.py",
        {"outcome": "box-not-found", "refused": "box-not-found",
         "detail": "no box has that NAME or LABEL", "retry_safe": True}))
    is_err, payload = one(mod, "lane.dispatch",
                          {"name": "L3", "brief": str(brief), "box": "nope",
                           "worktree": "/cell/repo/.worktrees/L3"})
    assert is_err is True and payload["refused"] == "box-not-found"


def test_T_lane_dispatch_remote_never_reaches_the_wire_under_read_only(tmp_path, monkeypatch):
    marker = tmp_path / "invoked"
    fake = stub(tmp_path, "rd_marker.py",
                "import pathlib\npathlib.Path(%r).write_text('yes')\nprint('{}')" % str(marker))
    monkeypatch.setenv("ORCH_MCP_REMOTE_DISPATCH", fake)
    monkeypatch.setenv("ORCH_MCP_READ_ONLY", "1")
    brief = tmp_path / "brief.md"
    brief.write_text("# brief\n")
    mod = server_mod(monkeypatch)
    is_err, payload = one(mod, "lane.dispatch",
                          {"name": "L4", "brief": str(brief), "box": "pi-cell-1",
                           "worktree": "/cell/repo/.worktrees/L4"})
    assert is_err is True and payload["refused"] == "read-only"
    assert not marker.exists(), "read-only must refuse before anything is executed"


def test_T_lane_dispatch_validates_before_delegating(tmp_path, monkeypatch):
    """Every one of these is refused LOCALLY, so the CLI is never invoked (the marker proves it)."""
    marker = tmp_path / "invoked2"
    monkeypatch.setenv("ORCH_MCP_REMOTE_DISPATCH",
                       stub(tmp_path, "rd_marker2.py",
                            "import pathlib\npathlib.Path(%r).write_text('yes')\nprint('{}')"
                            % str(marker)))
    mod = server_mod(monkeypatch)
    brief = tmp_path / "brief.md"
    brief.write_text("# brief\n")
    cases = [
        ({"name": "../../etc/passwd", "brief": str(brief), "worktree": "/tmp"}, "usage"),
        ({"name": "L", "brief": str(brief), "box": "pi-cell-1", "provider": "deepseek"}, "usage"),
        ({"name": "L", "brief": str(brief), "worktree": "/tmp", "backstop_s": 0}, "usage"),
        ({"name": "L", "brief": str(brief), "worktree": "/tmp", "backstop_s": True}, "usage"),
        ({"name": "L", "brief": str(brief), "worktree": "/tmp", "settle_s": 1}, "usage"),
        ({"name": "L", "brief": str(brief), "worktree": "/tmp", "reuse_worktree": True},
         "remote-only-param"),
        ({"name": "L", "brief": str(brief), "worktree": "/tmp", "surface": "t3"},
         "remote-only-param"),
        ({"name": "L", "brief": str(brief), "box": "pi-cell-1", "surface": "bogus"},
         "usage"),
        ({"name": "L", "brief": str(brief), "box": "-carrier", "worktree": "/tmp"}, "usage"),
    ]
    for args, expected in cases:
        is_err, payload = one(mod, "lane.dispatch", args)
        assert is_err is True, (args, payload)
        assert payload["refused"] == expected, (args, payload)
    assert not marker.exists(), "a refused request must never reach the wrapped CLI"


def test_T_run_pops_a_None_env_value_and_run_module_forwards_env(tmp_path, monkeypatch):
    """Removing an inherited variable is the ONLY defence available against `GIT_*` retargeting."""
    mod = server_mod(monkeypatch)
    show = stub(tmp_path, "show_env.py",
                "import os\nprint(os.environ.get('GIT_CONFIG_GLOBAL', 'unset'))")
    ran = mod.run([sys.executable, show], timeout=20.0,
                  env={"GIT_CONFIG_GLOBAL": None})
    assert ran.rc == 0 and ran.stdout.strip() == "unset", ran.stdout

    # …and through run_module, which had no `env` parameter at all before #4386
    monkeypatch.setenv("ORCH_MCP_LANE_WIP", show)
    ran = mod.run_module(mod.Modules(), "lane_wip", [], timeout=20.0,
                         env={"GIT_CONFIG_GLOBAL": "/tmp/planted", "PI_LANE_MODEL": "m"})
    assert ran.rc == 0 and ran.stdout.strip() == "/tmp/planted"


def test_T_lane_dispatch_local_hardens_and_disambiguates_exit_75(tmp_path, monkeypatch):
    mod = server_mod(monkeypatch)
    wt = _git_worktree(tmp_path)
    brief = tmp_path / "brief.md"
    brief.write_text("# brief\n")
    o = tmp_path / "o"
    (o / "bg").mkdir(parents=True)
    monkeypatch.setenv("O", str(o))
    # a planted GIT_CONFIG_GLOBAL must not survive into the launcher's environment
    monkeypatch.setenv("GIT_CONFIG_GLOBAL", "/tmp/planted-gitconfig")
    monkeypatch.setenv("ORCH_MCP_DISPATCH", stub(
        tmp_path, "d_local.py",
        "import os, sys\nprint('GIT=', os.environ.get('GIT_CONFIG_GLOBAL','unset'))\n"
        "print('ARGV=', sys.argv[1:])",
        code=75))
    # (a) exit 75 with a load-ceiling worker record and no agent turn → the WORKER's code wins
    (o / "bg" / "L75.rc").write_text("76\n")
    (o / "bg" / "L75.log").write_text("[agent] provider=deepseek model=deepseek-flash\n")
    is_err, payload = one(mod, "lane.dispatch", {"name": "L75", "worktree": str(wt),
                                                 "brief": str(brief), "kind": "prfix"})
    assert is_err is True and payload["refused"] == "capacity-refused", payload
    assert payload["dispatcher_exit_code"] == 75 and payload["worker_exit_code"] == 76
    assert payload["agent_ran"] is False
    # the 4th positional is OCCUPIED when `kind` is given without a backstop
    assert "ARGV= ['L75', '%s', '%s', '', 'prfix']" % (str(wt), str(brief)) in payload["stdout"]
    assert "GIT= unset" in payload["stdout"], payload["stdout"]

    # (b) a REAL agent turn ran and exited 75 → failed-early, not a load ceiling
    (o / "bg" / "L76.rc").write_text("75\n")
    (o / "bg" / "L76.log").write_text("[agent] provider=deepseek\n[timeout] agent pid=999\n")
    is_err, payload = one(mod, "lane.dispatch", {"name": "L76", "worktree": str(wt),
                                                 "brief": str(brief)})
    assert payload["refused"] == "failed-early" and payload["agent_ran"] is True


DECLARER_FILES = ("spawn-gate.sh", "repo-target.sh", "brief-gate.sh", "key-gate.sh", "adopt-fix.sh")
DECLARER_RE = re.compile(r"^\s*(?:export\s+)?([A-Z][A-Z0-9_]*)=(7[0-9]|8[0-9])\s*$")


def test_T_the_refusal_vocabulary_matches_the_five_shell_declarers():
    """The AUTHORITATIVE parity: every declared 70..89 code reaches the caller with a NAME.

    A code that a declarer defines and this table omits arrives as `None`, which reads as "no refusal" —
    the silent-actuator shape. `ADOPT_DEFERRED` (79) is subtracted because it is a deferral, not a
    refusal; `2` ("usage") is subtracted because it is the CLI's own, declared in no shell file.
    """
    mod = _load(_SERVER, "orchestrator_server_parity")
    here = os.path.dirname(os.path.abspath(__file__))
    harness = os.path.abspath(os.path.join(here, "..", "..", "scripts", "orchestrator-harness"))
    declared, seen_files = set(), 0
    for name in DECLARER_FILES:
        path = os.path.join(harness, name)
        assert os.path.isfile(path), "the declarer %s is absent — the parity scan cannot run" % name
        seen_files += 1
        with open(path, errors="replace") as fh:
            for line in fh:
                match = DECLARER_RE.match(line)
                if match:
                    declared.add(int(match.group(2)))
    assert seen_files == 5
    assert declared, "the declarer scan produced nothing — an empty scan verifies nothing"
    assert (set(mod.DISPATCH_REFUSALS) - {2}) == (declared - {79}), (
        "the refusal table drifted from the declarers: table=%r declared=%r"
        % (sorted(set(mod.DISPATCH_REFUSALS)), sorted(declared)))


def test_T_a_poisoned_GIT_DIR_does_not_defeat_the_local_branch_guard(tmp_path, monkeypatch):
    """`GIT_DIR` OUTRANKS `-C`, so a scrubbed probe and an unscrubbed one measure DIFFERENT repos.

    Measured with git: `GIT_DIR=<foreign>/.git git -C <wt> rev-parse --verify refs/heads/X` answers about
    the FOREIGN repo. The remote probe was scrubbed and the local one was not, so a branch that exists in
    the worktree read ABSENT locally while the (scrubbed) remote probe also read absent — neither refusal
    arm fired and the dispatch proceeded, which is the guard failing open exactly where it exists to
    refuse. Both probes now carry the same scrubbed env.
    """
    mod = server_mod(monkeypatch)
    wt = _git_worktree(tmp_path)
    # the branch exists ONLY in this worktree
    subprocess.run(["git", "-C", str(wt), "branch", "feat/local"], check=True)
    (tmp_path / "foreign").mkdir(exist_ok=True)
    foreign = _git_worktree(tmp_path / "foreign")
    brief = tmp_path / "brief.md"
    brief.write_text("# brief\n")
    o = tmp_path / "o"
    (o / "bg").mkdir(parents=True)
    monkeypatch.setenv("O", str(o))
    monkeypatch.setenv("ORCH_MCP_DISPATCH", stub(tmp_path, "d_ok.py", "print('')"))
    # a poisoned GIT_DIR pointing at the FOREIGN repo, which does NOT have the branch
    monkeypatch.setenv("GIT_DIR", str(foreign / ".git"))
    is_err, payload = one(mod, "lane.dispatch",
                          {"name": "LG", "worktree": str(wt), "brief": str(brief),
                           "branch": "feat/local"})
    assert is_err is True, payload
    assert payload["refused"] == "branch-exists", payload


def test_T_a_bad_kind_is_a_typed_usage_refusal_not_an_ambiguity(tmp_path, monkeypatch):
    """`kind="bogus"` used to reach argparse, exit 2 with an EMPTY stdout, and be reported as
    `AMBIGUOUS / retry_safe: false` — a false claim about the world for a request that never touched the
    wire. The LOCAL path answers the same input with a typed `usage`; the remote path now agrees, and it
    refuses BEFORE delegating (the marker proves nothing ran).
    """
    marker = tmp_path / "invoked_kind"
    monkeypatch.setenv("ORCH_MCP_REMOTE_DISPATCH",
                       stub(tmp_path, "rd_kind.py",
                            "import pathlib\npathlib.Path(%r).write_text('yes')\nprint('{}')"
                            % str(marker)))
    mod = server_mod(monkeypatch)
    brief = tmp_path / "brief.md"
    brief.write_text("# brief\n")
    is_err, payload = one(mod, "lane.dispatch",
                          {"name": "LK", "brief": str(brief), "box": "pi-cell-1",
                           "worktree": "/cell/repo/.worktrees/LK", "kind": "bogus"})
    assert is_err is True, payload
    assert payload["refused"] == "usage", payload
    assert "ambigu" not in str(payload.get("outcome", "")).lower()
    assert not marker.exists(), "a usage error must be caught before anything is executed"


# ── #4699 — bounded liveness probes and isolated MCP tool dispatch ───────────────────────────

def _sleeping_lib(tmp_path, name="pid_sleep.sh", seconds=5):
    path = tmp_path / name
    path.write_text("#!/usr/bin/env bash\nsleep %s\necho holder\n" % seconds)
    os.chmod(path, 0o755)
    return str(path)


def _sleeping_lane_status_stub(tmp_path, marker, name="lane_status_sleep.sh", seconds=5):
    if (isinstance(seconds, bool) or not isinstance(seconds, (int, float))
            or not math.isfinite(seconds) or seconds < 0):
        raise ValueError("seconds must be a finite non-negative number, got %r" % (seconds,))
    if float(seconds).is_integer():
        sleep_arg = str(int(seconds))
    else:
        sleep_arg = ("%f" % float(seconds)).rstrip("0").rstrip(".")
    path = tmp_path / name
    # exec replaces /bin/sh so server.py:run()'s proc.kill() terminates sleep directly and closes pipes.
    path.write_text(
        "#!/bin/sh\n"
        "printf '1\\n' >> %s\n"
        "exec sleep %s\n" % (shlex.quote(str(marker)), shlex.quote(sleep_arg)),
        encoding="utf-8",
    )
    os.chmod(path, 0o755)
    return str(path)


class _QueueStdin:
    def __init__(self):
        import queue
        self.q = queue.Queue()

    def put(self, obj):
        self.q.put(obj)

    def close(self):
        self.q.put(None)

    def __iter__(self):
        return self

    def __next__(self):
        item = self.q.get()
        if item is None:
            raise StopIteration
        return item


class _EventStdout:
    def __init__(self):
        import threading
        self.lock = threading.Lock()
        self.cond = threading.Condition(self.lock)
        self.buf = ""
        self.responses = []

    def write(self, text):
        import time
        with self.cond:
            self.buf += text
            while "\n" in self.buf:
                line, self.buf = self.buf.split("\n", 1)
                if line.strip():
                    self.responses.append((time.monotonic(), json.loads(line)))
            self.cond.notify_all()
        return len(text)

    def flush(self):
        pass

    def wait_for_id(self, msg_id, timeout=3.0):
        import time
        end = time.monotonic() + timeout
        with self.cond:
            while True:
                for t, resp in self.responses:
                    if resp.get("id") == msg_id:
                        return t, resp
                rem = end - time.monotonic()
                if rem <= 0:
                    return None, None
                self.cond.wait(rem)

    def ids(self):
        with self.cond:
            return [r.get("id") for _t, r in self.responses]


def _drive_serve(mod, requests, timeout=5.0):
    """Run serve() over a queue-fed stdin in a thread; optionally close after requests."""
    import threading
    stdin, stdout = _QueueStdin(), _EventStdout()
    for req in requests:
        stdin.put(json.dumps(req) + "\n")
    stdin.close()
    th = threading.Thread(target=mod.serve, args=(stdin, stdout), kwargs={}, daemon=True)
    th.start()
    return th, stdin, stdout


def test_S23_liveness_skips_terminal_records_and_bounds_slow_probes(env, tmp_path, monkeypatch):
    """#4699 root cause 2: terminal/archived rows spawn zero probes; probes are bounded and never dead."""
    import time
    mod_reg, origin, _repo, _tmp = env
    smod = server_mod(monkeypatch)
    lv = smod.Registry(smod.Modules()).liveness
    calls = []
    real_probe_argv = lv.module.probe_argv
    monkeypatch.setattr(lv.module, "probe_argv",
                        lambda pid, **kw: calls.append((pid, kw)) or
                        lv.module.ProbeResult(2, "unknown", "stub"))

    base = {"lane_id": "L", "pid": 4242, "heartbeat_at": 1, "budget_s": 600,
            "worktree": "/tmp/wt1", "tag": "T", "reason": "x",
            "artifacts": [{"kind": "pr", "value": "1"}]}
    for state, want in (("DONE", "finished"), ("FAILED", "finished"), ("EXPIRED", "no-verdict")):
        row = dict(base, state=state)
        got = lv.read(row, [], "stub", tree=True)
        assert not calls, "terminal/archived row must not spawn probe: %s %s" % (state, calls)
        assert got["state"] == want, (state, got)
        assert got["verdict"] is None, got
        es = got["evidence_source"]
        assert isinstance(es["process"], dict), es["process"]
        assert set(["pid", "observed", "probe_rc", "source", "fence"]).issubset(es["process"])
        assert "skipped" in es["process"]["observed"] or "terminal" in es["process"]["fence"]
        assert isinstance(got["children"], dict) and got["children"]["state"] == "unknown", got
        # pid-None terminal shape keeps the existing string shape
        row_nopid = dict(row)
        row_nopid["pid"] = None
        got2 = lv.read(row_nopid, [], "stub")
        assert not calls and got2["state"] == want
        assert isinstance(got2["evidence_source"]["process"], str)
    # With a fleet sample and a matching child, terminal rows still do not probe the child.
    child_rows = [{"ws": "WS1", "cwd": "/tmp/wt1", "child": "kid-sid-1",
                   "child_stale": 1, "cpu": None}]
    got = lv.read(dict(base, state="DONE"), child_rows, "stub", tree=True)
    assert not calls
    assert got["children"]["child"] == "kid-sid-1" and got["children"]["state"] == "unknown", got

    # Slow probe CLI: timeout is rc=2/unknown (abstention), never dead, and bounded.
    monkeypatch.setattr(lv.module, "probe_argv", real_probe_argv)
    slow_lib = _sleeping_lib(tmp_path, seconds=5)
    monkeypatch.setenv("PI_PID_IDENTITY_LIB", slow_lib)
    t0 = time.monotonic()
    res = lv.module.probe_argv(4242, timeout=0.2)
    assert time.monotonic() - t0 < 1.2
    assert res.rc == 2 and res.status == "unknown", res
    assert lv.module.observed_from_probe(res.rc, res.status) != "absent"

    # PI_PID_IDENTITY_TIMEOUT_S is honored on the server liveness path.
    monkeypatch.setenv("PI_PID_IDENTITY_TIMEOUT_S", "0.25")
    assert lv.module.default_probe_timeout() == 0.25, lv.module.default_probe_timeout()
    t0 = time.monotonic()
    row = dict(base, state="RUNNING")
    got = lv.read(row, [], "stub")
    elapsed = time.monotonic() - t0
    assert elapsed < 1.2, "server liveness probe ignored env timeout: %.2fs" % elapsed
    assert got["state"] != "dead" and got.get("dead") is False, got

    # Direct fleet_rows bound: stalled call returns within its literal timeout (0.5s) + teardown slack
    # (Registry._attach below reads LIVENESS_BUDGET_S).
    marker = tmp_path / "lane_status_calls"
    sleep_stub = _sleeping_lane_status_stub(tmp_path, marker)
    monkeypatch.setenv("ORCH_MCP_LANE_STATUS", sleep_stub)
    monkeypatch.setattr(smod, "LIVENESS_BUDGET_S", 0.5)
    lv_fleet = smod.Liveness(smod.Modules())
    t0 = time.monotonic()
    rows, note = lv_fleet.fleet_rows(timeout=0.5)
    assert time.monotonic() - t0 < 3.0, "fleet_rows stalled past its bound: %.2fs" % (time.monotonic() - t0)
    assert rows is None and "timeout" in note.lower(), (rows, note)
    assert marker.read_text().splitlines() == ["1"], "fleet_rows bypassed ORCH_MCP_LANE_STATUS"
    # Registry._attach bounds fleet_rows by LIVENESS_BUDGET_S (teardown allowance sits outside).
    reg2 = smod.Registry(smod.Modules())
    payload = {}
    t0 = time.monotonic()
    reg2._attach(payload, [{"lane_id": "L", "state": "DONE", "pid": 1, "worktree": "/tmp/wt1"}],
                 {"liveness": True, "tree": True})
    elapsed_attach = time.monotonic() - t0
    assert elapsed_attach < 3.0, "liveness attach stalled past budget: %.2fs" % elapsed_attach
    assert "timeout" in str(payload.get("liveness_source", "")).lower()
    assert payload["liveness"]["L"]["state"] == "finished"
    assert marker.read_text().splitlines() == ["1", "1"], "Registry._attach bypassed ORCH_MCP_LANE_STATUS"


def test_S23b_liveness_default_budget_calls_fleet_rows(env, monkeypatch):
    """Production constants must not skip fleet_rows; teardown allowance is outside the work budget."""
    smod = server_mod(monkeypatch)
    reg = smod.Registry(smod.Modules())
    calls = []

    def fake_fleet_rows(timeout=smod.FLEET_ROWS_DEFAULT_S):
        calls.append(timeout)
        return [], "stub-fleet-sample"

    monkeypatch.setattr(reg.liveness, "fleet_rows", fake_fleet_rows)
    assert smod.LIVENESS_BUDGET_S > 0
    payload = {}
    reg._attach(payload, [{"lane_id": "L", "state": "DONE", "pid": 1, "worktree": "/tmp/wt1"}],
                {"liveness": True, "tree": False})
    assert len(calls) == 1 and calls[0] > 0, calls
    assert payload["liveness_source"] == "stub-fleet-sample", payload["liveness_source"]
    assert payload["liveness"]["L"]["state"] == "finished"

    class _ShowModule:
        def collect(self, _ns):
            return (True, "detail", [{"lane_id": "L", "state": "DONE", "pid": 1,
                                      "worktree": "/tmp/wt1"}], 0, None, {"source": "shared"})

        def coverage(self, _source):
            return "shared"

    reg.module = _ShowModule()
    err, got = reg.show({"lane_id": "L", "liveness": True})
    assert err is False and got["lane_id"] == "L"
    assert len(calls) == 2 and calls[1] > 0, calls
    assert got["liveness"]["state"] == "finished"


def test_S23c_attach_shares_deadline_with_running_row(tmp_path, monkeypatch):
    """Registry._attach shares one LIVENESS_BUDGET_S deadline across fleet_rows and RUNNING probes."""
    import time
    smod = server_mod(monkeypatch)
    marker = tmp_path / "lane_status_calls"
    monkeypatch.setenv("ORCH_MCP_LANE_STATUS", _sleeping_lane_status_stub(tmp_path, marker))
    monkeypatch.setattr(smod, "LIVENESS_BUDGET_S", 0.5)
    reg = smod.Registry(smod.Modules())
    probe_calls = []
    monkeypatch.setattr(reg.liveness.module, "probe_argv",
                        lambda pid, **kw: probe_calls.append((pid, kw)) or
                        reg.liveness.module.ProbeResult(2, "unknown", "stub"))
    payload = {}
    t0 = time.monotonic()
    reg._attach(payload, [{"lane_id": "L", "state": "RUNNING", "pid": 1, "worktree": "/tmp/wt1"}],
                {"liveness": True, "tree": True})
    elapsed = time.monotonic() - t0
    assert elapsed < 3.0, "liveness attach stalled past budget: %.2fs" % elapsed
    assert marker.read_text().splitlines() == ["1"], "Registry._attach bypassed ORCH_MCP_LANE_STATUS"
    assert "timeout" in str(payload.get("liveness_source", "")).lower()
    assert probe_calls == [], "shared deadline exhausted by fleet_rows must skip probe_argv: %r" % (probe_calls,)
    got = payload["liveness"]["L"]
    assert got["state"] == "no-verdict", got
    proc_src = got["evidence_source"]["process"]
    assert isinstance(proc_src, dict) and "UNMEASURED(" in proc_src.get("unmeasured", ""), proc_src


def test_S24_slow_tool_does_not_block_subsequent_mcp_call(env, monkeypatch):
    """#4699 root cause 3: a slow tool must not starve later tools or protocol responses."""
    import time
    smod = server_mod(monkeypatch)
    real_call = smod.Server.call
    starts = {}

    def fake_call(self, name, args):
        starts[name] = time.monotonic()
        if name == "lane.list":
            time.sleep(1.2)
            return False, {"slow": True}
        if name == "pr.queue":
            return False, {"fast": True}
        if name == "lane.show":
            time.sleep(0.15)
            return False, {"shown": args.get("lane_id")}
        return real_call(self, name, args)

    monkeypatch.setattr(smod.Server, "call", fake_call)
    stdin, stdout = _QueueStdin(), _EventStdout()
    import threading
    th = threading.Thread(target=smod.serve, args=(stdin, stdout), daemon=True)
    th.start()
    try:
        stdin.put(json.dumps({"jsonrpc": "2.0", "id": 1, "method": "tools/call",
                              "params": {"name": "lane.list", "arguments": {}}}) + "\n")
        stdin.put(json.dumps({"jsonrpc": "2.0", "id": 2, "method": "tools/call",
                              "params": {"name": "pr.queue", "arguments": {}}}) + "\n")
        stdin.put(json.dumps({"jsonrpc": "2.0", "id": 3, "method": "ping"}) + "\n")
        stdin.put(json.dumps({"jsonrpc": "2.0", "method": "notifications/initialized"}) + "\n")
        stdin.put(json.dumps({"jsonrpc": "2.0", "id": 4, "method": "tools/call",
                              "params": {"name": "lane.show", "arguments": {"lane_id": "A"}}}) + "\n")
        stdin.put(json.dumps({"jsonrpc": "2.0", "id": 5, "method": "tools/call",
                              "params": {"name": "lane.show", "arguments": {"lane_id": "B"}}}) + "\n")
        fast_deadline = time.monotonic() + 0.8
        for fid in (2, 3, 4, 5):
            t, resp = stdout.wait_for_id(fid, timeout=max(0.1, fast_deadline - time.monotonic()))
            assert resp is not None, "fast/protocol response id=%s was blocked by slow tool" % fid
        # The slow tool is still in flight while those answered.
        t1, r1 = stdout.wait_for_id(1, timeout=0.05)
        assert r1 is None, "slow lane.list should not have finished during the fast window"
        stdin.close()
        t_slow, r_slow = stdout.wait_for_id(1, timeout=2.5)
        assert r_slow is not None and t_slow is not None
    finally:
        stdin.close()
        th.join(timeout=3)
    assert not th.is_alive(), "serve() did not drain/exit after EOF"
    ids = stdout.ids()
    assert sorted(ids) == [1, 2, 3, 4, 5], ids
    assert len(ids) == len(set(ids)), "duplicate responses: %s" % ids


def test_S25_tool_deadline_serialization_cancellation_and_malformed_params(env, monkeypatch):
    """Per-tool deadline, atomic cancellation of queued mutations, serialization, malformed params."""
    import threading
    import time
    smod = server_mod(monkeypatch)
    real_call = smod.Server.call
    events = []
    lock = threading.Lock()
    active_mut = {"now": 0, "max": 0}

    def fake_call(self, name, args):
        if name == "fleet.reminder":
            key = args.get("key")
            with lock:
                events.append(("start", key))
                active_mut["now"] += 1
                active_mut["max"] = max(active_mut["max"], active_mut["now"])
            time.sleep(float(args.get("sleep") or 0))
            with lock:
                active_mut["now"] -= 1
                events.append(("end", key))
            return False, {"ok": True, "key": key}
        if name == "lane.show":
            time.sleep(float(args.get("sleep") or 0))
            return False, {"shown": args.get("lane_id")}
        return real_call(self, name, args)

    monkeypatch.setattr(smod.Server, "call", fake_call)

    # (a) Two successful mutating calls do not overlap; a read proceeds during a mutation.
    stdin, stdout = _QueueStdin(), _EventStdout()
    th = threading.Thread(target=smod.serve, args=(stdin, stdout), daemon=True)
    th.start()
    try:
        stdin.put(json.dumps({"jsonrpc": "2.0", "id": 10, "method": "tools/call",
                              "params": {"name": "fleet.reminder",
                                         "arguments": {"key": "m1", "sleep": 0.25}}}) + "\n")
        stdin.put(json.dumps({"jsonrpc": "2.0", "id": 11, "method": "tools/call",
                              "params": {"name": "fleet.reminder",
                                         "arguments": {"key": "m2", "sleep": 0.25}}}) + "\n")
        stdin.put(json.dumps({"jsonrpc": "2.0", "id": 12, "method": "tools/call",
                              "params": {"name": "lane.show",
                                         "arguments": {"lane_id": "R", "sleep": 0.02}}}) + "\n")
        t12, r12 = stdout.wait_for_id(12, timeout=0.5)
        assert r12 is not None, "read was blocked by a mutating call"
        # id-less mutating tools/call must not execute or respond
        stdin.put(json.dumps({"jsonrpc": "2.0", "method": "tools/call",
                              "params": {"name": "fleet.reminder",
                                         "arguments": {"key": "idless"}}}) + "\n")
        stdin.put(json.dumps({"jsonrpc": "2.0", "id": 13, "method": "ping"}) + "\n")
        assert stdout.wait_for_id(13, timeout=1.0)[1] is not None
        stdin.close()
        assert stdout.wait_for_id(10, timeout=1.5)[1] is not None
        assert stdout.wait_for_id(11, timeout=1.5)[1] is not None
    finally:
        stdin.close()
        th.join(timeout=3)
    assert active_mut["max"] == 1, "mutating tools overlapped: %s" % active_mut
    assert [e for e in events if e == ("start", "idless")] == [], events
    assert sorted(stdout.ids()) == [10, 11, 12, 13], stdout.ids()

    # (b) Deadline: slow mutating call times out with one isError UNMEASURED; fast call still answers.
    events.clear(); active_mut.update(now=0, max=0)
    monkeypatch.setenv("ORCH_MCP_TOOL_DEADLINE_S", "0.25")
    stdin, stdout = _QueueStdin(), _EventStdout()
    th = threading.Thread(target=smod.serve, args=(stdin, stdout), daemon=True)
    th.start()
    try:
        stdin.put(json.dumps({"jsonrpc": "2.0", "id": 21, "method": "tools/call",
                              "params": {"name": "fleet.reminder",
                                         "arguments": {"key": "slow", "sleep": 0.9}}}) + "\n")
        t0 = time.monotonic()
        t21, r21 = stdout.wait_for_id(21, timeout=1.5)
        assert r21 is not None and time.monotonic() - t0 < 1.2
        assert r21["result"]["isError"] is True
        payload = json.loads(r21["result"]["content"][0]["text"])
        assert "UNMEASURED" in payload["error"] and "timed out" in payload["error"], payload
        stdin.put(json.dumps({"jsonrpc": "2.0", "id": 22, "method": "tools/call",
                              "params": {"name": "lane.show",
                                         "arguments": {"lane_id": "fast", "sleep": 0}}}) + "\n")
        assert stdout.wait_for_id(22, timeout=0.6)[1] is not None
        stdin.close()
        assert stdout.wait_for_id(21, timeout=1.5)[1] is not None
    finally:
        stdin.close()
        th.join(timeout=1.5)
    assert sorted(stdout.ids()) == [21, 22], stdout.ids()

    # (c) Queued mutating call cancelled by its deadline must NOT execute after lock acquisition.
    events.clear(); active_mut.update(now=0, max=0)
    stdin, stdout = _QueueStdin(), _EventStdout()
    th = threading.Thread(target=smod.serve, args=(stdin, stdout), daemon=True)
    th.start()
    try:
        stdin.put(json.dumps({"jsonrpc": "2.0", "id": 31, "method": "tools/call",
                              "params": {"name": "fleet.reminder",
                                         "arguments": {"key": "A", "sleep": 0.45}}}) + "\n")
        stdin.put(json.dumps({"jsonrpc": "2.0", "id": 32, "method": "tools/call",
                              "params": {"name": "fleet.reminder",
                                         "arguments": {"key": "B", "sleep": 0.01}}}) + "\n")
        assert stdout.wait_for_id(31, timeout=1.0)[1] is not None
        assert stdout.wait_for_id(32, timeout=1.0)[1] is not None
        stdin.close()
        th.join(timeout=1.5)
        time.sleep(0.25)  # give the queued worker time to acquire the lock and (not) run
    finally:
        stdin.close()
    started = [e for e in events if e[0] == "start"]
    assert started == [("start", "A")], "cancelled queued mutation executed: %s" % events

    # (d) Malformed non-dict params -> exactly one -32603; missing params keeps -32601 (S8).
    stdin, stdout = _QueueStdin(), _EventStdout()
    th = threading.Thread(target=smod.serve, args=(stdin, stdout), daemon=True)
    th.start()
    try:
        for mid, req in (
            (41, {"jsonrpc": "2.0", "id": 41, "method": "tools/call",
                  "params": ["bad"]}),
            (42, {"jsonrpc": "2.0", "id": 42, "method": "no/such/method",
                  "params": "bad"}),
            (43, {"jsonrpc": "2.0", "id": 43, "method": "tools/call",
                  "params": {"name": "no.such.tool", "arguments": {}}}),
            (44, {"jsonrpc": "2.0", "id": 44, "method": "no/such/method"}),
        ):
            stdin.put(json.dumps(req) + "\n")
        for mid in (41, 42):
            t, resp = stdout.wait_for_id(mid, timeout=1.0)
            assert resp is not None and resp.get("error", {}).get("code") == -32603, (mid, resp)
        t, resp43 = stdout.wait_for_id(43, timeout=1.0)
        assert resp43 is not None and resp43.get("error", {}).get("code") == -32602, resp43
        t, resp44 = stdout.wait_for_id(44, timeout=1.0)
        assert resp44 is not None and resp44.get("error", {}).get("code") == -32601, resp44
        stdin.close()
        th.join(timeout=2)
    finally:
        stdin.close()
    assert sorted(stdout.ids()) == [41, 42, 43, 44], stdout.ids()


def test_TOOL_DEADLINE_covers_declared_call_sites_and_teardowns(env):
    """The outer tool timer must not preempt a bounded declared call site + its teardown."""
    smod = server_mod(pytest.MonkeyPatch())
    assert smod.TOOL_DEADLINE_S >= (
        smod.MAX_TIMEOUT_S + smod.CHANNEL_MARGIN_S + smod.RUN_TEARDOWN_ALLOWANCE_S), vars(smod)
    assert smod.TOOL_DEADLINE_S >= (
        2 * smod.MAX_CHANNEL_TIMEOUT_S + 2 * smod.RUN_TEARDOWN_ALLOWANCE_S
        + smod.BOX_RESOLVE_TIMEOUT_S + smod.RUN_TEARDOWN_ALLOWANCE_S), vars(smod)


# ── #4702 — every MCP stdio frame stays under the client line limit ───────────────────────────

def test_FRAME_1_tools_list_fits_12KiB_with_the_approved_surface_intact(monkeypatch):
    mod = server_mod(monkeypatch)
    lines = _raw_rpc(mod, [{"jsonrpc": "2.0", "id": 2, "method": "tools/list"}])
    assert len(lines) == 1
    assert len(lines[0].encode("utf-8")) <= 12_288
    assert len(lines[0].encode("utf-8")) <= mod.MAX_STDIO_FRAME_BYTES
    tools = json.loads(lines[0])["result"]["tools"]
    assert [t["name"] for t in tools] == APPROVED
    assert list(mod.APPROVED_SURFACE) == APPROVED
    for tool in tools:
        assert tool.get("description")
        assert tool["inputSchema"]["type"] == "object"
        assert set(tool["annotations"]) == {
            "readOnlyHint", "destructiveHint", "idempotentHint", "openWorldHint"}


def test_FRAME_2_remote_dispatch_bounds_huge_stdout_stderr_preserving_verdict_fields(
        tmp_path, monkeypatch):
    mod = server_mod(monkeypatch)
    brief = tmp_path / "brief.md"
    brief.write_text("# brief\n")
    body = (
        "import sys, json\n"
        "sys.stderr.write('E' * 40960)\n"
        "sys.stdout.write('N' * 20000)\n"
        "sys.stdout.write(json.dumps({'outcome': 'LAUNCHED', 'started': True, "
        "'retry_safe': False, 'pid': 4242, 'log': '/cell/bg/L.log', "
        "'worktree': '/cell/wt', 'detail': 'D' * 40000}) + '\\n')\n"
    )
    monkeypatch.setenv("ORCH_MCP_REMOTE_DISPATCH", stub(tmp_path, "rd_big.py", body))
    lines = _raw_rpc(mod, [{
        "jsonrpc": "2.0", "id": 7, "method": "tools/call",
        "params": {"name": "lane.dispatch", "arguments": {
            "name": "L-BIG", "brief": str(brief), "box": "pi-cell-1",
            "worktree": "/cell/repo/.worktrees/L-BIG"}},
    }])
    assert len(lines) == 1
    assert len(lines[0].encode("utf-8")) <= mod.MAX_STDIO_FRAME_BYTES
    resp = json.loads(lines[0])
    payload = json.loads(resp["result"]["content"][0]["text"])
    assert len(payload["refusal_vocabulary"]) == 17
    assert payload["dispatch_id"]
    assert payload["outcome"] == "LAUNCHED"
    assert payload["started"] is True and payload["retry_safe"] is False
    assert payload["stdout_truncated"] is True and payload["stderr_truncated"] is True
    assert payload["stdout_bytes"] >= 60_000 and payload["stderr_bytes"] >= 40_960
    assert payload["frame_truncated"] is True
    assert payload["frame_limit_bytes"] <= mod.MAX_STDIO_FRAME_BYTES
    assert payload["original_frame_bytes"] > mod.MAX_STDIO_FRAME_BYTES


def test_FRAME_3_box_exec_and_oversized_tool_payloads_are_bounded(tmp_path, monkeypatch):
    mod = server_mod(monkeypatch)
    cmux = stub(
        tmp_path, "cmux_big.py",
        "import sys\n"
        "if 'exec' in sys.argv:\n"
        "    sys.stdout.write('X' * 50000)\n"
        "else:\n"
        "    print('ok')\n")
    monkeypatch.setenv("ORCH_MCP_CMUX", cmux)
    lines = _raw_rpc(mod, [{
        "jsonrpc": "2.0", "id": 7, "method": "tools/call",
        "params": {"name": "box.exec", "arguments": {"box": "pi-cell-1", "argv": ["uname"]}},
    }])
    assert len(lines) == 1
    assert len(lines[0].encode("utf-8")) <= mod.MAX_STDIO_FRAME_BYTES
    resp = json.loads(lines[0])
    payload = json.loads(resp["result"]["content"][0]["text"])
    assert resp["result"]["isError"] is False
    assert payload["outcome"] == "RAN" and payload["rc"] == 0
    for key in ("stdout", "stderr", "timed_out", "truncated", "truncated_at_bytes",
                "channel_only", "argv"):
        assert key in payload, key
    assert payload["truncated"] is True
    assert payload["frame_truncated"] is True

    rows = [{"pr": i, "action": "REVIEW", "title": "T" * 200, "body": "B" * 200}
            for i in range(240)]
    monkeypatch.setenv("ORCH_MCP_PR_STATE",
                       stub(tmp_path, "prs_big.py",
                            "import json\nprint(json.dumps(%r))" % (rows,)))
    lines = _raw_rpc(mod, [{
        "jsonrpc": "2.0", "id": 8, "method": "tools/call",
        "params": {"name": "pr.queue", "arguments": {"repo": "o/r"}},
    }])
    assert len(lines) == 1
    assert len(lines[0].encode("utf-8")) <= mod.MAX_STDIO_FRAME_BYTES
    resp = json.loads(lines[0])
    payload = json.loads(resp["result"]["content"][0]["text"])
    assert resp["result"]["isError"] is False
    assert payload["frame_truncated"] is True
    assert payload["row_count"] == len(rows)
    assert len(payload["rows"]) < len(rows)
    assert payload["measured_at"] and payload["repo"] == "o/r"

    real_call = mod.Server.call

    def huge_lane_list(self, name, args):
        if name == "lane.list":
            return False, {
                "measured_at": 123,
                "counts": {"RUNNING": 250},
                "lanes": [{"lane_id": "L%d" % i, "blob": "Z" * 500} for i in range(250)],
            }
        return real_call(self, name, args)

    monkeypatch.setattr(mod.Server, "call", huge_lane_list)
    lines = _raw_rpc(mod, [{
        "jsonrpc": "2.0", "id": 9, "method": "tools/call",
        "params": {"name": "lane.list", "arguments": {}},
    }])
    assert len(lines) == 1
    assert len(lines[0].encode("utf-8")) <= mod.MAX_STDIO_FRAME_BYTES
    resp = json.loads(lines[0])
    payload = json.loads(resp["result"]["content"][0]["text"])
    assert payload["frame_truncated"] is True
    assert payload["measured_at"] == 123 and payload["counts"] == {"RUNNING": 250}
    assert len(payload["lanes"]) < 250

    monkeypatch.setenv("ORCH_MCP_MAX_FRAME_BYTES", "not-an-int")
    assert mod._max_frame_bytes() == mod.MAX_STDIO_FRAME_BYTES
    monkeypatch.setenv("ORCH_MCP_MAX_FRAME_BYTES", "8192")
    assert mod._max_frame_bytes() == 8192


def test_FRAME_4_reload_smoke_all_lines_bounded_without_closing_transport(monkeypatch):
    mod = server_mod(monkeypatch)
    real_call = mod.Server.call

    def huge_lane_list(self, name, args):
        if name == "lane.list":
            return False, {"rows": [{"pr": i, "body": "B" * 500} for i in range(300)],
                           "measured_at": 1}
        return real_call(self, name, args)

    monkeypatch.setattr(mod.Server, "call", huge_lane_list)
    lines = _raw_rpc(mod, [
        {"jsonrpc": "2.0", "id": 1, "method": "initialize",
         "params": {"protocolVersion": "2024-11-05", "capabilities": {},
                    "clientInfo": {"name": "t", "version": "0"}}},
        {"jsonrpc": "2.0", "id": 2, "method": "tools/list"},
        {"jsonrpc": "2.0", "id": 3, "method": "tools/call",
         "params": {"name": "lane.list", "arguments": {}}},
        {"jsonrpc": "2.0", "id": 4, "method": "tools/list"},
    ])
    assert len(lines) == 4
    for line in lines:
        assert len(line.encode("utf-8")) <= mod.MAX_STDIO_FRAME_BYTES
        assert isinstance(json.loads(line), dict)
    parsed = [json.loads(line) for line in lines]
    assert sorted(r["id"] for r in parsed) == [1, 2, 3, 4]
    big = next(r for r in parsed if r["id"] == 3)
    payload = json.loads(big["result"]["content"][0]["text"])
    assert payload["frame_truncated"] is True
    assert sum(1 for r in parsed if "result" in r and "tools" in r["result"]) == 2


# ── S22 — owner_question (#4897): one unified tool, three actions ─────────────────────────────

def _owner_env(monkeypatch, tmp_path):
    monkeypatch.delenv("ORCH_QUESTION_RECEIPT_REMOTE", raising=False)
    monkeypatch.delenv("TYPESAFE_API_KEY", raising=False)
    monkeypatch.delenv("JEV_API_KEY", raising=False)
    monkeypatch.delenv("ORCH_QUESTION_FALLBACK_URL", raising=False)
    for var in ("T3CODE_THREAD_ID", "T3_THREAD_ID", "T3_MCP_URL", "T3_MCP_BEARER_TOKEN"):
        monkeypatch.delenv(var, raising=False)
    home = tmp_path / "owner-home"
    home.mkdir()
    monkeypatch.setenv("HOME", str(home))
    monkeypatch.delenv("CELL_HOME", raising=False)
    receipts = tmp_path / "receipts"
    monkeypatch.setenv("ORCH_QUESTION_RECEIPT_DIR", str(receipts))
    return receipts


def test_S22_owner_question_triage_trivial_and_degraded_guarded(env, monkeypatch, tmp_path):
    mod = env[0]
    receipts = _owner_env(monkeypatch, tmp_path)

    is_err, trivial = call(mod, "owner_question", {
        "action": "triage", "question": "Should I continue with the next step?",
        "issue_ref": "agent-infra#4897"})
    assert is_err is False, trivial
    assert trivial["route"] == "AUTO_DO" and trivial["human_gate"] is False, trivial
    assert trivial["classifier_tier"] == "deterministic", trivial
    assert trivial["receipt_id"], trivial
    assert (receipts / (trivial["receipt_id"] + ".json")).is_file()

    is_err, guarded = call(mod, "owner_question", {
        "action": "triage",
        "question": "Should we rewrite the pricing page copy?",
        "touched_files": ["website/pricing.md"], "issue_ref": "agent-infra#4897"})
    assert guarded["route"] == "HUMAN_APPROVAL", guarded
    assert guarded["human_gate"] is True, guarded
    assert guarded["degraded"] is True and guarded["classifier_tier"] == "DEGRADED_UNSCORED", guarded
    assert "DEGRADED_UNSCORED" == guarded["status"], guarded
    assert guarded["banner"] == "[UNSCORED — classifier unavailable]", guarded

    # A string touched_files is coerced to one path, never iterated by character.
    is_err, coerced = call(mod, "owner_question", {
        "action": "triage", "question": "Routine change", "touched_files": "apps/web/page.tsx"},
    )
    assert coerced["route"] == "HUMAN_APPROVAL" and "ux" in coerced["guarded_flags"], coerced


def test_S22_owner_question_submit_brief_refusal_and_degraded_pass(env, monkeypatch, tmp_path):
    mod = env[0]
    _owner_env(monkeypatch, tmp_path)

    is_err, refused = call(mod, "owner_question", {
        "action": "submit_brief", "title": "Blocked",
        "gate_type": "decision", "context": "issue #1234 is blocked, pick Option B",
        "options": ["Option A", "Option B"], "route": "HUMAN_APPROVAL",
        "research_and_contradiction_check": "checked",
        "recommendation": "Option B"})
    assert is_err is True and refused["refused"] is True, refused
    assert refused["exact_failures"] and refused["exact_fix"], refused
    codes = {f["code"] for f in refused["exact_failures"]}
    assert "unexplained_reference" in codes, codes

    good = {
        "action": "submit_brief",
        "title": "Choose the pricing page layout",
        "gate_type": "approval", "route": "HUMAN_APPROVAL",
        "context": "We are rewriting the pricing page headline and want your approval on the wording.",
        "options": [
            {"label": "A", "description": "Plain headline", "analysis": "Easier to scan but less distinctive."},
            {"label": "B", "description": "Value headline", "analysis": "More persuasive but needs proof points."}],
        "research_and_contradiction_check": (
            "No recorded decision applies. Landing headline test showed value copy lifted clicks "
            "by 12% while plain copy scanned faster."
        ),
        "recommendation": "Option B, because it states the customer outcome clearly.",
        "prototype_shown": True,
    }
    is_err, conflict = call(mod, "owner_question", dict(good, has_recorded_decision_conflict=True))
    assert is_err and conflict["refused"]
    assert conflict["exact_failures"][0]["code"] == "prior_decision_unverified"
    assert not list((tmp_path / "receipts").glob("*.json"))
    is_err, passed = call(mod, "owner_question", good)
    assert is_err is False and passed["refused"] is False, passed
    assert passed["degraded"] is True and passed["banner"] in passed["brief"], passed
    rid = passed["receipt_id"]
    assert passed["state"] == "OPEN" and rid, passed

    is_err, answered = call(mod, "owner_question", {
        "action": "status", "receipt_id": rid, "state": "ANSWERED",
        "note": "Owner approved option B"})
    assert is_err is False and answered["updated"] is True, answered
    assert answered["receipt"]["state"] == "ANSWERED", answered["receipt"]
    is_err, again = call(mod, "owner_question", {
        "action": "status", "receipt_id": rid, "state": "WITHDRAWN"})
    assert is_err is True and again["refused"] is True, again


def test_S22_owner_question_propagates_t3_surface_errors_as_tool_errors(env, monkeypatch, tmp_path):
    mod = env[0]
    receipts = _owner_env(monkeypatch, tmp_path)
    monkeypatch.setenv("T3CODE_THREAD_ID", "mcp:11111111-1111-1111-1111-111111111111")
    monkeypatch.setenv("T3_MCP_URL", "http://127.0.0.1:1/mcp")
    monkeypatch.setenv("T3_MCP_BEARER_TOKEN", "test-token")
    import urllib.request as _ur

    def _boom(req, timeout=None):
        raise OSError("connection refused")

    monkeypatch.setattr(_ur, "urlopen", _boom)
    good = {
        "action": "submit_brief",
        "title": "Choose the pricing page layout",
        "gate_type": "approval", "route": "HUMAN_APPROVAL",
        "context": "We are rewriting the pricing page headline and want your approval on the wording.",
        "options": [
            {"label": "A", "description": "Plain headline",
             "analysis": "Easier to scan but less distinctive."},
            {"label": "B", "description": "Value headline",
             "analysis": "More persuasive but needs proof points."},
        ],
        "research_and_contradiction_check": (
            "No recorded decision applies. Landing headline test showed value copy lifted clicks "
            "by 12% while plain copy scanned faster."
        ),
        "recommendation": "Option B, because it states the customer outcome clearly.",
        "prototype_shown": True,
    }
    is_err, payload = call(mod, "owner_question", good)
    assert is_err is True, payload
    assert payload["t3_surface"]["ok"] is False
    assert payload["error"].startswith("T3_UNSNOOZE_FAILED:")

    # status() unpin failure is also an MCP tool error.
    (receipts / "r-status.json").write_text(json.dumps({
        "receipt_id": "r-status", "state": "OPEN", "human_gate": True,
        "brief_submitted": True, "brief_text": "b", "created_at": "2026-12-24T00:00:00Z",
        "updated_at": "2026-12-24T00:00:00Z",
        "t3_thread_id": "mcp:22222222-2222-2222-2222-222222222222",
        "t3_surface": {"applicable": True, "ok": True, "pinned": True,
                       "marked_unread": True, "thread_id": "mcp:22222222-2222-2222-2222-222222222222"},
    }), encoding="utf-8")
    is_err2, payload2 = call(mod, "owner_question", {
        "action": "status", "receipt_id": "r-status", "state": "ANSWERED"})
    assert is_err2 is True, payload2
    assert payload2["t3_surface"]["ok"] is False
    assert payload2["error"].startswith("T3_UNPIN_FAILED:")


def test_S22_owner_question_read_only_refuses_mutations(env, monkeypatch, tmp_path):
    mod = env[0]
    _owner_env(monkeypatch, tmp_path)
    server_mod = _load(_SERVER, "orchestrator_mcp_owner_readonly")
    server = server_mod.Server(server_mod.Modules(), read_only=True)
    for args in ({"action": "triage", "question": "Should I continue?"},
                 {"action": "submit_brief", "title": "T", "gate_type": "decision"},
                 {"action": "status", "receipt_id": "x", "state": "ANSWERED"}):
        is_err, payload = server.call("owner_question", args)
        assert is_err is True and payload["reason"] == "read-only", (args, payload)
        assert payload["refused"] == "read-only"


def test_S23_owner_question_tolerates_run1_mark_unread_and_fails_loud_on_real_error(
        env, monkeypatch, tmp_path):
    import urllib.request as _ur
    mod = env[0]
    _owner_env(monkeypatch, tmp_path)
    monkeypatch.setenv("T3CODE_THREAD_ID", "mcp:11111111-1111-1111-1111-111111111111")
    monkeypatch.setenv("T3_MCP_URL", "http://127.0.0.1:3773/mcp")
    monkeypatch.setenv("T3_MCP_BEARER_TOKEN", "test-token")

    unread_msg = {"msg": "Thread mcp:11111111-1111-1111-1111-111111111111 has no completed run to mark unread."}

    class _FakeResp:
        def __init__(self, body, sid="sid-1"):
            self._body = json.dumps(body).encode("utf-8")
            self.headers = {"content-type": "application/json", "mcp-session-id": sid}

        def read(self):
            return self._body

        def __enter__(self):
            return self

        def __exit__(self, *a):
            return False

    def _fake_urlopen(req, timeout=None):
        data = json.loads(req.data.decode("utf-8"))
        method = data.get("method")
        if method == "initialize":
            return _FakeResp({"jsonrpc": "2.0", "id": data["id"], "result": {}})
        if method == "notifications/initialized":
            return _FakeResp({})
        params = data.get("params") or {}
        tname = params.get("name")
        targs = params.get("arguments") or {}
        if tname == "t3_thread_list":
            return _FakeResp({"jsonrpc": "2.0", "id": data["id"], "result": {
                "structuredContent": {"threads": [
                    {"threadId": "mcp:11111111-1111-1111-1111-111111111111", "pinned": True}]}}})
        if tname == "t3_thread_organize" and targs.get("action") == "mark_unread":
            return _FakeResp({"jsonrpc": "2.0", "id": data["id"], "result": {
                "isError": True, "content": [{"type": "text", "text": unread_msg["msg"]}]}})
        return _FakeResp({"jsonrpc": "2.0", "id": data["id"], "result": {
            "structuredContent": {"sequence": 1}}})

    monkeypatch.setattr(_ur, "urlopen", _fake_urlopen)
    good = {
        "action": "submit_brief",
        "title": "Choose the pricing page layout",
        "gate_type": "approval", "route": "HUMAN_APPROVAL",
        "context": "We are rewriting the pricing page headline and want your approval on the wording.",
        "options": [
            {"label": "A", "description": "Plain headline",
             "analysis": "Easier to scan but less distinctive."},
            {"label": "B", "description": "Value headline",
             "analysis": "More persuasive but needs proof points."},
        ],
        "research_and_contradiction_check": (
            "No recorded decision applies. Landing headline test showed value copy lifted clicks "
            "by 12% while plain copy scanned faster."
        ),
        "recommendation": "Option B, because it states the customer outcome clearly.",
        "prototype_shown": True,
    }
    is_err, ok_payload = call(mod, "owner_question", good)
    assert is_err is False, ok_payload
    assert ok_payload["t3_surface"]["ok"] is True
    assert ok_payload["t3_surface"]["unsnoozed"] is True
    assert ok_payload["t3_surface"]["pinned"] is True
    assert ok_payload["t3_surface"]["marked_unread"] is False
    assert ok_payload["t3_surface"]["error"] is None
    assert "no completed run" in ok_payload["t3_surface"]["mark_unread_note"]

    unread_msg["msg"] = "MCP unreachable"
    is_err2, bad_payload = call(mod, "owner_question", good)
    assert is_err2 is True, bad_payload
    assert bad_payload["t3_surface"]["ok"] is False
    assert bad_payload["error"].startswith("T3_MARK_UNREAD_FAILED:")


def test_S24_owner_question_requests_native_organizer_without_write_connection(
        env, monkeypatch, tmp_path):
    mod = env[0]
    _owner_env(monkeypatch, tmp_path)
    monkeypatch.setenv("T3CODE_THREAD_ID", "mcp:11111111-1111-1111-1111-111111111111")
    monkeypatch.delenv("T3_MCP_URL", raising=False)
    monkeypatch.delenv("T3_MCP_BEARER_TOKEN", raising=False)
    good = {
        "action": "submit_brief",
        "title": "Choose the pricing page layout",
        "gate_type": "approval", "route": "HUMAN_APPROVAL",
        "context": "We are rewriting the pricing page headline and want your approval on the wording.",
        "options": [
            {"label": "A", "description": "Plain headline",
             "analysis": "Easier to scan but less distinctive."},
            {"label": "B", "description": "Value headline",
             "analysis": "More persuasive but needs proof points."},
        ],
        "research_and_contradiction_check": (
            "No recorded decision applies. Landing headline test showed value copy lifted clicks "
            "by 12% while plain copy scanned faster."
        ),
        "recommendation": "Option B, because it states the customer outcome clearly.",
        "prototype_shown": True,
    }
    is_err, payload = call(mod, "owner_question", good)
    assert is_err is False, payload
    assert payload["refused"] is False
    assert payload["persisted"] is True
    assert payload["surface_complete"] is False
    assert payload["do_not_resubmit"] is True
    assert payload["outcome"] == "persisted_pending_native_surface"
    assert payload["next_action"] == "execute_native_t3_organize_and_verify"
    assert payload["visible_reply_contract"]["do_not_relabel_choices"] is True
    assert payload["visible_reply_contract"]["preserve_option_labels"] == ["A", "B"]
    assert payload["receipt_id"] and payload["brief"]
    assert payload["t3_surface"]["ok"] is False
    assert payload["t3_surface"]["pinned"] is False
    assert payload["t3_surface"]["status"] == "native_action_required"
    assert payload["error"].startswith("T3_NATIVE_ORGANIZER_REQUIRED:")
    native = payload["t3_surface"]["native_action_required"]
    assert payload["native_action_required"] == native
    assert native["tool"] == "t3_thread_organize"
    assert [a["action"] for a in native["actions"]] == ["unsnooze", "pin", "mark_unread"]
    assert native["verify"]["expect"]["pinned"] is True
    assert native["verify"]["arguments"]["limit"] == 10

    # Native-only unpin handoff also returns isError=False with explicit contract.
    is_err_u, unpin = call(mod, "owner_question", {
        "action": "status", "receipt_id": payload["receipt_id"], "state": "ANSWERED",
    })
    assert is_err_u is False, unpin
    assert unpin["outcome"] == "transitioned_pending_native_unpin"
    assert unpin["persisted"] is True and unpin["surface_complete"] is False
    assert unpin["do_not_resubmit"] is True
    assert unpin["next_action"] == "execute_native_t3_unpin_and_verify"
    assert unpin["t3_surface"]["reason"] == "no-local-t3-write-connection"
    assert unpin["error"].startswith("T3_NATIVE_ORGANIZER_REQUIRED:")


def test_S25_owner_question_remind_and_prototype_gate(env, monkeypatch, tmp_path):
    mod = env[0]
    _owner_env(monkeypatch, tmp_path)
    ux_brief = {
        "action": "submit_brief",
        "title": "Should Goals and Work share a tab?",
        "gate_type": "decision", "route": "HUMAN_APPROVAL", "lane_id": "lane-s25",
        "context": "Switching tabs on a phone resets the active filter during navigation.",
        "options": [
            {"label": "Option 1: Combine", "description": "Merge the two tabs",
             "analysis": "Keeps filters in place and saves space on phones."},
            {"label": "Option 2: Separate", "description": "Keep separate tabs",
             "analysis": "Direct access to Work without leaving the current screen."},
        ],
        "research_and_contradiction_check": (
            "In the phone test, 3 of 5 people lost their place. No prior tab decision was found."
        ),
        "recommendation": "Option 1: Combine, because people move from goals to tasks without losing filters.",
    }
    is_err_p, refused_p = call(mod, "owner_question", {**ux_brief, "prototype_shown": False})
    assert is_err_p is True and refused_p["refused"] is True
    assert any(f["code"] == "missing_ux_prototype" for f in refused_p["exact_failures"])

    is_err, passed = call(mod, "owner_question", {**ux_brief, "prototype_shown": True})
    assert is_err is False and passed["refused"] is False, passed
    rid = passed["receipt_id"]
    assert passed["ux_prototype_required"] is True

    is_err_r, rem = call(mod, "owner_question", {"action": "remind", "receipt_id": rid})
    assert is_err_r is False and rem["refused"] is False, rem
    assert "Option 1: Combine" in rem["reminder"]
    assert "Option 2: Separate" in rem["reminder"]
    assert "resets the active filter" in rem["reminder"]
    assert "3 of 5" in rem["reminder"]
    assert "html_preview" not in rem["reminder"]
    assert "html_render" not in rem["reminder"]
    assert rem["ux_prototype_action"]["tools"] == ["html_preview", "html_render"]

    # Omitting prototype_shown on a UX brief refuses without pinning and returns clean draft.
    is_err_o, refused_o = call(mod, "owner_question", ux_brief)
    assert is_err_o is True and refused_o["refused"] is True
    assert any(f["code"] == "missing_ux_prototype" for f in refused_o["exact_failures"])
    assert "draft_reminder_text" in refused_o and "html_preview" not in refused_o["draft_reminder_text"]

    is_err_l, lossy = call(mod, "owner_question", {
        "action": "remind", "receipt_id": rid,
        "message": "Ready to pick Option 1 or Option 2? I recommend Option 1."})
    assert is_err_l is True and lossy["refused"] is True, lossy
    assert any(f["code"] == "undefined_option_reference" for f in lossy["exact_failures"])
    assert "Should Goals and Work share a tab?" in lossy["suggested"]

    server_mod = _load(_SERVER, "orchestrator_mcp_owner_readonly_remind")
    server = server_mod.Server(server_mod.Modules(), read_only=True)
    ro_err, ro_payload = server.call("owner_question", {"action": "remind", "receipt_id": rid})
    assert ro_err is False and ro_payload["refused"] is False, ro_payload


def test_5041_owner_question_forwards_prior_authority(env, monkeypatch, tmp_path):
    mod = env[0]
    receipts = _owner_env(monkeypatch, tmp_path)
    monkeypatch.delenv("TORTOISE_MCP_API_KEY", raising=False)
    monkeypatch.delenv("TORTOISE_API_KEY", raising=False)
    for args in ({"action": "triage", "question": "Should I continue?"},
                 {"action": "submit_brief", "route": "HUMAN_APPROVAL", "gate_type": "decision"}):
        error, r = call(mod, "owner_question", dict(args, prior_decision={"decision_id": "raw"}))
        assert error and r["refused"] and r["return_to_agent"]
        assert any(f["code"] == "prior_decision_unverified" for f in r["exact_failures"])
    assert not list(receipts.glob("*.json"))


def test_5041_owner_question_schema_and_verified_call(env, monkeypatch, tmp_path):
    _owner_env(monkeypatch, tmp_path)
    srv = _load(_SERVER, "server_5041")
    schema = next(t["inputSchema"] for t in srv.TOOLS if t["name"] == "owner_question")
    assert schema["properties"]["prior_decision"]["type"] == "object"
    qt = srv._load_question_triage(srv.Modules())
    monkeypatch.setattr(srv, "_load_question_triage", lambda mods: qt)
    # Drive the served module with the same hosted projection as the routing tests.
    fixtures = _load(os.path.join(_HERE, "test_question_triage.py"), "prior_fixtures")
    citation = fixtures._citation()
    monkeypatch.setattr(qt, "_read_prior_decision", lambda did: fixtures._view())
    err, result = call(env[0], "owner_question", {
        "action": "triage", "question": "Change document corroboration copy?",
        "touched_files": ["website/pricing.md"],
        "has_recorded_decision_conflict": True, "prior_decision": citation}, mod=srv)
    assert not err and result["prior_decision"] == citation and result["human_gate"]
    err, submitted = call(env[0], "owner_question", dict(
        fixtures._binding_brief(), action="submit_brief", receipt_id=result["receipt_id"],
        prior_decision=citation, prototype_shown=True), mod=srv)
    assert not err and not submitted["refused"]


def test_S26_tools_list_compact_frame_within_12kib_and_why_human_supported(env, monkeypatch, tmp_path):
    mod = env[0]
    _owner_env(monkeypatch, tmp_path)
    srv_mod = _load(_SERVER, "orchestrator_mcp_s26_frame")
    frame = json.dumps({"jsonrpc": "2.0", "id": 1, "result": {"tools": srv_mod.TOOLS}},
                       separators=(",", ":"))
    assert len(frame.encode("utf-8")) <= 12288, len(frame.encode("utf-8"))
    is_err, ref = call(mod, "owner_question", {
        "action": "submit_brief",
        "title": "Choose the pricing page layout",
        "gate_type": "approval", "route": "HUMAN_APPROVAL",
        "context": "We are rewriting the pricing page headline and want your approval on the wording.",
        "options": [
            {"label": "Option 1: Plain", "description": "Plain headline",
             "analysis": "Easier to scan but less distinctive."},
            {"label": "Option 2: Value", "description": "Value headline",
             "analysis": "More persuasive but needs proof points."},
        ],
        "research_and_contradiction_check": "Research done.",
        "recommendation": "Option 2: Value, because it states the customer outcome clearly.",
        "why_human": "Brand voice and pricing positioning are owner product choices.",
    })
    assert is_err is True and ref["refused"] is True and ref["return_to_agent"] is True, ref
    assert ref["next_action"] == "research_and_resubmit"
    assert ref["human_gate_preserved"] is True


def test_S22_owner_question_drains_retry_queue_before_mutating_actions(env, monkeypatch, tmp_path):
    mod = env[0]
    receipts = _owner_env(monkeypatch, tmp_path)
    remote = tmp_path / "oq-server-drain.git"
    subprocess.run(["git", "init", "--bare", "-q", str(remote)], check=True)
    monkeypatch.setenv("ORCH_QUESTION_RECEIPT_REMOTE", str(remote))
    monkeypatch.setenv("GIT_ALLOW_PROTOCOL", "file")
    rdir = receipts / "_retry"
    rdir.mkdir(parents=True, exist_ok=True)
    (rdir / "r-srv-drain.json").write_text(json.dumps({
        "receipt_id": "r-srv-drain", "op": "create", "attempts": 0,
        "receipt": {"receipt_id": "r-srv-drain", "state": "OPEN",
                    "issue_ref": "agent-infra#4983", "human_gate": False,
                    "origin_host": "host-a", "origin_thread_id": "mcp:drain"},
    }), encoding="utf-8")
    is_err, payload = call(mod, "owner_question", {
        "action": "triage", "question": "Should I continue with the next step?",
    })
    assert is_err is False, payload
    assert not (rdir / "r-srv-drain.json").exists()
    refs = subprocess.check_output(["git", "ls-remote", str(remote)]).decode("utf-8")
    assert "refs/owner-questions/r-srv-drain" in refs
    assert "refs/owner-questions-meta/tombstones" in refs


def test_S22_owner_question_wave2_metadata_fields_passthrough(env, monkeypatch, tmp_path):
    mod = env[0]
    receipts = _owner_env(monkeypatch, tmp_path)
    monkeypatch.setenv("GIT_ALLOW_PROTOCOL", "file")
    is_err, payload = call(mod, "owner_question", {
        "action": "triage", "question": "Should I continue with the next step?",
        "issue_ref": "agent-infra#4983", "repo": "example/agent",
        "pr_number": 42, "t3_thread_id": "mcp:wave2-srv",
    })
    assert is_err is False, payload
    rid = payload["receipt_id"]
    rec = json.loads((receipts / (rid + ".json")).read_text(encoding="utf-8"))
    assert rec["repo"] == "example/agent" and rec["pr_number"] == 42
    assert rec["t3_thread_id"] == "mcp:wave2-srv"
    assert rec["origin_thread_id"] == "mcp:wave2-srv"
    assert rec["origin_host"]
    assert "reply_delivered_at" in rec and "reply_delivery_target" in rec
