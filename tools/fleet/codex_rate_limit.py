#!/usr/bin/env python3
"""Read Codex OAuth quota without a turn. All timestamps are Unix seconds.

probe is stateless. sync reconciles an observed reading with the local hold.
latch defaults to a manual hold. Use --err-at and --last-ok to replay errors.
Unknown quota never authorizes a recovery or an automatic refusal.
"""
import argparse
import fcntl
import json
import math
import os
from pathlib import Path
import select
import shutil
import signal
import subprocess
import tempfile
import time


def resolve_codex_bin():
    if "CODEX_BIN" in os.environ:
        return shutil.which(os.environ["CODEX_BIN"])
    home = Path.home()
    candidates = ["codex", "/usr/local/bin/codex"]
    for root in (Path("/usr/local/nvm"), home / ".nvm"):
        candidates.extend(sorted(root.glob("versions/node/*/bin/codex"), reverse=True))
    candidates.extend([home / ".local/bin/codex", "/opt/homebrew/bin/codex"])
    for candidate in candidates:
        found = shutil.which(str(candidate))
        if found:
            return found
    return None


def _responses(pipe, deadline):
    # readline() can block forever after select() reports a partial line.
    buf = b""
    budget = 1024 * 1024
    while budget > 0:
        remaining = deadline - time.monotonic()
        if remaining <= 0 or not select.select([pipe], [], [], remaining)[0]:
            raise TimeoutError
        data = os.read(pipe.fileno(), 65536)
        if not data:
            raise ValueError("unexpected EOF")
        budget -= len(data)
        lines = (buf + data).split(b"\n")
        buf = lines.pop()
        for line in lines:
            msg = json.loads(line)
            if not isinstance(msg, dict) or msg.get("jsonrpc", "2.0") != "2.0":
                raise ValueError("invalid RPC message")
            if "id" not in msg and isinstance(msg.get("method"), str):
                continue  # unsolicited notification
            if ("error" in msg or type(msg.get("id")) is not int
                    or not isinstance(msg.get("result"), dict)):
                raise ValueError("invalid RPC response")
            yield msg["id"], msg["result"]
    raise ValueError("oversized response")


def _reading(result):
    buckets = result.get("rateLimitsByLimitId")
    snapshot = buckets["codex"] if isinstance(buckets, dict) and "codex" in buckets else result["rateLimits"]
    windows = []
    for key in ("primary", "secondary"):
        window = snapshot.get(key)
        if window is None:
            continue
        pct, reset = window["usedPercent"], window.get("resetsAt")
        if type(pct) not in (int, float) or not math.isfinite(pct) or pct < 0:
            raise ValueError("invalid usage")
        if reset is not None and (type(reset) is not int or reset < 0):
            raise ValueError("invalid reset")
        windows.append((pct, reset))
    # A later reset only bounds recovery if every exhausted window has a known reset.
    pct, reset = max(windows, key=lambda w: (min(w[0], 100), w[1] or 0))
    if any(used >= 100 and until is None for used, until in windows):
        reset = None
    has_permission = "ordinaryUsageAllowed" in result
    permission = result.get("ordinaryUsageAllowed")
    if has_permission and permission is not None and type(permission) is not bool:
        raise ValueError("invalid permission")
    plan = snapshot.get("planType")
    reading = {"quota_ok": pct < 100, "used_pct": pct, "resets_at": reset,
               "plan_type": plan if isinstance(plan, str) else None}
    # Explicit null prevents inferring recovery. Legacy responses omit permission.
    if pct < 100 and has_permission and permission is None:
        reading.update(quota_ok=None, error="permission-unavailable")
    return reading


def probe_codex_rate_limits(timeout=2.0):
    """Return a measured quota or an explicit unknown, without exposing RPC data."""
    try:
        binary = resolve_codex_bin()
        if not binary:
            return {"quota_ok": None, "error": "codex-missing"}
        if not math.isfinite(timeout) or timeout <= 0:
            raise ValueError("invalid timeout")
        deadline = time.monotonic() + timeout
        with subprocess.Popen([binary, "app-server", "--stdio"], stdin=subprocess.PIPE,
                              stdout=subprocess.PIPE, stderr=subprocess.DEVNULL,
                              start_new_session=True, bufsize=0) as proc:
            try:
                replies = _responses(proc.stdout, deadline)

                def send(**msg):
                    proc.stdin.write(json.dumps(msg).encode() + b"\n")

                send(id=1, method="initialize", params={
                    "clientInfo": {"name": "fleet_quota", "version": "1.0"}})
                if next(replies)[0] != 1:
                    raise ValueError("unexpected initialize id")
                send(method="initialized", params={})
                send(id=2, method="account/rateLimits/read")
                request_id, result = next(replies)
                if request_id != 2:
                    raise ValueError("unexpected quota id")
                return _reading(result)
            finally:
                # The npm launcher may have spawned a native server.
                try:
                    os.killpg(proc.pid, signal.SIGKILL)
                except ProcessLookupError:
                    pass
                finally:
                    proc.kill()
                    proc.wait()
    except TimeoutError:
        return {"quota_ok": None, "error": "timeout"}
    except (OSError, ValueError, KeyError, TypeError, AttributeError, OverflowError, RecursionError):
        return {"quota_ok": None, "error": "probe-failed"}


