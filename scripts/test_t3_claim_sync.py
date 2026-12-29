"""Acceptance tests for the automatic T3 claim publisher (#4995).

The fixture is an ORDINARY interactive T3 thread: no `--claim-key`, no hand-rolled
claim call. `t3_claim_sync.py` reads the local T3 thread population, mints
`<host>:t3:<thread_id>` claims on the repository's Git remote, and releases them
fenced when the thread settles. The test then drives the three real consumers
(`claims.sh` pre-flights, `refresh-candidates.sh`, `pr-doctor.py`) against that
remote to show the claimed work is skipped while the thread is live, and freed
after settle. A tiny TTL plus a second box shows deterministic expiry recovery.
"""

from __future__ import annotations

import fcntl
import importlib.util
import json
import os
import shutil
import subprocess
import sys
import time
from pathlib import Path

import pytest

REPO = Path(__file__).resolve().parents[1]
SYNC_PY = REPO / "tools" / "fleet" / "t3_claim_sync.py"
CLAIMS_SH = REPO / "scripts" / "orchestrator-harness" / "claims.sh"
REFRESH_SH = REPO / "scripts" / "orchestrator-harness" / "refresh-candidates.sh"
PR_DOCTOR_PY = REPO / "scripts" / "pr-doctor.py"
THREAD_ID = "mcp:11111111-2222-3333-4444-555555555555"
ISSUE = 4995
PR_NO = 5001
CLAIM_KEYS = {"issue-%d" % ISSUE, "pr-%d" % PR_NO}


def _load_sync():
    spec = importlib.util.spec_from_file_location("t3_claim_sync_under_test", SYNC_PY)
    mod = importlib.util.module_from_spec(spec)
    sys.modules[spec.name] = mod
    spec.loader.exec_module(mod)
    return mod


def _load_pr_doctor():
    spec = importlib.util.spec_from_file_location("pr_doctor_t3_sync_test", PR_DOCTOR_PY)
    mod = importlib.util.module_from_spec(spec)
    sys.modules[spec.name] = mod
    spec.loader.exec_module(mod)
    return mod


def _git(args, cwd):
    p = subprocess.run(["git", *args], cwd=str(cwd), capture_output=True, text=True)
    assert p.returncode == 0, (args, p.stdout, p.stderr)
    return p.stdout.strip()


def _fleet(tmp_path):
    """Bare origin + two boxes' clones at one head (the second box is the peer)."""
    src = tmp_path / "src"
    src.mkdir()
    _git(["init", "-q"], src)
    (src / "f.txt").write_text("head\n")
    _git(["add", "f.txt"], src)
    _git(["-c", "user.name=t", "-c", "user.email=t@t", "commit", "-q", "-m", "head"], src)
    head = _git(["rev-parse", "HEAD"], src)
    origin = tmp_path / "origin.git"
    _git(["init", "-q", "--bare", str(origin)], tmp_path)
    _git(["push", "-q", str(origin), "HEAD:refs/heads/main"], src)
    boxes = {}
    for name in ("boxa", "boxb"):
        d = tmp_path / name
        _git(["clone", "-q", str(origin), str(d)], tmp_path)
        _git(["checkout", "-q", head], d)
        boxes[name] = d
    return origin, head, boxes["boxa"], boxes["boxb"]


def _base_env(host, state_dir):
    env = dict(os.environ)
    for k in ("CLAIM_REPO", "CLAIM_NS", "CLAIM_OWNER_ID", "CLAIM_KNOWN_HOSTS",
              "CLAIM_DEAD_HOSTS", "T3_CLAIM_STATE", "CLAIM_T3_TTL", "REPO", "O",
              "CLAIM_STATE_DIR", "CLAIM_OWNER_HOST"):
        env.pop(k, None)
    env["CLAIM_OWNER_HOST"] = host
    env["CLAIM_STATE_DIR"] = str(state_dir)
    return env


def _refs(origin):
    out = subprocess.run(["git", "ls-remote", str(origin), "refs/claims/*"],
                         capture_output=True, text=True)
    assert out.returncode == 0, out.stderr
    refs = {}
    for line in out.stdout.splitlines():
        if line.strip():
            sha, ref = line.split("\t", 1)
            refs[ref] = sha
    return refs


def _claim_msg(origin, ref):
    sha = _refs(origin).get(ref)
    if not sha:
        return ""
    return subprocess.run(["git", "-C", str(origin), "cat-file", "commit", sha],
                          capture_output=True, text=True).stdout


def _owner_of(origin, ref):
    for line in _claim_msg(origin, ref).splitlines():
        if line.startswith("claim owner="):
            return line.split("owner=", 1)[1].split()[0]
    return ""


def _write_fake_t3(tmp_path):
    script = tmp_path / "fake-t3"
    script.write_text(
        "#!%s\n"
        "import json, os, sys\n"
        "fx = json.load(open(os.environ['FAKE_T3_FIXTURE']))\n"
        "args = sys.argv[1:]\n"
        "if args[:3] == ['thread', 'list', '--json']:\n"
        "    if os.getcwd() != os.environ.get('FAKE_T3_PROJECT'):\n"
        "        sys.stderr.write(\"No T3 Code project matches '.'. Pass a project id or a path inside a project.\\n\"); sys.exit(1)\n"
        "    rc = int(fx.get('list_rc', 0))\n"
        "    if rc:\n"
        "        sys.stderr.write(fx.get('list_err', 'list failed') + '\\n'); sys.exit(rc)\n"
        "    if 'list_raw' in fx:\n"
        "        print(fx['list_raw']); sys.exit(0)\n"
        "    print(json.dumps(fx.get('list', [])))\n"
        "    if fx.get('list_trailing'): print(fx['list_trailing'])\n"
        "    sys.exit(0)\n"
        "if len(args) >= 4 and args[:2] == ['thread', 'show'] and args[3] == '--json':\n"
        "    if os.getcwd() != os.environ.get('FAKE_T3_PROJECT'):\n"
        "        sys.stderr.write(\"No T3 Code project matches '.'. Pass a project id or a path inside a project.\\n\"); sys.exit(1)\n"
        "    rc = int(fx.get('show_rc', 0))\n"
        "    if rc:\n"
        "        sys.stderr.write(fx.get('show_err', 'show failed') + '\\n'); sys.exit(rc)\n"
        "    row = fx.get('show', {}).get(args[2])\n"
        "    if row is None:\n"
        "        print(json.dumps({'error': 'thread not found'})); sys.exit(0)\n"
        "    payload = {'thread': row}\n"
        "    if 'show_top_error' in fx: payload['error'] = fx['show_top_error']\n"
        "    print(json.dumps(payload))\n"
        "    if fx.get('show_trailing'): print(fx['show_trailing'])\n"
        "    sys.exit(0)\n"
        "sys.exit(2)\n" % sys.executable
    )
    script.chmod(0o755)
    return script


def _fixture(tmp_path, t3_bin, list_rows, show_rows=None, **extra):
    fx_path = tmp_path / "t3-fixture.json"
    payload = {"list": list_rows}
    if show_rows is not None:
        payload["show"] = show_rows
    payload.update(extra)
    fx_path.write_text(json.dumps(payload))
    return fx_path


