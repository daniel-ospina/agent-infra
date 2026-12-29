#!/usr/bin/env python3
"""Verify desktop research and check explicitly selected workspace MCP files."""

import argparse
import asyncio
import json
import os
from pathlib import Path
import signal
import stat
import subprocess
import sys


ROOT = Path(__file__).resolve().parents[2]
SERVER = ROOT / "mcp-servers/seo-intelligence"
TOOLS = {"perplexity_search", "perplexity_research"}


def drift(path):
    try:
        config = json.loads(path.read_text(encoding="utf-8"))
        servers = config.get("mcpServers", {}) if isinstance(config, dict) else None
    except FileNotFoundError:
        servers = {}
    except (OSError, ValueError):
        return ["cannot read MCP config as JSON. Repair the file and rerun."]
    if not isinstance(servers, dict):
        return ["mcpServers must be an object. Repair the file and rerun."]
    problems = []
    if "exa" in servers:
        problems.append("exa is retired. Remove its mcpServers entry.")
    tortoise = servers.get("tortoise")
    if isinstance(tortoise, dict) and "command" in tortoise:
        problems.append("tortoise uses legacy stdio. Use the HTTP entry from templates/.mcp.base.json or your self-hosted HTTP URL.")
    if "seo-intelligence" not in servers:
        problems.append("seo-intelligence is missing. Add its desktop entry from templates/.mcp.base.json.")
    return problems


async def stdio_check(env):
    proc = await asyncio.create_subprocess_exec(
        "/bin/zsh", "-c", 'cd -- "$1" && exec ./node_modules/.bin/tsx ./server.ts',
        "seo-intelligence", str(SERVER),
        env=env, stdin=subprocess.PIPE, stdout=subprocess.PIPE,
        stderr=subprocess.DEVNULL, start_new_session=True,
        limit=1024 * 1024,
    )

    async def send(method, **fields):
        message = dict(jsonrpc="2.0", method=method, **fields)
        proc.stdin.write(json.dumps(message).encode() + b"\n")
        await proc.stdin.drain()

    async def reply(request_id):
        while line := await proc.stdout.readline():
            message = json.loads(line)
            if not isinstance(message, dict) or message.get("jsonrpc") != "2.0":
                raise ValueError
            if message.get("id") == request_id:
                result = message.get("result")
                if "error" in message or not isinstance(result, dict):
                    raise ValueError
                return result
        raise ValueError

    async def handshake():
        await send("initialize", id=1, params={
            "protocolVersion": "2025-06-18", "capabilities": {},
            "clientInfo": {"name": "desktop-research-check", "version": "1"},
        })
        initialized = await reply(1)
        if initialized.get("protocolVersion") != "2025-06-18":
            raise ValueError
        await send("notifications/initialized")
        await send("tools/list", id=2)
        tools = (await reply(2)).get("tools")
        return isinstance(tools, list) and TOOLS <= {
            tool.get("name") for tool in tools
            if isinstance(tool, dict) and isinstance(tool.get("name"), str)
        }

    try:
        return await asyncio.wait_for(handshake(), timeout=10)
    finally:
        proc.stdin.close()
        try:
            os.killpg(proc.pid, signal.SIGKILL)
        except ProcessLookupError:
            pass
        await proc.wait()


def verify():
    # An interactive parent may already have the key. Force zsh to resolve it afresh.
    env = os.environ.copy()
    env.pop("PERPLEXITY_API_KEY", None)
    # GUI launches can start without login-shell additions such as Homebrew's bin.
    env["PATH"] = "/usr/bin:/bin:/usr/sbin:/sbin"
    profile = Path(env.get("ZDOTDIR") or Path.home()) / ".zshenv"
    try:
        if profile.exists() and stat.S_IMODE(profile.stat().st_mode) != 0o600:
            print(f"{profile}: set mode 0600 and rerun.", file=sys.stderr)
            return False
        key = subprocess.run(
            ["/bin/zsh", "-c", """exec /bin/sh -c 'test -n "${PERPLEXITY_API_KEY:-}"'"""],
            env=env, capture_output=True, timeout=10,
        )
    except (OSError, subprocess.TimeoutExpired):
        print("Could not check /bin/zsh -c. Check the shell and its startup files.", file=sys.stderr)
        return False
    if key.returncode != 0:
        print(
            f"PERPLEXITY_API_KEY present=false. Move its export from the interactive profile "
            f"to {profile}, or source a private credential file there. "
            "Create the profile if needed, set mode 0600, and rerun.",
            file=sys.stderr,
        )
        return False
    print("PERPLEXITY_API_KEY present=true")
    if not os.access(SERVER / "node_modules/.bin/tsx", os.X_OK):
        print(f"seo-intelligence launcher missing. Run npm ci in {SERVER} and rerun.", file=sys.stderr)
        return False
    try:
        ready = asyncio.run(stdio_check(env))
    except (OSError, ValueError, TimeoutError, asyncio.TimeoutError):
        ready = False
    if not ready:
        print(
            "seo-intelligence stdio check failed. Check that the zsh startup file is silent "
            "and that Node and the checkout's npm dependencies are available to /bin/zsh -c. "
            "Expected initialize and tools/list with both Perplexity tools.",
            file=sys.stderr,
        )
        return False
    print("seo-intelligence stdio OK (perplexity_search, perplexity_research)")
    return True


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--verify", action="store_true", help="check macOS shell and stdio")
    parser.add_argument("workspaces", nargs="*", type=Path, help="desktop workspace roots")
    args = parser.parse_args()
    if not args.verify and not args.workspaces:
        parser.error("specify --verify or at least one desktop workspace")
    ok = not args.verify or verify()
    for workspace in args.workspaces:
        path = workspace / ".mcp.json"
        for problem in drift(path):
            print(f"{path}: {problem}", file=sys.stderr)
            ok = False
    return 0 if ok else 1


if __name__ == "__main__":
    sys.exit(main())
