#!/usr/bin/env python3
"""Stub MCP server for tests/tortoise-graph-client/run.sh — no network, no key, no real graph.

Serves `tools/call` with the SHAPES the hosted Tortoise surface actually returns, and records every
call so the suite can assert WHAT was called, not merely that something was:

  - `retired`  the real #3883 shape: the answer arrives as TWO text blocks, the second being a
               `RETIRED TOOL: …` notice. Folding both is what made `get`/`health`/`stats` print
               their JSON *plus* a paragraph while every exit code stayed 0.
  - `empty`    the server's not-found convention: `{}` with `isError: false`; `empty_list` the
               legitimate `[]` a LIST verb may answer.
  - `poison`   a healthy result whose CONTENT mentions "RETIRED TOOL:" mid-line — the false-block
               direction: a read of such a point must still succeed.
  - `budget`   the server's tool-error shape: `isError: true` with a text block. Nothing set this
               mode, so the client's `isError` branch was never driven — a timed-out call could
               print the error text as the answer at exit 0 and no arm noticed.
  - `not_hot`  the record-serve verdict (#13093): `{"residency": "not-hot", "id": …}` — a DICT, so
               the client's `{}` not-found arm walks past it. It is the server saying nobody who
               could see the node was consulted, i.e. NOT an answer about the node.
  - `link_dropped` the plain-edge writer's SILENT failure: an unresolvable endpoint returns
               `created: false` as an ordinary reply (`projection/edges.py` `if not sources or not
               targets: return False`), NOT an error. The create still succeeds, so this mode is the
               half-landed write a client must refuse to report as landed (#4406 review cycle 3).

usage: stub.py <control-dir> <port>
  reads   <control-dir>/mode   before each reply
  appends <control-dir>/calls.jsonl  (one JSON body per line)
"""
import json
import os
import sys
from http.server import BaseHTTPRequestHandler, HTTPServer

CTL, PORT = sys.argv[1], int(sys.argv[2])

# ⛔ THE SERVED SURFACE IS THE RECORDED SNAPSHOT — NOT A LIST IN THIS FILE (#4303).
# This fixture used to hold a hand-written tool list and a hand-written schema map, and that is
# exactly how it certified a broken client: #3883/#11609 retired `tortoise_search`,
# `tortoise_create_point` and `tortoise_create_operator`, the fixture kept advertising them, and all
# 26 arms stayed green while three of the wrapper's five verbs called handlers the server no longer
# advertised. A fixture that restates the surface does not detect drift — it FREEZES it.
#
# `served-surface.json` is recorded FROM the server by `scripts/tortoise_surface_snapshot.py
# --record` (which stamps the date). The stub serves it verbatim, so the surface the suite asserts
# against is the surface that was measured — one copy, one provenance, no second opinion to disagree
# with. Re-record it when the surface moves; never hand-edit it.
SNAPSHOT = os.path.join(os.path.dirname(os.path.abspath(__file__)), "served-surface.json")
with open(SNAPSHOT) as _fh:
    _SNAP = json.load(_fh)
TOOLS = _SNAP["tools"]
RECORDED = _SNAP["recorded"]