def _sync(box, state, t3_bin, fixture, host="boxa", ttl=60, claims_sh=CLAIMS_SH):
    env = _base_env(host, Path(str(state) + ".claims-state"))
    env["CLAIM_REPO"] = str(box)
    env["FAKE_T3_FIXTURE"] = str(fixture)
    env["FAKE_T3_PROJECT"] = str(box)
    env["O"] = str(Path(state).parent)
    p = subprocess.run(
        [sys.executable, str(SYNC_PY), "--repo", str(box), "--state", str(state),
         "--t3-bin", str(t3_bin), "--ttl", str(ttl), "--claims-sh", str(claims_sh),
         "--json"],
        env=env, capture_output=True, text=True,
    )
    try:
        payload = json.loads(p.stdout)
    except ValueError:
        payload = {"raw": p.stdout, "stderr": p.stderr}
    return p.returncode, payload, p.stderr


def _claims_eval(box, host, state_dir, fn, *args):
    env = _base_env(host, state_dir)
    env["CLAIM_REPO"] = str(box)
    return subprocess.run(
        ["bash", "-c", 'f="$1"; shift; . "$f"; "$@"', "claims-eval",
         str(CLAIMS_SH), fn, *[str(a) for a in args]],
        env=env, capture_output=True, text=True,
    )


def _claim_cli(verb, box, key, *args, host, state_dir):
    env = _base_env(host, state_dir)
    p = subprocess.run(["bash", str(CLAIMS_SH), verb, str(box), key, *[str(a) for a in args]],
                       env=env, capture_output=True, text=True)
    out = {}
    for line in p.stdout.splitlines():
        if "=" in line:
            k, v = line.split("=", 1)
            out[k] = v
    return p.returncode, out


def _write_refresh_gh(bin_dir):
    bin_dir.mkdir(parents=True, exist_ok=True)
    body = bin_dir / "gh.body"
    body.write_text(
        "#!/bin/bash\n"
        "case \"$1 $2\" in\n"
        "  'auth token') exit 0 ;;\n"
        "esac\n"
        "case \"$*\" in\n"
        "  *'rate_limit'*) printf '%s\\n' '{\"resources\":{\"core\":{\"remaining\":4321},\"graphql\":{\"remaining\":4321}}}' ;;\n"
        "  *'/pulls?'*) printf '[]\\n' ;;\n"
        "  *'labels=P0-blocker'*) printf '%s\\n' '[{\"number\":ISSUE_NO,\"title\":\"#ISSUE_NO a candidate\",\"assignees\":[]}]' ;;\n"
        "  *) printf '[]\\n' ;;\n"
        "esac\n".replace("ISSUE_NO", str(ISSUE))
    )
    body.chmod(0o755)
    wrapper = bin_dir / "gh"
    wrapper.write_text(
        "#!/bin/bash\n"
        "d=\"$(cd \"$(dirname \"$0\")\" && pwd)\"\n"
        "if [ \"$1\" = api ] && [ \"$2\" = -i ]; then\n"
        "  shift 2\n"
        "  out=\"$(\"$d/gh.body\" api \"$@\" 2>\"$d/.gh.err\")\"; rc=$?\n"
        "  [ -s \"$d/.gh.err\" ] && cat \"$d/.gh.err\" >&2\n"
        "  rm -f \"$d/.gh.err\"\n"
        "  [ \"$rc\" -eq 0 ] || exit \"$rc\"\n"
        "  if [ -n \"$out\" ]; then printf 'HTTP/2.0 200 OK\\r\\ncontent-type: application/json\\r\\n\\r\\n%s\\n' \"$out\";\n"
        "  else printf 'HTTP/2.0 204 No Content\\r\\ncontent-type: application/json\\r\\n\\r\\n'; fi\n"
        "  exit 0\n"
        "fi\n"
        "exec \"$d/gh.body\" \"$@\"\n"
    )
    wrapper.chmod(0o755)


def _run_refresh(tmp_path, repo_dir, name):
    case = tmp_path / ("refresh-" + name)
    for sub in ("home", "bin", "o", "state"):
        (case / sub).mkdir(parents=True, exist_ok=True)
    shutil.copy2(CLAIMS_SH, case / "o" / "claims.sh")
    _write_refresh_gh(case / "bin")
    scout = repo_dir / ".worktrees" / "dispatch-scout"
    tool = scout / "tools" / "collision_preflight.py"
    tool.parent.mkdir(parents=True, exist_ok=True)
    tool.write_text("#!%s\nprint('VERDICT: CLEAN')\n" % sys.executable)
    tool.chmod(0o755)
    env = dict(os.environ)
    for k in ("TORTOISE_REPO", "TORTOISE", "SCOUT_UV", "SCOUT_PY", "SCOUT_UV_EXTRAS",
              "SCOUT_LOCK_STALE_SECS", "GH_HOST", "CELL_HOME", "GH_CONFIG_DIR",
              "OR", "OR_OPERATOR_DECLARED", "CLAIM_OWNER_HOST", "CLAIM_REPO",
              "CLAIM_NS", "CLAIM_STATE_DIR"):
        env.pop(k, None)
    env.update({
        "GIT_ALLOW_PROTOCOL": "file",
        "ORCH_QUESTION_RECEIPT_REMOTE": _git(["remote", "get-url", "origin"], repo_dir),
        "ORCH_QUESTION_RECEIPT_DIR": str(case / "receipts"),
        "HOME": str(case / "home"),
        "PATH": str(case / "bin") + ":" + os.environ.get("PATH", "/usr/bin:/bin"),
        "REPO": str(repo_dir),
        "O": str(case / "o"),
    })
    p = subprocess.run(["bash", str(REFRESH_SH), "6"], env=env, cwd=str(repo_dir),
                       capture_output=True, text=True, timeout=120)
    candidates = (case / "o" / "candidates.txt")
    return p, (candidates.read_text() if candidates.exists() else "")


