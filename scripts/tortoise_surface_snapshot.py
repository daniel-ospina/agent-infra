#!/usr/bin/env python3
"""Record / verify the HOSTED Tortoise MCP surface (`tools/list`) as a dated snapshot.

WHY THIS EXISTS (#4303). `scripts/tortoise_graph_client.py` is the fleet's ONLY read/write path to
the graph, and it hard-codes the tool names it calls. The surface it calls moves independently of
this repo: #3883 and #11609 retired 68 -> 26 names and the client followed none of them, so `search`
refused and both WRITE verbs (`evidence`, `decision`) pointed at handlers the server no longer
advertises. `tests/tortoise-graph-client/` exists to catch exactly that, and it did not — because
its fixture held a HAND-WRITTEN tool list, so it froze the drift instead of detecting it (a green
suite over a broken client).

The fix is a pin with a provenance: one recorded snapshot, taken from the server, dated, and
regenerable by this script. The suite asserts against it; nobody edits it from memory.

USAGE
  tortoise_surface_snapshot.py --record            # fetch tools/list, rewrite the snapshot
  tortoise_surface_snapshot.py --check             # fetch tools/list, exit 1 on any drift
  tortoise_surface_snapshot.py --print             # print the live surface, one name per line

EXIT CODES: 0 ok · 2 usage · 3 graph unreachable / not configured (never a silent skip) · 4 a
            2xx that carried no usable surface · 5 drift · 6 the snapshot is unreadable

⛔ A snapshot is a PIN, not an oracle. When the surface legitimately moves, RE-RECORD with
`--record` (which states today's date) and migrate the client in the same change — never hand-edit
the file to match the client, which is the defect this script replaces.
"""
from __future__ import annotations

import json
import os
import sys
import urllib.error
import urllib.request

HERE = os.path.dirname(os.path.abspath(__file__))
SNAPSHOT = os.path.join(HERE, "..", "tests", "tortoise-graph-client", "served-surface.json")

KEY = os.environ.get("TORTOISE_MCP_API_KEY") or os.environ.get("TORTOISE_API_KEY") or ""
URL = os.environ.get("TORTOISE_API_URL") or "https://api.premiselabs.co"
EP = URL.rstrip("/") + "/mcp/"

# The first line of a tool's description, bounded: enough to identify the handler in a review of a
# snapshot diff, nowhere near enough to churn the file every time the prose is edited.
SUMMARY_CHARS = 120


def fetch():
    if not KEY:
        sys.stderr.write(
            "GRAPH-UNREACHABLE(NO-KEY): neither TORTOISE_MCP_API_KEY nor TORTOISE_API_KEY is set.\n"
            "  remedy: put the hosted key in ~/keys.env (mode 600) and source it.\n"
            "  Do NOT silently fall back to another graph, and do NOT hand-edit the snapshot.\n"
        )
        sys.exit(3)
    body = json.dumps({"jsonrpc": "2.0", "id": 1, "method": "tools/list"}).encode()
    req = urllib.request.Request(
        EP,
        data=body,
        headers={
            "Authorization": "Bearer " + KEY,
            "Content-Type": "application/json",
            "Accept": "application/json, text/event-stream",
        },
    )
    try:
        with urllib.request.urlopen(req, timeout=30) as f:
            raw = f.read().decode("utf-8", "replace")
    except urllib.error.HTTPError as e:
        sys.stderr.write("GRAPH-UNREACHABLE(HTTP %s): %s\n"
                         % (e.code, e.read().decode("utf-8", "replace")[:400]))
        sys.exit(3)
    except Exception as e:  # noqa: BLE001 - any transport failure is the same verdict
        sys.stderr.write("GRAPH-UNREACHABLE(%s): %s\n" % (type(e).__name__, str(e)[:300]))
        sys.exit(3)
    # streamable-http answers as SSE frames; take the frame that carries the result.
    payload = raw
    frames = []
    for line in raw.splitlines():
        if line.startswith("data:"):
            try:
                frames.append(json.loads(line[len("data:"):].lstrip(" \t")))
            except ValueError:
                continue
    if frames:
        results = [f for f in frames if isinstance(f, dict) and "result" in f]
        if not results:
            sys.stderr.write("GRAPH-BAD-RESPONSE: %s\n" % raw[:400])
            sys.exit(4)
        payload = json.dumps(results[-1])
    try:
        reply = json.loads(payload)
    except ValueError:
        sys.stderr.write("GRAPH-BAD-RESPONSE: %s\n" % raw[:400])
        sys.exit(4)
    tools = ((reply.get("result") or {}).get("tools")) or []
    if not tools:
        # ⛔ AN EMPTY SURFACE IS A FAILED READ, NEVER A SNAPSHOT. Writing it would make every
        # membership assertion in the suite pass vacuously.
        sys.stderr.write("GRAPH-EMPTY-RESULT(tools/list): the server advertised NO tools — "
                         "refusing to record an empty surface\n")
        sys.exit(4)
    return tools