# The real reply shapes, per handler — a `get` answer is a point, a `create_entity` answer is
# `{node, nudges}` (the point arm relays `create_point`'s node, whose id is what the client's
# `_first_id` reads to write the `--to` edge), a link answer is the operator. Returning one shape for
# every tool is what a stub does when it dispatches on MODE only; it also hides a reply-shape
# regression, because the verb's own arm then reads a shape its handler never sends.
#
# ⛔ A CREATED `:Event` CARRIES `eventId`, NOT `id` (ONTOLOGY §4.5) — and this fixture served a point
# shape for BOTH create arms, so the client's `_first_id` was never asked the question that broke
# `decision --to`: an Event's identity property is `eventId`, and a regex for `"id"` answers "no id",
# so the write landed, the edge did not, and the verb exited 4 (#4406).
OK_POINT = json.dumps({"id": "pt_abc", "content": "a point", "pointKind": "statement"})
OK_EVENT = json.dumps({"eventId": "ev_abc", "eventKind": "decision", "status": "live"})
OK_CREATED_POINT = json.dumps({
    "node": {"id": "pt_abc", "content": "a point", "pointKind": "statement"},
    "nudges": [],
})
OK_CREATED_EVENT = json.dumps({
    "node": {"eventId": "ev_abc", "name": "a decision", "eventKind": "decision",
             "status": "live", "startedAt": "2026-12-10T21:25:00+00:00"},
    "nudges": [],
})
OK_SEARCH = json.dumps([{"id": "pt_abc", "content": "a point", "point_kind": "statement"}])
OK_LINK = json.dumps({"id": "1a232f92922-0d6c79af6a9e", "relation": "IMPL", "operator": True})
# The operator arm's reply carries no `created` key at all (an operator point is minted, not an edge
# count) — the shape the client must NOT refuse on absence.
OK_LINK_DROPPED = json.dumps({
    "edge": {"relation": "selectedIn", "from": "pt_nope", "to": "ev_abc"},
    "created": False,
    "nudges": [],
})
OK_BY_TOOL = {
    "tortoise_get_entity": OK_POINT,
    "tortoise_create_entity": OK_CREATED_POINT,
    "tortoise_link_entities": OK_LINK,
    "tortoise_search_knowledge": OK_SEARCH,
}


def reply_for(body):
    # ⛔ A MISSING MODE FILE IS "ok", NOT A CRASH. The served surface is fetched with `tools/list`
    # BEFORE the first arm calls `mode()`, so `open(mode)` raised FileNotFoundError, the handler died
    # and the client saw `RemoteDisconnected` — a stub that answers `tools/call` but not the one
    # request that tells the client what the surface IS.
    try:
        mode = open(os.path.join(CTL, "mode")).read().strip()
    except FileNotFoundError:
        mode = "ok"
    method, rid = body.get("method"), body.get("id")
    if method == "tools/list":
        tools = []
        for name, decl in sorted(TOOLS.items()):
            tools.append({
                "name": name,
                "inputSchema": {
                    "type": "object",
                    "additionalProperties": False,
                    "properties": {p: {} for p in decl.get("properties") or []},
                    "required": list(decl.get("required") or []),
                },
            })
        result = {"tools": tools}
    elif mode == "retired":
        # The notice names the tool the caller actually asked for — the shape the server produces.
        called = (body.get("params") or {}).get("name", "tortoise_get_point")
        result = {"content": [
            {"type": "text", "text": OK_POINT},
            {"type": "text", "text": "RETIRED TOOL: `%s` has been retired from the Tortoise MCP "
                                     "surface. It still answers, but it is no longer advertised. Call "
                                     "the advertised handler instead (#3883)." % called},
        ], "isError": False}
    elif mode == "empty":
        result = {"content": [{"type": "text", "text": "{}"}], "isError": False}
    elif mode == "empty_list":
        result = {"content": [{"type": "text", "text": "[]"}], "isError": False}
    elif mode == "poison":
        result = {"content": [{"type": "text", "text":
                               '{"id":"pt_abc","content":"a point about RETIRED TOOL: handling"}'}],
                  "isError": False}
    elif mode == "budget":
        result = {"content": [{"type": "text",
                               "text": "The server's wait budget for this request was exceeded"}],
                  "isError": True}
    elif mode == "not_hot":
        # The record-serve verdict (#13093): a NON-EMPTY dict, so only an explicit residency check
        # can refuse it. The id is present and fake on purpose — a client that keys off `id` alone
        # would print "ev_nope" as the node.
        result = {"content": [{"type": "text",
                               "text": json.dumps({"residency": "not-hot", "id": "ev_nope"})}],
                  "isError": False}
    elif mode == "link_dropped":
        # The create succeeds and only the EDGE is dropped — `created: false`, `isError: false`.
        called = (body.get("params") or {}).get("name", "")
        if called == "tortoise_link_entities":
            text = OK_LINK_DROPPED
        elif called == "tortoise_create_entity":
            args = (body.get("params") or {}).get("arguments") or {}
            text = OK_CREATED_EVENT if args.get("type") == "event" else OK_CREATED_POINT
        else:
            text = OK_BY_TOOL.get(called, OK_POINT)
        result = {"content": [{"type": "text", "text": text}], "isError": False}
    elif mode == "link_dropped_concluded":
        # The `selectedIn` half-landed shape: the edge is dropped AND the decision was already stamped
        # concluded before the edge was attempted (`sdk._file_decision` stamps `endedAt`, echoes
        # `concluded`) — so this is a FINISHED decision that selected nothing, not a live one.
        called = (body.get("params") or {}).get("name", "")
        if called == "tortoise_link_entities":
            text = json.dumps({
                "edge": {"relation": "selectedIn", "from": "pt_nope", "to": "ev_abc"},
                "created": False,
                "concluded": {"status": "live", "endedAt": "2026-12-10T22:58:00+00:00"},
                "nudges": [],
            })
        elif called == "tortoise_create_entity":
            text = OK_CREATED_EVENT
        else:
            text = OK_BY_TOOL.get(called, OK_POINT)
        result = {"content": [{"type": "text", "text": text}], "isError": False}
    else:                                                    # "ok"
        called = (body.get("params") or {}).get("name", "")
        args = (body.get("params") or {}).get("arguments") or {}
        # MCP v2 scoped path (#5127): the hosted endpoint advertises the 8 core
        # tools; deferred handlers ride through read_tool/write_tool/admin_tool.
        if called in ("tortoise_read_tool", "tortoise_write_tool", "tortoise_admin_tool"):
            target = args.get("name", "")
            targs = args.get("arguments") or {}
            if target == "graph_overview":
                # Mirror the live v2 deferred schema: only these sections are valid.
                sec = targs.get("section", "summary")
                if sec not in ("summary", "graphs", "taxonomy", "choices", "structure_check"):
                    result = {"content": [{"type": "text", "text": "graph_overview: invalid section %r" % sec}], "isError": True}
                    return {"jsonrpc": "2.0", "id": rid, "result": result}
                text = json.dumps({"status": "ok", "section": sec})
            elif target == "check_connection":
                text = json.dumps({"ok": True, "graphs": []})
            elif target == "create_entity":
                text = OK_CREATED_EVENT if targs.get("type") == "event" else OK_CREATED_POINT
            elif target == "link_entities":
                text = OK_LINK
            else:
                text = OK_POINT
        elif called == "tortoise_search":
            text = OK_SEARCH
        elif called == "tortoise_get":
            text = OK_POINT
        elif called == "tortoise_create_entity" and args.get("type") == "event":
            text = OK_CREATED_EVENT
        elif called == "tortoise_get_entity" and args.get("type") == "event":
            text = OK_EVENT
        else:
            text = OK_BY_TOOL.get(called, OK_POINT)
        result = {"content": [{"type": "text", "text": text}], "isError": False}
    return {"jsonrpc": "2.0", "id": rid, "result": result}