def test_extract_keys_uses_explicit_structured_metadata_only():
    sync = _load_sync()
    keys = sync.extract_keys({
        "threadId": "mcp:t1",
        "title": "fix #4995 interactive thread",
        "branch": "fix/4995-t3-aware-claims",
        "linkedPullRequest": {"number": 5001, "headSha": "a" * 40},
        "pullRequests": [{"url": "https://github.com/o/r/pull/5002"}],
    })
    assert "issue-4995" in keys and "pr-5001" in keys and "5001-aaaaaaaaaaaa" in keys
    assert "pr-5002" in keys
    # No guessing from arbitrary numbers in a title or free text.
    assert sync.extract_keys({"title": "issue 4995 without a hash"}) == []
    assert sync.extract_keys({"branch": "random/4995-thing"}) == []
    assert "issue-4995" in sync.extract_keys({"branch": "feat/4995-x"})
    assert "issue-5002" in sync.extract_keys({"branch": "fix/5002abc"})
    assert sync.extract_keys({"branch": "fix/1234567890123"}) == []
    assert "pr-5002" in sync.extract_keys({"branch": "pr-5002"})
    # A GitHub-style issue object's internal database `id` is not an issue number.
    assert sync.extract_keys({"issue": {"id": 1234567890, "number": 4995}}) == ["issue-4995"]
    # Structured metadata is scoped to the invocation repo when its origin slug is known.
    assert sync.extract_keys({"linkedPullRequest": {"number": 5001, "repository": "other/repo"}}, "o/r") == []
    assert sync.extract_keys({"linkedPullRequest": {"number": 5001, "repository": "o/r"}}, "o/r") == ["pr-5001"]
    real_pr = {"host": "github.com", "repository": "other/repo", "number": 5002,
               "url": "https://github.com/other/repo/pull/5002"}
    assert sync.extract_keys({"pullRequests": [real_pr]}, "o/r") == []
    assert sync.extract_keys({"pullRequests": [dict(real_pr, repository="o/r")]}, "o/r") == ["pr-5002"]
    assert sync.extract_keys({"issues": [{"url": "https://github.com/o/r/issues/4995"}]}, "o/r") == ["issue-4995"]
    assert sync.extract_keys({"issues": [{"url": "https://github.com/other/repo/issues/4995"}]}, "o/r") == []
    # Repository-object forms are scoped too.
    other_full = {"pullRequests": [{"repository": {"full_name": "other/repo"}, "number": 42}]}
    assert sync.extract_keys(other_full, "o/r") == []
    assert sync.extract_keys({"pullRequests": [{"repository": {"full_name": "o/r"}, "number": 42}]}, "o/r") == ["pr-42"]
    other_html = {"pullRequests": [{"repository": {"html_url": "https://github.com/other/repo"}, "number": 42}]}
    assert sync.extract_keys(other_html, "o/r") == []
    other_api = {"linkedPullRequest": {"repository_url": "https://api.github.com/repos/other/repo", "number": 42}}
    assert sync.extract_keys(other_api, "o/r") == []
    # Numeric-string structured metadata is accepted.
    assert sync.extract_keys({"issue": "4995"}) == ["issue-4995"]
    assert sync.extract_keys({"issues": ["4995"]}) == ["issue-4995"]
    assert sync.extract_keys({"linkedPullRequest": "5001"}) == ["pr-5001"]
    assert sync.extract_keys({"pullRequests": ["5001"]}) == ["pr-5001"]


def test_show_fallback_preserves_list_pr_metadata_and_show_failure_is_fail_closed(tmp_path):
    origin, head, boxa, _boxb = _fleet(tmp_path)
    t3 = _write_fake_t3(tmp_path)
    # The list row lacks branch/archived (forcing show) but already carries a linked PR.
    list_row = {"threadId": THREAD_ID, "settled": False, "title": "thread",
                "linkedPullRequest": {"number": PR_NO, "headSha": head}}
    show_row = {"threadId": THREAD_ID, "settled": False, "archived": False,
                "title": "thread", "branch": "fix/4995",
                "worktreePath": str(boxa), "linkedPullRequest": None}
    fx = _fixture(tmp_path, t3, [list_row], {THREAD_ID: show_row},
                  list_trailing="trailing diagnostic line",
                  show_trailing="trailing diagnostic line",
                  show_top_error={"message": "latest run failed"})
    state = tmp_path / "state.json"
    rc, out, err = _sync(boxa, state, t3, fx)
    assert rc == 0, (out, err)
    keys = {"issue-4995", "pr-5001", "5001-%s" % head[:12]}
    assert set(_refs(origin)) == {"refs/claims/" + k for k in keys}, out
    before = _refs(origin)
    # A per-thread show failure must not DROP or MINT keys from partial metadata; it may
    # still renew the stored claims for a row the list marks active.
    fx.write_text(json.dumps({"list": [list_row], "show_rc": 2, "show_err": "show down"}))
    rc2, out2, err2 = _sync(boxa, state, t3, fx)
    assert rc2 == 1, (out2, err2)
    assert any("thread show" in e for e in out2["errors"]), out2
    assert set(_refs(origin)) == set(before)
    assert set(json.loads(state.read_text())["claims"][THREAD_ID]) == keys

    # Show metadata must positively identify the listed thread before changing its keys.
    for identity in ({"threadId": 7}, {"threadId": None}, {}, {"threadId": "other"}):
        fx = _fixture(tmp_path, t3, [list_row, {"threadId": "7"}],
                      {THREAD_ID: show_row, "7": dict(identity, branch="fix/7")})
        rc, out, _ = _sync(boxa, state, t3, fx)
        assert rc == 1 and set(_refs(origin)) == set(before), (identity, out)


def test_sync_renews_and_releases_fenced_when_thread_settles(tmp_path):
    origin, _head, boxa, _boxb = _fleet(tmp_path)
    t3 = _write_fake_t3(tmp_path)
    row = {"threadId": THREAD_ID, "settled": False, "title": "ordinary T3 thread",
           "branch": "fix/4995-t3-aware-claims", "archived": False,
           "worktreePath": str(boxa)}
    fx = _fixture(tmp_path, t3, [row])
    state = tmp_path / "state.json"
    rc, out, err = _sync(boxa, state, t3, fx, ttl=60)
    assert rc == 0, (out, err)
    assert [x["key"] for x in out["acquired"]] == ["issue-4995"]
    ref = "refs/claims/issue-4995"
    assert _owner_of(origin, ref) == "boxa:t3:" + THREAD_ID
    first_sha = _refs(origin)[ref]
    # Renewal moves the claim generation without changing the owner.
    rc2, out2, err2 = _sync(boxa, state, t3, fx, ttl=60)
    assert rc2 == 0, (out2, err2)
    assert out2["renewed"] and _refs(origin)[ref] != first_sha
    assert _owner_of(origin, ref) == "boxa:t3:" + THREAD_ID
    # Settle releases the exact fenced generation.
    settled = dict(row, settled=True)
    fx.write_text(json.dumps({"list": [settled]}))
    rc3, out3, err3 = _sync(boxa, state, t3, fx)
    assert rc3 == 0, (out3, err3)
    assert ref not in _refs(origin), out3
    assert json.loads(state.read_text())["claims"] == {}


def test_sync_releases_archived_and_disappeared_threads(tmp_path):
    origin, _head, boxa, _boxb = _fleet(tmp_path)
    t3 = _write_fake_t3(tmp_path)
    row_a = {"threadId": "mcp:a", "settled": False, "title": "#4995 a",
             "branch": "fix/4995", "archived": False, "worktreePath": str(boxa)}
    row_b = {"threadId": "mcp:b", "settled": False, "title": "pr work",
             "branch": "pr-5001", "archived": False, "worktreePath": str(boxa)}
    fx = _fixture(tmp_path, t3, [row_a, row_b])
    state = tmp_path / "state.json"
    rc, out, err = _sync(boxa, state, t3, fx)
    assert rc == 0, (out, err)
    assert set(_refs(origin)) == {"refs/claims/issue-4995", "refs/claims/pr-5001"}
    # T3 0.1.16 listActiveThreads omits archived threads, so an archived thread (like
    # a deleted one) takes the disappeared-from-list path; both release fenced.
    fx.write_text(json.dumps({"list": []}))
    rc2, out2, err2 = _sync(boxa, state, t3, fx)
    assert rc2 == 0, (out2, err2)
    assert _refs(origin) == {}
    assert json.loads(state.read_text())["claims"] == {}