def shape(tools):
    """The snapshot's `tools` map: name -> {properties, required, summary}, sorted by name."""
    out = {}
    for t in tools:
        name = t.get("name") if isinstance(t, dict) else None
        if not name:
            continue
        schema = t.get("inputSchema") or {}
        props = schema.get("properties")
        desc = (t.get("description") or "").strip().splitlines()
        out[name] = {
            "properties": sorted(props) if isinstance(props, dict) else [],
            "required": sorted(schema.get("required") or []),
            "summary": (desc[0][:SUMMARY_CHARS] if desc else ""),
        }
    return dict(sorted(out.items()))


def main(argv):
    if not argv or argv[0] not in ("--record", "--check", "--print"):
        sys.stderr.write(__doc__ or "")
        return 2
    live = shape(fetch())
    # ⛔ THE NON-EMPTY GUARD MUST RUN ON THE SHAPED SURFACE, NOT THE RAW REPLY (review 2026-12-03 P2).
    # `fetch()` rejects an empty `result.tools`, but `shape()` is what drops entries with no usable
    # name — and `--record` wrote whatever `shape()` returned. Measured: `shape([{'foo':1}])`,
    # `shape({'error': 'Unauthorized'})` and `shape('unauthorized')` all return `{}`, so a 200 whose
    # `tools` was garbage would have OVERWRITTEN a good snapshot with `count: 0`, destroying the very
    # oracle the pin reads (the suite would red afterwards — against a pin that no longer exists).
    if not live:
        sys.stderr.write("GRAPH-EMPTY-RESULT(tools/list): the reply carried no tool with a usable "
                         "name — refusing to record an empty surface\n")
        return 4
    if argv[0] == "--print":
        for name in live:
            print(name)
        return 0
    if argv[0] == "--check":
        try:
            with open(SNAPSHOT) as f:
                pinned = json.load(f).get("tools") or {}
        except (OSError, ValueError) as e:
            # ⛔ A DISTINCT CODE FROM DRIFT (review 2026-12-03 P2): "the pin drifted" and "I could not
            # read the pin" are different facts, and a shared exit code lets a caller treat an
            # unreadable snapshot as a detector that fired.
            sys.stderr.write("SNAPSHOT-UNREADABLE: %s\n" % e)
            return 6
        added = sorted(set(live) - set(pinned))
        gone = sorted(set(pinned) - set(live))
        changed = sorted(n for n in set(live) & set(pinned) if live[n] != pinned[n])
        if added or gone or changed:
            print("DRIFT: added=%s gone=%s changed=%s" % (added, gone, changed))
            return 5
        print("OK: the snapshot matches the live surface (%d tools)" % len(live))
        return 0
    doc = {
        "_readme": (
            "RECORDED FROM THE SERVER by scripts/tortoise_surface_snapshot.py --record. "
            "tests/tortoise-graph-client/ asserts that every tool name scripts/tortoise_graph_client.py "
            "can emit is a member of this map, so CLIENT-side drift (a lane reintroducing a retired "
            "name) reddens a test instead of a lane's research step (#4303). SCOPE, STATED HONESTLY: "
            "this is the surface as recorded on `recorded`, not as it is now — a SERVER-side retirement "
            "leaves that pin green, and is caught at call time by the client's GRAPH-RETIRED-TOOL "
            "guard or by `tortoise_surface_snapshot.py --check` against the live endpoint. Never "
            "hand-edit: re-record (which re-dates the file) and migrate the client in the same change."
        ),
        "recorded": __import__("datetime").date.today().isoformat(),
        "endpoint": URL.rstrip("/") + "/mcp/",
        "count": len(live),
        "tools": live,
    }
    with open(SNAPSHOT, "w") as f:
        json.dump(doc, f, indent=1, sort_keys=True)
        f.write("\n")
    print("RECORDED %d tools -> %s" % (len(live), os.path.normpath(SNAPSHOT)))
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