class Handler(BaseHTTPRequestHandler):
    def log_message(self, *a):                               # silence the access log
        pass

    def do_POST(self):
        n = int(self.headers.get("Content-Length") or 0)
        body = json.loads(self.rfile.read(n) or b"{}")
        with open(os.path.join(CTL, "calls.jsonl"), "a") as fh:
            fh.write(json.dumps(body) + "\n")
        with open(os.path.join(CTL, "headers.jsonl"), "a") as fh:
            fh.write(json.dumps({
                "method": body.get("method"),
                "path": self.path,
                "headers": {k.lower(): v for k, v in self.headers.items()},
            }) + "\n")
        try:
            mode = open(os.path.join(CTL, "mode")).read().strip()
        except FileNotFoundError:
            mode = "ok"
        if mode == "deny":
            payload = json.dumps({"detail": "credential refused / bound to another graph"}).encode()
            self.send_response(403)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(payload)))
            self.end_headers()
            self.wfile.write(payload)
            return
        payload = json.dumps(reply_for(body)).encode()
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(payload)))
        self.end_headers()
        self.wfile.write(payload)


if __name__ == "__main__":
    sys.stderr.write("stub: serving the snapshot recorded %s (%d tools)\n" % (RECORDED, len(TOOLS)))
    HTTPServer(("127.0.0.1", PORT), Handler).serve_forever()