def test_unreadable_t3_list_and_corrupt_state_fail_closed(tmp_path):
    origin, _head, boxa, _boxb = _fleet(tmp_path)
    t3 = _write_fake_t3(tmp_path)
    row = {"threadId": THREAD_ID, "settled": False, "title": "#4995",
           "branch": "fix/4995", "archived": False, "worktreePath": str(boxa)}
    fx = _fixture(tmp_path, t3, [row])
    state = tmp_path / "state.json"
    rc, out, err = _sync(boxa, state, t3, fx)
    assert rc == 0, (out, err)
    ref = "refs/claims/issue-4995"
    before = _refs(origin)[ref]
    saved_state = state.read_text()
    # Non-zero / non-JSON / malformed shape list: mint nothing, release nothing.
    for bad in ({"list_rc": 2, "list_err": "daemon down"}, {"list_raw": "not json"},
                {"list": "not-a-list"}, {"list": [{"threadId": "bad id!"}]},
                {"list": [row, row]},
                {"list": [dict(row, branch="fix/2"), {"threadId": "bad%3"}]},
                {"list_raw": '[{"threadId":"bad%","threadId":"ok"}]'},
                {"list_raw": '[{"threadId":"bad","nested":[]}'},
                {"list_raw": '[]\n[{"threadId":"bad%"}]'},
                {"list_raw": 'null\n[]'}, {"list_raw": '[]\nfalse'},
                {"list_raw": '[{"threadId":"ok","settled":NaN}]'}):
        fx.write_text(json.dumps(bad))
        rc_bad, out_bad, err_bad = _sync(boxa, state, t3, fx)
        assert rc_bad == 2, (bad, out_bad, err_bad)
        assert out_bad.get("readable") is False
        assert _refs(origin) == {ref: before}, "unreadable list must not change any claim"
        assert state.read_text() == saved_state
    state.write_text('{"version":1,"claims":{},"claims":{}}')
    fx.write_text(json.dumps({"list": [row]}))
    assert _sync(boxa, state, t3, fx)[0] == 2
    assert _refs(origin) == {ref: before}
    # Corrupt state refuses too instead of overwriting ownership.
    state.write_text("{not json")
    fx.write_text(json.dumps({"list": [row]}))
    rc_corrupt, out_corrupt, _ = _sync(boxa, state, t3, fx)
    assert rc_corrupt == 2 and "state" in " ".join(out_corrupt["errors"])
    assert _refs(origin)[ref] == before


def test_active_t3_claim_is_never_orphan_reaped_and_ttl_expiry_recovers(tmp_path):
    origin, _head, boxa, boxb = _fleet(tmp_path)
    t3 = _write_fake_t3(tmp_path)
    row = {"threadId": THREAD_ID, "settled": False, "title": "#4995",
           "branch": "fix/4995", "archived": False, "worktreePath": str(boxa)}
    fx = _fixture(tmp_path, t3, [row])
    state = tmp_path / "state.json"
    rc, out, err = _sync(boxa, state, t3, fx, ttl=30)
    assert rc == 0, (out, err)
    ref = "refs/claims/issue-4995"
    owner = "boxa:t3:" + THREAD_ID
    # The T3 owner is not a dead local PID: claim_orphan_reason abstains and claim_prune leaves it.
    orphan = _claims_eval(boxa, "boxa", tmp_path / "sa", "claim_orphan_reason", owner, ref)
    assert orphan.returncode != 0, (orphan.stdout, orphan.stderr)
    prune = _claims_eval(boxa, "boxa", tmp_path / "sa", "claim_prune")
    assert prune.returncode == 0, (prune.stdout, prune.stderr)
    assert ref in _refs(origin), "claim_prune must not reap a live T3 owner"
    # Another box cannot take it while the lease is unexpired.
    peer_early = _claims_eval(boxb, "boxb", tmp_path / "sb", "claim_issue_acquire", str(boxb), ISSUE, 60)
    assert peer_early.returncode != 0, (peer_early.stdout, peer_early.stderr)
    assert _owner_of(origin, ref) == owner
    # Let a tiny TTL lapse with no renewal (the crashed/offline-host case): normal claims.sh
    # reclaims it on another box.
    rc_short, out_short, err_short = _sync(boxa, state, t3, fx, ttl=1)
    assert rc_short == 0, (out_short, err_short)
    time.sleep(2.2)
    peer = _claims_eval(boxb, "boxb", tmp_path / "sb", "claim_issue_acquire", str(boxb), ISSUE, 60)
    assert peer.returncode == 0, (peer.stdout, peer.stderr)
    assert _owner_of(origin, ref).startswith("boxb:")