def _write(path, state):
    with tempfile.NamedTemporaryFile(dir=path.parent, mode="w", delete=False) as tmp:
        try:
            json.dump(state, tmp, allow_nan=False)
            tmp.flush()
            os.replace(tmp.name, path)
        finally:
            Path(tmp.name).unlink(missing_ok=True)


def _transition(state, command, now, reading, source, until, err_at, last_ok):
    providers = state.setdefault("providers", {})
    cleared = state.setdefault("cleared", {})
    old = providers.get("codex", {})
    watermark = cleared.get("codex", 0)
    active = bool(old) and (old.get("until") is None or old["until"] > now)
    manual = active and old.get("source") == "manual"
    if command == "sync" and reading["quota_ok"] is not None:
        if now <= max(watermark, old.get("err_at", 0)):
            # A concurrent sync finished first. Use its newer observation, but
            # never turn an RPC failure into a denial from cached data.
            if active and old.get("source") == "probe":
                reading = {"quota_ok": False, "used_pct": old.get("used_pct"),
                           "plan_type": old.get("plan_type"), "resets_at": old.get("until")}
            elif now <= watermark or not active or reading["quota_ok"]:
                reading = {"quota_ok": None, "error": "superseded"}
        elif reading["quota_ok"]:
            cleared["codex"] = now
            if not manual:
                providers.pop("codex", None)
        elif not manual:
            providers["codex"] = {"source": "probe", "until": reading["resets_at"],
                                  "err_at": now, "used_pct": reading.get("used_pct"),
                                  "plan_type": reading.get("plan_type")}
    elif command == "clear":
        providers.pop("codex", None)
        cleared["codex"] = max(watermark, now, old.get("err_at", 0))
    elif command == "latch":
        cleared["codex"] = max(watermark, last_ok)
        if source == "manual":
            providers["codex"] = {"source": source, "until": until}
        elif not manual:
            event = now if err_at is None else err_at
            if old.get("err_at", 0) <= cleared["codex"]:
                providers.pop("codex", None)
            if event > max(cleared["codex"], old.get("err_at", 0)):
                providers["codex"] = {"source": source, "until": until, "err_at": event}

    hold = providers.get("codex", {})
    active = bool(hold) and (hold.get("until") is None or hold["until"] > now)
    return {**reading, "active": active, "source": hold.get("source"),
            "until": hold.get("until"), "cleared": cleared.get("codex", 0)}


def _read_state(path):
    try:
        return json.loads(path.read_text())
    except FileNotFoundError:
        return {"providers": {}, "cleared": {}}


def update_latch(path, command, *, reading=None, source=None, until=None,
                 err_at=None, last_ok=0, now=None):
    """Serialize read/modify/replace across concurrent lane processes."""
    path = Path(path).expanduser()
    if command == "status":
        return _transition(_read_state(path), command, time.time() if now is None else now,
                           {}, None, None, None, 0)
    path.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
    source = source or ("error" if err_at is not None else "manual")
    with open(str(path) + ".lock", "a") as lock:
        deadline = time.monotonic() + 0.25
        while True:
            try:
                fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
                break
            except BlockingIOError:
                if time.monotonic() >= deadline:
                    raise
                time.sleep(0.01)
        state = _read_state(path)
        before = json.dumps(state)
        result = _transition(state, command, time.time() if now is None else now,
                             reading or {}, source, until, err_at, last_ok)
        if json.dumps(state) != before:
            _write(path, state)
        return result


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("command", choices=("probe", "sync", "status", "clear", "latch"))
    parser.add_argument("--state", default=os.environ.get("CODEX_RATE_LIMIT_LATCH_PATH")
                        or "~/.pi/agent/state/codex-rate-limit-latch.json")
    parser.add_argument("--timeout", type=float, default=2.0)
    parser.add_argument("--source")
    parser.add_argument("--until", "--resets-at", type=int)
    parser.add_argument("--err-at", type=float)
    parser.add_argument("--last-ok", type=float, default=0)
    args = parser.parse_args()
    started = time.time()
    reading = probe_codex_rate_limits(args.timeout) if args.command in ("probe", "sync") else {}
    result = reading
    state_errors = (OSError, ValueError, TypeError, AttributeError, RecursionError)
    if args.command != "probe":
        try:
            result = update_latch(args.state, args.command, reading=reading, source=args.source,
                                  until=args.until, err_at=args.err_at, last_ok=args.last_ok,
                                  now=started if args.command == "sync" else None)
        except state_errors:
            result = {**reading, "state_error": "latch-unavailable"}
            if args.command == "sync":
                # Atomic replacement makes the last published manual hold
                # readable even when a competing writer still owns the lock.
                try:
                    result.update(update_latch(args.state, "status"))
                except state_errors:
                    pass
    if args.command == "sync":
        result["blocked"] = (result["quota_ok"] is False or
                             (result.get("active") is True and result.get("source") == "manual"))
    print(json.dumps(result, separators=(",", ":")))
    return int("state_error" in result and args.command != "sync")


if __name__ == "__main__":
    raise SystemExit(main())