def test_end_to_end_interactive_thread_claims_skip_consumers_until_settle(tmp_path, monkeypatch):
    origin, head, boxa, boxb = _fleet(tmp_path)
    t3 = _write_fake_t3(tmp_path)
    # T3 0.1.16 `thread list` omits branch/archived; the publisher must read `thread show`.
    list_row = {"threadId": THREAD_ID, "settled": False, "title": "interactive #4995 thread"}
    show_row = {"threadId": THREAD_ID, "settled": False, "archived": False,
                "title": "interactive #4995 thread", "branch": "fix/4995-t3-aware-claims",
                "worktreePath": str(boxa),
                # Real T3 0.1.16 linkedPullRequest schema: no head SHA.
                "linkedPullRequest": {"projectId": "p1", "repository": "o/r",
                                      "number": PR_NO,
                                      "url": "https://github.com/o/r/pull/%d" % PR_NO}}
    # GitHub exposes the PR head as refs/pull/<N>/head; the publisher resolves the
    # per-head key from there for pr-doctor's gate.
    _git(["update-ref", "refs/pull/%d/head" % PR_NO, head], origin)
    fx = _fixture(tmp_path, t3, [list_row], {THREAD_ID: show_row})
    state = tmp_path / "state.json"
    rc, out, err = _sync(boxa, state, t3, fx, ttl=120)
    assert rc == 0, (out, err)
    refs = _refs(origin)
    expected_keys = CLAIM_KEYS | {"%d-%s" % (PR_NO, head[:12])}
    assert set(refs) == {"refs/claims/" + k for k in expected_keys}, (refs, out)
    owner = "boxa:t3:" + THREAD_ID
    for ref in refs:
        assert _owner_of(origin, ref) == owner

    # 1) claims.sh / refresh-candidates pre-flight: the issue is held, not queued.
    pre_issue = _claims_eval(boxb, "boxb", tmp_path / "sb", "claim_issue_preflight", ISSUE)
    assert pre_issue.returncode == 1, (pre_issue.stdout, pre_issue.stderr)
    assert owner in pre_issue.stdout
    pre_pr = _claims_eval(boxb, "boxb", tmp_path / "sb", "claim_pr_preflight", "o/r", PR_NO)
    assert pre_pr.returncode == 1, (pre_pr.stdout, pre_pr.stderr)
    pre_head = _claims_eval(boxb, "boxb", tmp_path / "sb", "claim_head_preflight",
                            "o/r", PR_NO, head)
    assert pre_head.returncode == 1, (pre_head.stdout, pre_head.stderr)
    # the same claim refused to a normal background claimer
    bg_rc, bg_out = _claim_cli("__mcp-claim-acquire", boxb, "issue-%d" % ISSUE,
                               "peer-thread", 60, host="boxb", state_dir=tmp_path / "sb")
    assert bg_rc == 0 and bg_out.get("rc") == "1", (bg_rc, bg_out)

    p_ref, cands = _run_refresh(tmp_path, boxa, "held")
    assert p_ref.returncode == 0, (p_ref.stdout, p_ref.stderr)
    assert str(ISSUE) not in cands and "COLLISION (cross-box issue claim)" in p_ref.stdout, \
        (cands, p_ref.stdout[-2000:])

    # 2) pr-doctor's per-head gate skips the claimed PR head.
    pr = _load_pr_doctor()
    monkeypatch.setattr(pr, "REPO", "o/r")
    monkeypatch.setattr(pr, "REPO_DIR", str(boxb))
    monkeypatch.setenv("PRD_CLAIMS_SH", str(CLAIMS_SH))
    monkeypatch.setenv("CLAIM_OWNER_HOST", "boxb")
    monkeypatch.setenv("CLAIM_STATE_DIR", str(tmp_path / "sb"))
    hold, commit = pr.pr_claim_gate({"number": PR_NO, "headRefOid": head}, dry=True)
    assert hold is not None and pr.claim_hold_token(hold) == "holder-on-foreign-box", \
        (hold, commit)
    assert owner in hold

    # 3) claim_orphan_reason does not reap an active, unexpired T3 claim.
    orphan = _claims_eval(boxa, "boxa", tmp_path / "sa", "claim_orphan_reason",
                          owner, "refs/claims/issue-%d" % ISSUE)
    assert orphan.returncode != 0, (orphan.stdout, orphan.stderr)

    # 4) Settle the thread: sync releases every key fenced, and consumers see work free again.
    settled_show = dict(show_row, settled=True)
    fx.write_text(json.dumps({"list": [dict(list_row, settled=True),
                                        ], "show": {THREAD_ID: settled_show}}))
    rc_settle, out_settle, err_settle = _sync(boxa, state, t3, fx)
    assert rc_settle == 0, (out_settle, err_settle)
    assert _refs(origin) == {}, (out_settle, _refs(origin))
    released = _claims_eval(boxb, "boxb", tmp_path / "sb", "claim_issue_preflight", ISSUE)
    assert released.returncode == 0, (released.stdout, released.stderr)
    hold2, _c = pr.pr_claim_gate({"number": PR_NO, "headRefOid": head}, dry=True)
    assert hold2 is None, hold2
    p_ref2, cands2 = _run_refresh(tmp_path, boxa, "settled")
    assert p_ref2.returncode == 0, (p_ref2.stdout, p_ref2.stderr)
    assert str(ISSUE) in cands2, (cands2, p_ref2.stdout[-2000:])

    # 5) TTL expiry: stop renewing (offline host) and a peer box reclaims via normal claims.sh.
    fx.write_text(json.dumps({"list": [list_row], "show": {THREAD_ID: show_row}}))
    state2 = tmp_path / "state2.json"
    rc_short, out_short, err_short = _sync(boxa, state2, t3, fx, ttl=1)
    assert rc_short == 0, (out_short, err_short)
    time.sleep(2.2)
    peer = _claims_eval(boxb, "boxb", tmp_path / "sb2", "claim_issue_acquire", str(boxb), ISSUE, 60)
    assert peer.returncode == 0, (peer.stdout, peer.stderr)
    assert _owner_of(origin, "refs/claims/issue-%d" % ISSUE).startswith("boxb:")


def test_release_distinguishes_absent_ref_from_unreadable_origin(tmp_path):
    origin, _head, boxa, _boxb = _fleet(tmp_path)
    t3 = _write_fake_t3(tmp_path)
    row = {"threadId": THREAD_ID, "settled": False, "title": "#4995",
           "branch": "fix/4995", "archived": False, "worktreePath": str(boxa)}
    fx = _fixture(tmp_path, t3, [row])
    state = tmp_path / "state.json"
    rc, out, err = _sync(boxa, state, t3, fx)
    assert rc == 0, (out, err)
    # An absent ref (already gone from origin) is a successful local cleanup.
    _git(["update-ref", "-d", "refs/claims/issue-4995"], origin)
    fx.write_text(json.dumps({"list": [dict(row, settled=True)]}))
    rc_absent, out_absent, err_absent = _sync(boxa, state, t3, fx)
    assert rc_absent == 0, (out_absent, err_absent)
    assert _refs(origin) == {}
    assert json.loads(state.read_text())["claims"] == {}
    # A transient unreadable origin is NOT absence: keep the commit token and report the error.
    fx.write_text(json.dumps({"list": [row]}))
    state2 = tmp_path / "state2.json"
    rc2, out2, err2 = _sync(boxa, state2, t3, fx)
    assert rc2 == 0, (out2, err2)
    before_state = json.loads(state2.read_text())
    ref = "refs/claims/issue-4995"
    assert ref in _refs(origin)
    _git(["remote", "set-url", "origin", str(tmp_path / "gone.git")], boxa)
    fx.write_text(json.dumps({"list": [dict(row, settled=True)]}))
    rc_unread, out_unread, err_unread = _sync(boxa, state2, t3, fx)
    assert rc_unread == 1, (out_unread, err_unread)
    assert any("UNREADABLE" in e for e in out_unread["errors"]), out_unread
    assert json.loads(state2.read_text())["claims"] == before_state["claims"]
    assert ref in _refs(origin), "the remote claim must survive an unreadable release attempt"


def test_shared_state_does_not_release_other_projects_claims(tmp_path):
    origin, _head, boxa, boxb = _fleet(tmp_path)
    t3 = _write_fake_t3(tmp_path)
    row_a = {"threadId": "mcp:a", "settled": False, "title": "#4995 a",
             "branch": "fix/4995", "archived": False, "worktreePath": str(boxa)}
    row_b = {"threadId": "mcp:b", "settled": False, "title": "#4996 b",
             "branch": "fix/4996", "archived": False, "worktreePath": str(boxb)}
    fx = _fixture(tmp_path, t3, [row_a])
    state = tmp_path / "state.json"  # the host-global default shape
    rc_a, out_a, err_a = _sync(boxa, state, t3, fx, host="boxa")
    assert rc_a == 0, (out_a, err_a)
    fx.write_text(json.dumps({"list": [row_b]}))
    rc_b, out_b, err_b = _sync(boxb, state, t3, fx, host="boxb")
    assert rc_b == 0, (out_b, err_b)
    assert set(_refs(origin)) == {"refs/claims/issue-4995", "refs/claims/issue-4996"}, out_b
    # Settling A releases only A's key; B's record belongs to another project tick.
    fx.write_text(json.dumps({"list": [dict(row_a, settled=True)]}))
    rc_a2, out_a2, err_a2 = _sync(boxa, state, t3, fx, host="boxa")
    assert rc_a2 == 0, (out_a2, err_a2)
    assert set(_refs(origin)) == {"refs/claims/issue-4996"}, out_a2


def test_renew_non_fence_error_keeps_state_and_reports_error(tmp_path):
    origin, _head, boxa, _boxb = _fleet(tmp_path)
    t3 = _write_fake_t3(tmp_path)
    row = {"threadId": THREAD_ID, "settled": False, "title": "#4995",
           "branch": "fix/4995", "archived": False, "worktreePath": str(boxa)}
    fx = _fixture(tmp_path, t3, [row])
    state = tmp_path / "state.json"
    rc, out, err = _sync(boxa, state, t3, fx)
    assert rc == 0, (out, err)
    before = json.loads(state.read_text())
    commit = before["claims"][THREAD_ID]["issue-4995"]["commit"]
    wrapper = tmp_path / "claims-wrapper.sh"
    wrapper.write_text(
        "#!/bin/bash\n"
        "if [ \"$1\" = \"__mcp-claim-renew\" ]; then\n"
        "  printf 'rc=1\\nref=refs/claims/issue-4995\\nowner=\\ncommit=\\nuntil=\\nresult=could not renew: the LOCAL CLOCK is unreadable, so no lease deadline can be computed\\n'\n"
        "  exit 0\n"
        "fi\n"
        "exec bash %s \"$@\"\n" % str(CLAIMS_SH)
    )
    wrapper.chmod(0o755)
    rc2, out2, err2 = _sync(boxa, state, t3, fx, claims_sh=wrapper)
    assert rc2 == 1, (out2, err2)
    assert any("LOCAL CLOCK" in e for e in out2["errors"]), out2
    assert json.loads(state.read_text())["claims"][THREAD_ID]["issue-4995"]["commit"] == commit
    assert out2["acquired"] == []
    assert _refs(origin)["refs/claims/issue-4995"]


def test_old_repo_release_failure_does_not_overwrite_old_token(tmp_path):
    origin, _head, boxa, _boxb = _fleet(tmp_path)
    t3 = _write_fake_t3(tmp_path)
    row = {"threadId": THREAD_ID, "settled": False, "title": "#4995",
           "branch": "fix/4995", "archived": False, "worktreePath": str(boxa)}
    fx = _fixture(tmp_path, t3, [row])
    state = tmp_path / "state.json"
    old_commit = "a" * 40
    state.write_text(json.dumps({
        "version": 1,
        "claims": {THREAD_ID: {"issue-4995": {
            "repo": str(tmp_path / "gone"),
            "project": str(tmp_path / "gone"),
            "ref": "refs/claims/issue-4995",
            "owner": "oldhost:t3:" + THREAD_ID,
            "commit": old_commit,
            "lease_until": 9999999999,
        }}},
    }))
    rc, out, err = _sync(boxa, state, t3, fx)
    assert rc == 1, (out, err)
    assert _refs(origin) == {}, "no second-repo claim is minted while the old token cannot be released"
    rec = json.loads(state.read_text())["claims"][THREAD_ID]["issue-4995"]
    assert rec["commit"] == old_commit
    assert any(x.get("reason") == "old-repo-release-pending" for x in out["skipped"]), out


def test_delegated_mixed_snapshot_preserves_each_generation(tmp_path):
    origin, _, box, _ = _fleet(tmp_path)
    t3 = _write_fake_t3(tmp_path)
    state = tmp_path / "state.json"
    tid = "thread:delegated-task:command%3Amcp%3Aexample"
    ids = [THREAD_ID, tid, tid.replace("%3A", ":"), tid.replace("%3A", "%3a")]
    rows = [{"threadId": value, "branch": "fix/%d" % n, "archived": False}
            for n, value in enumerate(ids, 1)]
    fx = _fixture(tmp_path, t3, rows)
    key = "issue-2"
    ref = "refs/claims/" + key
    cli = {"host": "boxa", "state_dir": tmp_path / "sa"}
    _, first = _claim_cli("__mcp-claim-acquire", box, key, tid, 120, **cli)
    assert first["rc"] == "0", first
    rc, out, _ = _sync(box, state, t3, fx, ttl=120)
    assert rc == 0 and out["adopted"][0]["commit"] == first["commit"], out
    assert set(json.loads(state.read_text())["claims"]) == set(ids)
    for n, value in enumerate(ids, 1):
        assert _owner_of(origin, "refs/claims/issue-%d" % n) == "boxa:t3:" + value
    rc, out, _ = _sync(box, state, t3, fx, ttl=3600)
    assert rc == 0 and len(out["renewed"]) == len(ids), out
    current = _refs(origin)
    assert current[ref] != first["commit"]
    _, stale = _claim_cli("__mcp-claim-release", box, key, first["commit"], tid, **cli)
    assert stale["rc"] == "1" and _refs(origin) == current
    # A decoded spelling in the saved record must not authorize a write for the encoded key.
    saved = state.read_text()
    corrupt = saved.replace("boxa:t3:" + tid, "boxa:t3:" + ids[2])
    state.write_text(corrupt)
    rc, out, _ = _sync(box, state, t3, fx)
    assert rc == 2 and not out["readable"] and state.read_text() == corrupt, out
    assert _refs(origin) == current
    state.write_text(saved)
    rows[1]["settled"] = True
    rc, out, _ = _sync(box, state, t3, _fixture(tmp_path, t3, rows))
    assert rc == 0 and _refs(origin) == {k: v for k, v in current.items() if k != ref}, out
    assert set(json.loads(state.read_text())["claims"]) == set(ids) - {tid}


def test_sync_adopts_same_owner_immediate_claim_and_releases_on_settle(tmp_path):
    origin, _head, boxa, _boxb = _fleet(tmp_path)
    t3 = _write_fake_t3(tmp_path)
    row = {"threadId": THREAD_ID, "settled": False, "title": "#4995",
           "branch": "fix/4995", "archived": False, "worktreePath": str(boxa)}
    fx = _fixture(tmp_path, t3, [row])
    # The interactive agent already claimed immediately via the MCP/CLI path with the SAME owner.
    rc, out = _claim_cli("__mcp-claim-acquire", boxa, "issue-4995", THREAD_ID, 120,
                         host="boxa", state_dir=tmp_path / "sa")
    assert rc == 0 and out.get("rc") == "0", (rc, out)
    ref = "refs/claims/issue-4995"
    immediate_sha = _refs(origin)[ref]
    assert _owner_of(origin, ref) == "boxa:t3:" + THREAD_ID
    # A second immediate claim.acquire racing the publisher's same-owner claim succeeds
    # idempotently instead of reporting self-contention (re-adopts the same generation).
    rrc, rout = _claim_cli("__mcp-claim-acquire", boxa, "issue-4995", THREAD_ID, 120,
                           host="boxa", state_dir=tmp_path / "sa")
    assert rrc == 0 and rout.get("rc") == "0", (rrc, rout)
    assert rout.get("commit") == immediate_sha and rout.get("owner") == "boxa:t3:" + THREAD_ID
    state = tmp_path / "state.json"
    rc2, out2, err2 = _sync(boxa, state, t3, fx)
    assert rc2 == 0, (out2, err2)
    assert [x["key"] for x in out2["adopted"]] == ["issue-4995"], out2
    assert json.loads(state.read_text())["claims"][THREAD_ID]["issue-4995"]["commit"] == immediate_sha
    # A healthy lease is NOT renewed every tick: the agent's own commit token stays valid.
    rc3, out3, err3 = _sync(boxa, state, t3, fx)
    assert rc3 == 0 and out3["renewed"] == [], (out3, err3)
    assert _refs(origin)[ref] == immediate_sha
    # Near expiry (a larger requested ttl), renewal takes over and releases fenced on settle.
    rc4, out4, err4 = _sync(boxa, state, t3, fx, ttl=3600)
    assert rc4 == 0 and out4["renewed"], (out4, err4)
    assert _refs(origin)[ref] != immediate_sha
    fx.write_text(json.dumps({"list": [dict(row, settled=True)]}))
    rc5, out5, err5 = _sync(boxa, state, t3, fx)
    assert rc5 == 0, (out5, err5)
    assert _refs(origin) == {}
    assert json.loads(state.read_text())["claims"] == {}


def test_claim_repo_is_invocation_checkout_even_after_worktree_removed(tmp_path):
    origin, _head, boxa, _boxb = _fleet(tmp_path)
    linked = tmp_path / "linked-wt"
    _git(["worktree", "add", "-q", "-b", "wtbranch", str(linked), "HEAD"], boxa)
    t3 = _write_fake_t3(tmp_path)
    row = {"threadId": THREAD_ID, "settled": False, "title": "#4995",
           "branch": "fix/4995", "archived": False, "worktreePath": str(linked)}
    fx = _fixture(tmp_path, t3, [row])
    state = tmp_path / "state.json"
    rc, out, err = _sync(boxa, state, t3, fx)
    assert rc == 0, (out, err)
    ref = "refs/claims/issue-4995"
    assert ref in _refs(origin)
    rec = json.loads(state.read_text())["claims"][THREAD_ID]["issue-4995"]
    assert rec["repo"] == str(boxa), "claims must anchor to the invocation checkout, not worktreePath"
    _git(["worktree", "remove", "--force", str(linked)], boxa)
    assert not linked.exists()
    fx.write_text(json.dumps({"list": [dict(row, settled=True)]}))
    rc2, out2, err2 = _sync(boxa, state, t3, fx)
    assert rc2 == 0, (out2, err2)
    assert _refs(origin) == {}, out2
    assert json.loads(state.read_text())["claims"] == {}


def test_release_retries_same_owner_newer_generation_then_drops_state(tmp_path):
    origin, _head, boxa, _boxb = _fleet(tmp_path)
    t3 = _write_fake_t3(tmp_path)
    row = {"threadId": THREAD_ID, "settled": False, "title": "#4995",
           "branch": "fix/4995", "archived": False, "worktreePath": str(boxa)}
    fx = _fixture(tmp_path, t3, [row])
    state = tmp_path / "state.json"
    rc, out, err = _sync(boxa, state, t3, fx)
    assert rc == 0, (out, err)
    old_commit = json.loads(state.read_text())["claims"][THREAD_ID]["issue-4995"]["commit"]
    # The interactive agent renews the adopted claim (same owner) -> state's commit is stale.
    rrc, rout = _claim_cli("__mcp-claim-renew", boxa, "issue-4995", old_commit, THREAD_ID, 120,
                           host="boxa", state_dir=tmp_path / "sa")
    assert rrc == 0 and rout.get("rc") == "0", (rrc, rout)
    newest = _refs(origin)["refs/claims/issue-4995"]
    assert newest != old_commit
    fx.write_text(json.dumps({"list": [dict(row, settled=True)]}))
    rc2, out2, err2 = _sync(boxa, state, t3, fx)
    assert rc2 == 0, (out2, err2)
    assert _refs(origin) == {}, out2
    assert json.loads(state.read_text())["claims"] == {}


def test_active_thread_reacquires_when_tracked_ref_disappears(tmp_path):
    origin, _head, boxa, _boxb = _fleet(tmp_path)
    t3 = _write_fake_t3(tmp_path)
    row = {"threadId": THREAD_ID, "settled": False, "title": "#4995",
           "branch": "fix/4995", "archived": False, "worktreePath": str(boxa)}
    fx = _fixture(tmp_path, t3, [row])
    state = tmp_path / "state.json"
    rc, out, err = _sync(boxa, state, t3, fx)
    assert rc == 0, (out, err)
    ref = "refs/claims/issue-4995"
    old_sha = _refs(origin)[ref]
    _git(["update-ref", "-d", ref], origin)
    rc2, out2, err2 = _sync(boxa, state, t3, fx)
    assert rc2 == 0, (out2, err2)
    assert out2["errors"] == [], out2
    assert out2["acquired"] and out2["acquired"][0]["key"] == "issue-4995", out2
    assert ref in _refs(origin) and _refs(origin)[ref] != old_sha
    assert json.loads(state.read_text())["claims"][THREAD_ID]["issue-4995"]["commit"] == _refs(origin)[ref]


def test_inactive_thread_releases_same_owner_immediate_claim_without_state(tmp_path):
    origin, _head, boxa, _boxb = _fleet(tmp_path)
    t3 = _write_fake_t3(tmp_path)
    # Agent claimed immediately, then the thread settled before the first sync tick.
    rc, out = _claim_cli("__mcp-claim-acquire", boxa, "issue-4995", THREAD_ID, 480,
                         host="boxa", state_dir=tmp_path / "sa")
    assert rc == 0 and out.get("rc") == "0", (rc, out)
    assert "refs/claims/issue-4995" in _refs(origin)
    # Real T3 0.1.16 list rows omit branch/archived even when settled; branch lives in show.
    list_row = {"threadId": THREAD_ID, "settled": True, "title": "fix-4995-t3-aware-claims"}
    show_row = {"threadId": THREAD_ID, "settled": True, "archived": False,
                "title": "fix-4995-t3-aware-claims", "branch": "fix/4995-t3-aware-claims",
                "worktreePath": str(boxa)}
    fx = _fixture(tmp_path, t3, [list_row], {THREAD_ID: show_row})
    state = tmp_path / "state.json"
    rc2, out2, err2 = _sync(boxa, state, t3, fx)
    assert rc2 == 0, (out2, err2)
    assert _refs(origin) == {}, out2
    assert json.loads(state.read_text())["claims"] == {}


def test_repo_origin_slug_parses_github_remotes(tmp_path):
    sync = _load_sync()
    repo = tmp_path / "r"
    repo.mkdir()
    _git(["init", "-q"], repo)
    _git(["remote", "add", "origin", "https://github.com/Owner/Repo.git"], repo)
    assert sync._repo_origin_slug(str(repo)) == "owner/repo"
    _git(["remote", "set-url", "origin", "git@github.com:Owner/Repo.git"], repo)
    assert sync._repo_origin_slug(str(repo)) == "owner/repo"
    _git(["remote", "set-url", "origin", "github.com:Owner/Repo.git"], repo)
    assert sync._repo_origin_slug(str(repo)) == "owner/repo"
    _git(["remote", "set-url", "origin", "https://host.example/git/Owner/Repo.git"], repo)
    assert sync._repo_origin_slug(str(repo)) == "owner/repo"
    _git(["remote", "set-url", "origin", "file:///tmp/foo/origin.git"], repo)
    assert sync._repo_origin_slug(str(repo)) == ""


def test_show_failure_still_renews_active_stored_claim(tmp_path):
    origin, _head, boxa, _boxb = _fleet(tmp_path)
    t3 = _write_fake_t3(tmp_path)
    # Real list row omits branch, so the active sync needs show; show then fails.
    list_row = {"threadId": THREAD_ID, "settled": False, "title": "thread"}
    show_row = {"threadId": THREAD_ID, "settled": False, "archived": False,
                "title": "thread", "branch": "fix/4995", "worktreePath": str(boxa)}
    fx = _fixture(tmp_path, t3, [list_row], {THREAD_ID: show_row})
    state = tmp_path / "state.json"
    rc, out, err = _sync(boxa, state, t3, fx, ttl=60)
    assert rc == 0, (out, err)
    ref = "refs/claims/issue-4995"
    old_sha = _refs(origin)[ref]
    # Large ttl puts the existing 60s lease inside the renewal window; show fails.
    fx.write_text(json.dumps({"list": [list_row], "show_rc": 2, "show_err": "show down"}))
    rc2, out2, err2 = _sync(boxa, state, t3, fx, ttl=3600)
    assert rc2 == 1, (out2, err2)
    assert out2["renewed"] and out2["renewed"][0]["key"] == "issue-4995", out2
    assert ref in _refs(origin) and _refs(origin)[ref] != old_sha
    assert json.loads(state.read_text())["claims"][THREAD_ID]["issue-4995"]["lease_until"] > 0


def test_pr_head_lookup_failure_preserves_stored_head_claim(tmp_path, monkeypatch):
    origin, head, boxa, _boxb = _fleet(tmp_path)
    t3 = _write_fake_t3(tmp_path)
    _git(["update-ref", "refs/pull/%d/head" % PR_NO, head], origin)
    list_row = {"threadId": THREAD_ID, "settled": False, "title": "thread"}
    show_row = {"threadId": THREAD_ID, "settled": False, "archived": False,
                "title": "thread", "branch": "fix/4995", "worktreePath": str(boxa),
                "linkedPullRequest": {"repository": "o/r", "number": PR_NO}}
    fx = _fixture(tmp_path, t3, [list_row], {THREAD_ID: show_row})
    state = tmp_path / "state.json"
    rc, out, err = _sync(boxa, state, t3, fx, ttl=3600)
    assert rc == 0, (out, err)
    refs = _refs(origin)
    assert "refs/claims/issue-4995" in refs
    assert "refs/claims/pr-%d" % PR_NO in refs
    assert "refs/claims/%d-%s" % (PR_NO, head[:12]) in refs
    # A git shim fails ONLY the refs/pull/<N>/head lookup; release path stays readable.
    real_git = shutil.which("git") or "/usr/bin/git"
    shim_dir = tmp_path / "shim"
    shim_dir.mkdir()
    shim = shim_dir / "git"
    shim.write_text(
        "#!/bin/bash\n"
        "for a in \"$@\"; do\n"
        "  [ \"$a\" = \"refs/pull/%d/head\" ] && exit 128\n"
        "done\n"
        "exec %s \"$@\"\n" % (PR_NO, real_git)
    )
    shim.chmod(0o755)
    monkeypatch.setenv("PATH", str(shim_dir) + ":" + os.environ.get("PATH", "/usr/bin:/bin"))
    rc2, out2, err2 = _sync(boxa, state, t3, fx)
    assert rc2 == 0, (out2, err2)
    refs2 = _refs(origin)
    assert "refs/claims/%d-%s" % (PR_NO, head[:12]) in refs2, out2
    assert "refs/claims/issue-4995" in refs2


def test_corrupt_nested_state_fails_closed_before_writes(tmp_path):
    origin, _head, boxa, _boxb = _fleet(tmp_path)
    t3 = _write_fake_t3(tmp_path)
    row = {"threadId": THREAD_ID, "settled": False, "title": "#4995",
           "branch": "fix/4995", "archived": False, "worktreePath": str(boxa)}
    fx = _fixture(tmp_path, t3, [row])
    state = tmp_path / "state.json"
    rc, out, err = _sync(boxa, state, t3, fx)
    assert rc == 0, (out, err)
    good = json.loads(state.read_text())
    before = _refs(origin)
    bad_states = []
    for mutate in (
        lambda d: d["claims"].__setitem__(THREAD_ID, []),
        lambda d: d["claims"][THREAD_ID].__setitem__("issue-4995", "notdict"),
        lambda d: d["claims"][THREAD_ID].__setitem__("badkey", d["claims"][THREAD_ID]["issue-4995"]),
        lambda d: d["claims"][THREAD_ID]["issue-4995"].__setitem__("owner", 5),
        lambda d: d["claims"][THREAD_ID]["issue-4995"].__setitem__("owner", "boxa:t3:peer:t3:" + THREAD_ID),
        lambda d: d["claims"][THREAD_ID]["issue-4995"].__setitem__("owner", "boxa:t3:bad%2"),
        lambda d: d["claims"][THREAD_ID]["issue-4995"].__setitem__("commit", "zz"),
        lambda d: d["claims"][THREAD_ID]["issue-4995"].__setitem__("lease_until", "soon"),
    ):
        d = json.loads(json.dumps(good))
        mutate(d)
        bad_states.append(d)
    for bad in bad_states:
        state.write_text(json.dumps(bad))
        rcb, outb, errb = _sync(boxa, state, t3, fx)
        assert rcb == 2, (bad, outb, errb)
        assert any("state" in e for e in outb["errors"]), outb
        assert _refs(origin) == before
        assert state.read_text() == json.dumps(bad)


def test_blocking_concurrent_tick_skips_without_writes(tmp_path):
    origin, _head, boxa, _boxb = _fleet(tmp_path)
    t3 = _write_fake_t3(tmp_path)
    row = {"threadId": THREAD_ID, "settled": False, "title": "#4995",
           "branch": "fix/4995", "archived": False, "worktreePath": str(boxa)}
    fx = _fixture(tmp_path, t3, [row])
    state = tmp_path / "state.json"
    lock_path = Path(str(state) + ".lock")
    lock_path.parent.mkdir(parents=True, exist_ok=True)
    with open(lock_path, "a+") as fh:
        fcntl.flock(fh.fileno(), fcntl.LOCK_EX | fcntl.LOCK_NB)
        try:
            rc, out, err = _sync(boxa, state, t3, fx)
        finally:
            fcntl.flock(fh.fileno(), fcntl.LOCK_UN)
    assert rc == 0, (out, err)
    assert out.get("busy") is True, out
    assert out["skipped"] == [{"reason": "sync-in-progress"}], out
    assert _refs(origin) == {}
