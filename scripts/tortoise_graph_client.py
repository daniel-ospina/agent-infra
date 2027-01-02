#!/usr/bin/env python3
"""Client half of tortoise-graph.sh — hosted Tortoise MCP over plain JSON-RPC.

Kept deliberately dumb: one POST per call, no state, no session reuse, no retries that could
turn a refusal into a wrong answer. Prints the tool result as JSON on stdout.
"""
from __future__ import annotations

import json
import os
import re
import sys
import urllib.error
import urllib.request
from datetime import datetime, timezone

EP = os.environ["TORTOISE_GRAPH_EP"]
KEY = os.environ["TORTOISE_GRAPH_KEY"]
HDRS = {
    "Authorization": "Bearer " + KEY,
    "Content-Type": "application/json",
    "Accept": "application/json, text/event-stream",
}

_id = 0

# ── Repo-scoped graph routing (#5127) ─────────────────────────────────────────
# Mirrors extensions/shared/tortoise-route.mjs and Tortoise's project_routing.py.
# The client is FARMED FLAT to ~/.pi/agent/scripts (scripts/tortoise-graph.sh +
# scripts/tortoise_graph_client.py with no sibling module), so the resolver is
# repeated here deliberately; tests/tortoise-graph-client/ drives both against
# the same fixtures.
_AGENT_INFRA_GRAPH = "g_21f41bcd658a4886b6f4ba7939"
_HEADER_ORG = "X-Tortoise-Org"
_HEADER_WRITE_GRAPH = "X-Tortoise-Write-Graph"
_HEADER_READ_GRAPHS = "X-Tortoise-Read-Graphs"
_WRITE_GRAPH_NONE = "__none__"
_READ_GRAPHS_NONE = "__none__"
_ALLOWED_ROUTING_KEYS = {"org", "write_graph", "read_graphs"}
_MAX_ROUTING_BYTES = 64 * 1024
_MAX_GIT_FILE_BYTES = 8192
_GRAPH_ARGUMENT_EXCLUDED = frozenset({"configure_workspace_source", "list_workspace_sources"})
_GRAPH_WRITE_TOOL_NAMES = frozenset({
    "tortoise_ingest", "tortoise_write_tool", "tortoise_admin_tool",
    "create_entity", "link_entities", "link_evidence", "link_provenance",
    "annotate_evidence", "update_entity", "retract_entity", "supersede_entity",
    "delete_entity", "manage_choices", "adjust_relevance", "conclude_decision",
    "register_source", "capture_session", "configure_workspace_source",
    "set_source_trust",
    # legacy wrapper spellings translated to v2 on the scoped path
    "tortoise_create_entity", "tortoise_link_entities",
    "tortoise_create_point", "tortoise_create_operator",
})

ROUTE = {"kind": "none"}


def _safe_text(value):
    return isinstance(value, str) and bool(value) and all(0x20 <= ord(ch) <= 0x7E for ch in value)


def _reserved(value):
    return "," in value or value in ("*", _WRITE_GRAPH_NONE, _READ_GRAPHS_NONE)


def _read_small_file(path, max_bytes):
    try:
        st = os.lstat(path)
        if os.path.islink(path) or not os.path.isfile(path) or st.st_size > max_bytes:
            return None
        with open(path, "r", encoding="utf-8") as fh:
            return fh.read()
    except OSError:
        return None


def _find_checkout_roots(start_dir):
    roots = []
    base = os.path.abspath(start_dir or os.getcwd())
    cur = base
    while True:
        marker = os.path.join(cur, ".git")
        try:
            st = os.lstat(marker)
        except OSError:
            st = None
        if st is not None and not os.path.islink(marker):
            if os.path.isdir(marker) and not os.path.islink(marker):
                roots.append(cur)
                return roots
            if os.path.isfile(marker):
                roots.append(cur)
                raw = _read_small_file(marker, _MAX_GIT_FILE_BYTES)
                if raw:
                    lines = [ln for ln in raw.splitlines() if ln.startswith("gitdir: ")]
                    if lines:
                        try:
                            git_dir = os.path.abspath(os.path.join(cur, lines[0][len("gitdir: "):].strip()))
                            common = _read_small_file(os.path.join(git_dir, "commondir"), _MAX_GIT_FILE_BYTES)
                            if common:
                                common_dir = os.path.abspath(os.path.join(git_dir, common.strip()))
                                if (os.path.basename(common_dir) == ".git"
                                        and os.path.dirname(git_dir) == os.path.join(common_dir, "worktrees")):
                                    main_root = os.path.dirname(common_dir)
                                    if os.path.exists(os.path.join(main_root, ".git")) and main_root not in roots:
                                        roots.append(main_root)
                        except OSError:
                            pass
                return roots
        parent = os.path.dirname(cur)
        if parent == cur:
            return roots
        cur = parent


def _is_agent_infra_root(root):
    try:
        with open(os.path.join(root, "package.json"), "r", encoding="utf-8") as fh:
            pkg = json.load(fh)
        return isinstance(pkg, dict) and pkg.get("name") == "agent-infra"
    except (OSError, ValueError):
        return False


def _parse_route_object(data):
    if not isinstance(data, dict):
        return None, "top-level JSON must be an object"
    unknown = [k for k in data if k not in _ALLOWED_ROUTING_KEYS]
    org = None
    if "org" in data:
        raw = data["org"]
        if not isinstance(raw, str) or not raw.strip() or not _safe_text(raw.strip()) or _reserved(raw.strip()):
            return None, "'org' must be a non-empty plain-ASCII single-line string without commas or reserved values"
        org = raw.strip()
    write_present = False
    write_graph = None
    read_only = False
    if "write_graph" in data:
        write_present = True
        raw = data["write_graph"]
        if raw is None:
            write_graph = None
            read_only = True
        elif isinstance(raw, str) and raw.strip() and not _reserved(raw.strip()) and _safe_text(raw.strip()):
            write_graph = raw.strip()
        else:
            return None, "'write_graph' must be a non-empty plain-ASCII single-line graph id or null"
    read_present = False
    read_graphs = []
    if "read_graphs" in data:
        read_present = True
        raw = data["read_graphs"]
        if raw == "*":
            read_graphs = ["*"]
        elif isinstance(raw, list):
            for item in raw:
                if not isinstance(item, str) or not item.strip() or not _safe_text(item) or _reserved(item.strip()):
                    return None, "'read_graphs' entries must be non-empty plain-ASCII graph ids without commas or reserved values"
                value = item.strip()
                if value not in read_graphs:
                    read_graphs.append(value)
        else:
            return None, "'read_graphs' must be a list of graph ids or \"*\""
    return {
        "unknown": unknown,
        "org": org,
        "writeGraphPresent": write_present,
        "writeGraph": write_graph,
        "readOnly": read_only,
        "readGraphsPresent": read_present,
        "readGraphs": read_graphs,
    }, None


def _load_route(start_dir):
    base = os.path.abspath(start_dir or os.getcwd())
    roots = _find_checkout_roots(base)
    repo_root = roots[0] if roots else base
    identity = "agent-infra" if _is_agent_infra_root(repo_root) else "generic"
    search_dirs = []
    for d in [base] + roots:
        if d not in search_dirs:
            search_dirs.append(d)
    route_file = None
    raw = None
    file_error = None
    for d in search_dirs:
        candidate = os.path.join(d, ".tortoise.json")
        try:
            st = os.lstat(candidate)
        except FileNotFoundError:
            continue
        except OSError:
            route_file = candidate
            file_error = "cannot inspect %s" % candidate
            break
        route_file = candidate
        if os.path.islink(candidate):
            file_error = "symlinked .tortoise.json refused (%s)" % candidate
            break
        if not os.path.isfile(candidate):
            file_error = "not a regular file (%s)" % candidate
            break
        if st.st_size > _MAX_ROUTING_BYTES:
            file_error = "file exceeds %d bytes (%s)" % (_MAX_ROUTING_BYTES, candidate)
            break
        try:
            with open(candidate, "rb") as fh:
                data_bytes = fh.read()
            raw = data_bytes.decode("utf-8")
        except (OSError, UnicodeDecodeError):
            file_error = "cannot read %s" % candidate
        break
    if file_error:
        return {"kind": "error", "identity": identity, "repoRoot": repo_root, "routeFile": route_file, "reason": file_error}
    if raw is None:
        if identity == "agent-infra":
            return {
                "kind": "error", "identity": identity, "repoRoot": repo_root, "routeFile": route_file,
                "reason": "agent-infra checkout %s has no .tortoise.json — refusing to use the workspace default graph" % repo_root,
            }
        return {"kind": "none", "identity": identity, "repoRoot": repo_root}
    try:
        data = json.loads(raw)
    except ValueError:
        return {"kind": "error", "identity": identity, "repoRoot": repo_root, "routeFile": route_file,
                "reason": "malformed JSON in %s — ignoring route" % route_file}
    parsed, err = _parse_route_object(data)
    if err:
        return {"kind": "error", "identity": identity, "repoRoot": repo_root, "routeFile": route_file,
                "reason": "%s in %s" % (err, route_file)}
    if identity == "agent-infra" and parsed["unknown"]:
        return {"kind": "error", "identity": identity, "repoRoot": repo_root, "routeFile": route_file,
                "reason": "forbidden key(s) %s in %s — .tortoise.json may only declare org, write_graph and read_graphs"
                          % (", ".join(parsed["unknown"]), route_file)}
    if identity == "agent-infra":
        reads = parsed["readGraphs"] if parsed["readGraphsPresent"] else []
        single_read = parsed["readGraphsPresent"] and len(reads) == 1 and reads[0] == _AGENT_INFRA_GRAPH
        if (not parsed["writeGraphPresent"] or parsed["writeGraph"] != _AGENT_INFRA_GRAPH or not single_read):
            return {
                "kind": "error", "identity": identity, "repoRoot": repo_root, "routeFile": route_file,
                "reason": "agent-infra route in %s must pin write_graph and read_graphs to %s (got write_graph=%s, read_graphs=%s) — refusing to route elsewhere"
                          % (route_file, _AGENT_INFRA_GRAPH, json.dumps(parsed["writeGraph"]), json.dumps(parsed["readGraphs"])),
            }
    headers = {}
    if parsed["org"]:
        headers[_HEADER_ORG] = parsed["org"]
    if parsed["writeGraphPresent"]:
        headers[_HEADER_WRITE_GRAPH] = _WRITE_GRAPH_NONE if parsed["writeGraph"] is None else parsed["writeGraph"]
    if parsed["readGraphsPresent"]:
        reads = parsed["readGraphs"]
        if len(reads) == 1 and reads[0] == "*":
            headers[_HEADER_READ_GRAPHS] = "*"
        elif not reads:
            headers[_HEADER_READ_GRAPHS] = _READ_GRAPHS_NONE
        else:
            headers[_HEADER_READ_GRAPHS] = ",".join(dict.fromkeys(reads))
    graph = parsed["writeGraph"] if parsed["writeGraph"] is not None else (
        parsed["readGraphs"][0]
        if parsed["readGraphsPresent"] and len(parsed["readGraphs"]) == 1 and parsed["readGraphs"][0] != "*"
        else None)
    return {
        "kind": "route", "identity": identity, "repoRoot": repo_root, "routeFile": route_file,
        "graph": graph, "writeGraph": parsed["writeGraph"], "writeGraphPresent": parsed["writeGraphPresent"],
        "readOnly": parsed["readOnly"], "readGraphs": parsed["readGraphs"],
        "readGraphsPresent": parsed["readGraphsPresent"], "headers": headers,
        "unknownKeys": parsed["unknown"],
    }


def _trusted_endpoint(url):
    from urllib.parse import urlparse
    try:
        u = urlparse(url)
        host = (u.hostname or "").lower().rstrip(".")
        port = u.port  # may raise ValueError on a malformed/out-of-range port
        scheme = u.scheme
        path = u.path
    except ValueError:
        return False
    if scheme == "https" and host == "api.premiselabs.co" and port in (None, 443):
        return path.rstrip("/") in ("/mcp", "")
    if scheme in ("http", "https"):
        return host in ("127.0.0.1", "localhost", "::1", "[::1]")
    return False


def _configure_route():
    global ROUTE, HDRS, KEY
    ROUTE = _load_route(os.getcwd())
    if ROUTE["kind"] == "error":
        sys.stderr.write("GRAPH-UNROUTED: %s\n" % ROUTE["reason"])
        sys.exit(3)
    if ROUTE["kind"] == "route":
        scoped = (os.environ.get("TORTOISE_AGENT_INFRA_API_KEY") or "").strip()
        if ROUTE["identity"] == "agent-infra" and scoped:
            if not _trusted_endpoint(EP):
                sys.stderr.write("GRAPH-UNROUTED: refusing to send TORTOISE_AGENT_INFRA_API_KEY to untrusted endpoint %s\n" % EP)
                sys.exit(3)
            KEY = scoped
        if not KEY:
            hint = "TORTOISE_AGENT_INFRA_API_KEY (Agent Infra graph-bound key) or " if ROUTE["identity"] == "agent-infra" else ""
            sys.stderr.write("GRAPH-UNREACHABLE(NO-KEY): %sTORTOISE_MCP_API_KEY / TORTOISE_API_KEY is not set.\n" % hint)
            sys.stderr.write("  Do NOT silently fall back to another graph.\n")
            sys.exit(3)
        HDRS = {
            "Authorization": "Bearer " + KEY,
            "Content-Type": "application/json",
            "Accept": "application/json, text/event-stream",
        }
        HDRS.update(ROUTE.get("headers") or {})
    else:
        if not KEY:
            sys.stderr.write("GRAPH-UNREACHABLE(NO-KEY): no hosted graph key is in this process's environment.\n")
            sys.exit(3)


def _effective_tool_name(name, args):
    # Mirrors Tortoise mcp_bridge._inject_graph_argument: v2 dispatchers wrap
    # deferred tools in {name, arguments}; unwrap before excluded/tier checks.
    if name in ("tortoise_read_tool", "tortoise_write_tool", "tortoise_admin_tool") \
            and isinstance(args, dict) and isinstance(args.get("name"), str):
        return args["name"]
    return name


def _route_graph_for_tool(name, args=None):
    """The project graph to inject for one tool call, respecting read/write tier.

    Mirrors extensions/shared/tortoise-route.mjs graphForToolCall / Tortoise
    project_routing.graph_for_tool_call. Returns (graph_or_None, error_or_None);
    a routed call with no usable target for its tier is refused BEFORE dispatch.
    """
    if ROUTE.get("kind") != "route":
        return None, None
    effective = _effective_tool_name(name, args)
    if not effective or effective in _GRAPH_ARGUMENT_EXCLUDED:
        return None, None
    if name in _GRAPH_WRITE_TOOL_NAMES:
        if ROUTE.get("writeGraphPresent") and ROUTE.get("writeGraph") is not None:
            return ROUTE["writeGraph"], None
        return None, ("write tool %s has no writable target in %s (write_graph is absent or "
                      "read-only) — refusing to dispatch" % (name, ROUTE.get("routeFile") or ".tortoise.json"))
    reads = ROUTE.get("readGraphs") or []
    if ROUTE.get("readGraphsPresent") and len(reads) == 1 and reads[0] != "*":
        return reads[0], None
    if ROUTE.get("readGraphsPresent") and len(reads) == 1 and reads[0] == "*":
        return None, None  # explicit all-graphs read needs no explicit graph argument
    return None, ("read tool %s has no single read target in %s (read_graphs is absent or "
                  "ambiguous) — refusing to dispatch" % (name, ROUTE.get("routeFile") or ".tortoise.json"))


def _v2_tool_call(name, args):
    """Translate the legacy wrapper verbs to the hosted MCP v2 surface.

    The live endpoint advertises 8 v2 tools; the scoped CLI path uses them with
    the explicit repo graph for the call's read/write TIER. The UNSCOPED path
    keeps its byte-compatible legacy requests for existing consumer fixtures.
    """
    args = dict(args or {})
    effective = _effective_tool_name(name, args)
    if effective in _GRAPH_ARGUMENT_EXCLUDED:
        # Workspace-surface excluded tool: keep the call as-is (no graph argument).
        return name, args
    graph, route_err = _route_graph_for_tool(name, args)
    if route_err:
        sys.stderr.write("GRAPH-UNROUTED: %s\n" % route_err)
        sys.exit(3)
    if "graph" in args and args.get("graph") not in (None, graph):
        sys.stderr.write("GRAPH-ROUTE-CONFLICT: arguments target %r but the repo route pins %r\n"
                         % (args.get("graph"), graph))
        sys.exit(4)
    if name == "tortoise_graph_overview":
        section = args.get("section")
        if section == "health":
            # v2 graph_overview accepts summary|graphs|taxonomy|choices|structure_check
            # only (#5127 review); check_connection is the v2 credential/graph probe.
            out = {"name": "check_connection", "arguments": {}}
        elif section == "pointkinds":
            # v2 graph_overview has no pointkinds section; summary carries the
            # folded pointkinds counts (closest valid v2 stats signal).
            out = {"name": "graph_overview", "arguments": {"section": "summary"}}
        else:
            out = {"name": "graph_overview", "arguments": args}
        if graph is not None:
            out["graph"] = graph
        return "tortoise_read_tool", out
    if name == "tortoise_search_knowledge":
        out = dict(args)
        if graph is not None:
            out["graph"] = graph
        return "tortoise_search", out
    if name == "tortoise_get_entity":
        out = {"id_or_url": args.get("id", "")}
        if graph is not None:
            out["graph"] = graph
        return "tortoise_get", out
    if name == "tortoise_create_entity":
        if "graph" in args and args.get("graph") is not None and args["graph"] != graph:
            sys.stderr.write("GRAPH-ROUTE-CONFLICT: nested graph %r conflicts with repo route %r\n"
                             % (args["graph"], graph))
            sys.exit(4)
        out = {"name": "create_entity", "arguments": args}
        if graph is not None:
            out["graph"] = graph
        return "tortoise_admin_tool", out
    if name == "tortoise_link_entities":
        out = {"name": "link_entities", "arguments": args}
        if graph is not None:
            out["graph"] = graph
        return "tortoise_write_tool", out
    out = dict(args)
    if graph is not None:
        out["graph"] = graph
    return name, out

# The retirement notice a retired-but-still-answering tool appends to its payload (#3883).
# Matched at a LINE start (the notice arrives as its own text content block, joined by `\n`), never as
# a bare substring: a point whose CONTENT mentions retirement must not make a healthy read fail.
RETIRED = re.compile(r"(?m)^RETIRED TOOL:.*$")

# An SSE data line: `data:` at column 0, an optional single space, then the payload.
# RFC 9110 allows no space after the colon, so `startswith("data: ")` dropped legal frames.
SSE_DATA = re.compile(r"^data:[ \t]?")

# ⛔ THE PREDICATES THE LINK DOOR CAN ACTUALLY WRITE FOR A DECISION.
# `tortoise_link_entities`' plain-edge arm routes to the server's `create_edge`, which validates
# `relation` against `tortoise/projection/edges.py`'s `_VALID_EDGE_PREDICATES` (measured at HEAD,
# 2026-12-10, `#4406`; re-measure it if this set ever refuses something the server accepts).
# THE SET IS A COPY OF THE WRITER'S VOCABULARY, SO IT MUST ALSO HONOUR THE WRITER'S REFUSALS — the
# vocabulary and the writer are two layers, and this list is only as good as the narrower one. Three
# members of the ontology's vocabulary are NOT writable through that arm:
#   * `aboutPoint` — a valid §3.2 rel, but it lives ONLY in `create_about_edge`'s
#     `_VALID_ABOUT_EDGE_PREDICATES`, so `create_edge` raises `Unknown predicate: aboutPoint`;
#   * `wasDerivedFrom` — it IS in `_VALID_EDGE_PREDICATES`, so `create_edge` would ACCEPT it; but
#     `sdk.link_entities` ROUTES IT AWAY one level up to `create_derivation`, which stores the pair
#     INVERTED (`(dst)-[:wasDerivedFrom]->(src)`). Letting it through records the opposite of what the
#     caller stated, so it is excluded here — and `relation_write._ROUTED_AWAY` excludes it from the
#     narrative planner for the same reason. (The refusal message used to say the plain-edge SET
#     excluded it, which is false; review cycle 7. The reason, not the vocabulary, is the exclusion.)
#   * `hasMember` — it IS in `_VALID_EDGE_PREDICATES`, but `sdk._create_edge` refuses it BY NAME and
#     unconditionally (`#15195`: a bare `hasMember` edge carries no set record, so membership has ONE
#     writer, `tortoise_choices(operation="add", …)`). Being in the vocabulary is therefore not
#     enough, which is the trap this list fell into: it accepted `hasMember`, so the pre-write check
#     passed, the `:Event` was created, and the link was refused AFTERWARDS — the orphan the
#     allow-list exists to prevent, one predicate over (review cycle 3).
#   * `access` — the FOURTH, found the same way one round later (review cycle 9), same orphan. It IS in
#     `_VALID_EDGE_PREDICATES`, but `pack_registry.bare_edge_refusal` refuses it for every door with no
#     qualifier parameter ("'access' carries a QUALIFIER and this door has no qualifier parameter, so
#     it must not write it bare") and `sdk.link_entities` raises that refusal before any writer runs.
#     A qualified `access` lands on the RELATION RECORD (the extraction/narrative channel), which
#     validates the qualifier and writes through the private `_create_edge` — never through this verb.
#     `realises`/`serves` are FINE here: they name their relation completely and take no qualifier
#     (`RELATION_QUALIFIER_REQUIRED` is `{"access"}` alone, so do not drop them too).
# ⛔ WHAT THIS CHECK CANNOT PROMISE, STATED RATHER THAN IMPLIED. A re-analyse of the writer's set
# closes the refusals made on the PREDICATE. A refusal made on the TARGET's KIND cannot be
# pre-checked here: `create_edge` also raises when an `aboutDocument` target is not a
# document-bearing `:Source` (`projection/edges.py`, `about_document_target_reason` — D10 B1/#5206),
# and this client does not know a target's label without a read it cannot afford pre-write. So the
# guarantee is "a predicate the writer refuses OUTRIGHT is refused before the write", never "no
# post-create refusal can happen"; the `_link_and_print` guard below is what makes the remaining case
# LOUD instead of silent.
# ⛔ AND IT MAKES NO CLAIM ABOUT ENDPOINT **KINDS** — STATING THAT BOUNDARY IS THE FIX, NOT ONE MORE
# NAME IN THE SET (review cycle 17). This set answers two questions and only two: can `link_entities`
# write this predicate AT ALL, and which way round does the ontology DECLARE it (the `To = Event`
# family below, and the `references` refusal). It is not a claim that the pair written is a §3 pair
# for the decision's KIND. A decision is an `:Event` (§4.5), so a member whose declared `From` is a
# Point/Subject/Object — `aboutAction` (`ONTOLOGY.md` :179 `Point → Point (legacy)`), `memberOf`
# (`:222` `Subject → Subject`), `hasPart` (`Object → Object`), `holdsRole`/`reportsTo` — writes a pair
# no §3 row declares, at exit 0. That is a residual of the GRAPH, not a policy this argv verb should
# invent: the same §3.2 row concedes aboutAction's "endpoints are whatever the resolver finds", and
# §3.6 records the identical boundary for `ownedBy` as an ACCEPTED RESIDUAL — "no code validates
# endpoint kinds by semantics … carried per declaration and REPORTED, not enforced" (and
# `pack_registry.effective_direction` is that reporting channel). So: a caller that needs kind
# conformance reads §3; a caller that needs the DECLARED direction honoured does not get it inverted
# here. Do not close this by refusing the kind-mismatch members one per cycle — that is a false block
# on a question the ontology deliberately leaves to the resolver.
# ⛔ WHY THIS IS AN ALLOW-LIST AND NOT A DENY-LIST. Without it, `decision --pred <unwritable>` writes
# the `:Event` and only THEN discovers the link cannot land: the verb exits 4 with an ORPHAN decision
# standing on the timeline — a refusal that already wrote, which is the exact failure the pre-write
# `--pred` check exists to prevent. A predicate this set does not know is REFUSED (exit 2) and the
# caller is told the two ways forward; a legitimately newer server predicate is then a loud false
# block to re-measure, never a silently orphaned Event. `selectedIn`/`consideredIn` are members.
# ⛔ AND `references` IS DELIBERATELY NOT A MEMBER (review cycle 12). §3.4 rules it `Source → Event`,
# so for a decision the SOURCE is the operand and the decision is the target — the opposite of what
# this verb writes (it always builds the edge from the operand). It is refused by name, with the
# from-the-source-side call as the remedy, rather than inverted.
_DECISION_LINK_PREDICATES = frozenset({
    "performs", "produces", "uses", "authoredBy", "ownedBy", "managedBy",
    "holdsRole", "memberOf", "reportsTo",
    "participatesIn", "hasPart", "related", "dependsOn",
    "consideredIn", "selectedIn",
    "aboutSubject", "aboutObject", "aboutEvent", "aboutDocument",
    "aboutSource", "aboutAction",
    "realises", "serves",
})

# ⛔ PREDICATES WHOSE TARGET IS THE DECISION EVENT — written `(--to operand) -> (decision)`.
# Two different families land here for two different reasons, and the generic source→target branch
# below would write BOTH of them backwards:
#   * `selectedIn`/`consideredIn` — §3.9's decision pair, plain edges with no properties:
#     `(option)-[:selectedIn]->(decision)`. The `--to` operand is the OPTION it chose (or weighed),
#     so the OPERAND is the source and the decision just written is the target.
#   * `performs`/`participatesIn` — §3.5/§3.6 rule `Subject -> Event` (`ONTOLOGY.md` :208 `performs`,
#     :221 `participatesIn`, and :120's worked example `(:Subject)-[performs]->(:Event)`). A decision
#     IS an `:Event` (§4.5), so the rule applies unchanged: `decision --pred performs --to <subject>`
#     means `(subject)-[:performs]->(decision)`. Left in the generic branch it wrote
#     `(decision)-[:performs]->(subject)` at exit 0 — the pair INVERTED, and since the plain mint
#     carries no property, pair order IS the fact (review cycle 10).
_DECISION_AS_TARGET = frozenset({
    "selectedIn", "consideredIn",   # §3.9 — the decision pair: option → decision
    "performs", "participatesIn",   # §3.5/§3.6 — Subject → Event, and a decision is an Event
    "aboutEvent",                   # §3.2 — `Point → Event`, and "Event is a target only", so the
                                    #            operand (a Point) describes the decision
})


def _unwritable_predicate_reason(pred):
    """WHY this predicate cannot be written by `link_entities` for a decision — accurately.

    Measured at tortoise HEAD (2026-12-10, #4406 review cycle 7). The members a caller is most
    likely to reach for fail for DIFFERENT reasons, and one sentence covering them was wrong about
    both: it said the plain-edge set "excludes e.g. `aboutPoint` and `wasDerivedFrom`".
      * `aboutPoint` — §3.2 vocabulary, but it lives ONLY on the about-edge writer
        (`create_about_edge`'s `_VALID_ABOUT_EDGE_PREDICATES`), so `create_edge` answers `Unknown
        predicate: aboutPoint`. THE REAL REMEDY is the EVENT's OWN PROP: the event write path wires
        `about*` edges from `props` ("Event entities wire about* edges from aboutSubject/aboutObject/
        aboutPoint/aboutDocument props" — `mcp_server.tortoise_create_entity`). This verb has no prop
        passthrough, so the remedy is the create door itself, not `tortoise_link_entities`.
      * `wasDerivedFrom` — the opposite mistake: it IS in `_VALID_EDGE_PREDICATES`. `link_entities`
        routes it to `create_derivation`, which stores the pair INVERTED.
      * `references` — a DIRECTION refusal, not a vocabulary one: §3.4 rules it `Source → Event`, so
        a decision can only be its TARGET, and this verb builds every edge from the operand.
    An unknown predicate gets "" — the caller is told to pick from the list, which is the truth for it.
    """
    if pred == "aboutPoint":
        return (
            " `aboutPoint` is §3.2 vocabulary that only the ABOUT-edge writer accepts "
            "(`create_about_edge`; `create_edge` answers `Unknown predicate`), and its real remedy "
            "is the event's own prop: "
            "`tortoise_create_entity(type=\"event\", props={\"eventKind\": \"decision\", "
            "\"aboutPoint\": <point-id>})` — the event write path wires the about* edge from that "
            "prop, which this verb does not pass through."
        )
    if pred == "wasDerivedFrom":
        return (
            " `wasDerivedFrom` IS in the plain-edge vocabulary, but `link_entities` ROUTES it to the "
            "derivation writer (`create_derivation`), which stores the pair INVERTED — so it is "
            "excluded here to keep the direction the caller stated, and `tortoise_link_entities` is "
            "where to write it if that inversion is what you want."
        )
    if pred == "references":
        return (
            " `references` is §3.4 provenance and runs **Source → Event** (`ONTOLOGY.md` :198 "
            "`references | Source → Event/Object/Source`): only a SOURCE references, and a decision IS "
            "an `:Event` (§4.5) — so this verb, which writes the OPERAND as the edge's source, would "
            "store `(decision)-[:references]->(operand)`, a shape §3.4 never declares (review cycle 12). "
            "The direction is not the fix: an `Object` operand is just as undeclared, and the "
            "provenance writer also anchors the edge on the Source's `contentHash`/`sourceVersion`, "
            "which a plain edge does not. Write it from the SOURCE side, on the ANCHORED arm — "
            "`tortoise_link_entities(relation=\"references\", from_id=<source-url>, "
            "to_id=<decision-event-id>, entity_label=\"Event\")`, the only arm that mints the "
            "`sourceVersion` anchor; the bare call without `entity_label` writes the edge `with no "
            "sourceVersion anchor and nothing will add one later` (sdk.link_entities)."
        )
    return ""


def call(method, params, timeout=30):
    global _id
    _id += 1
    body = json.dumps({"jsonrpc": "2.0", "id": _id, "method": method, "params": params}).encode()
    req = urllib.request.Request(EP, data=body, headers=HDRS)
    try:
        with urllib.request.urlopen(req, timeout=timeout) as f:
            raw = f.read().decode("utf-8", "replace")
    except urllib.error.HTTPError as e:
        detail = e.read().decode("utf-8", "replace")[:400]
        sys.stderr.write("GRAPH-UNREACHABLE(HTTP %s): %s\n" % (e.code, detail))
        sys.exit(3)
    except Exception as e:  # noqa: BLE001 - any transport failure is the same verdict
        sys.stderr.write("GRAPH-UNREACHABLE(%s): %s\n" % (type(e).__name__, str(e)[:300]))
        sys.exit(3)
    # streamable-http answers as SSE frames; take the frame for THIS call.
    # Detection is by LINE PREFIX, never by the substring `"data: "`: `"metadata: "`
    # contains it, so a substring test rejected valid JSON replies as unparseable.
    payload = raw
    sse_lines = [ln for ln in raw.splitlines() if SSE_DATA.match(ln)]
    if sse_lines:
        frames = []
        for ln in sse_lines:
            try:
                frames.append(json.loads(SSE_DATA.sub("", ln, count=1)))
            except Exception:  # noqa: BLE001 - a non-JSON frame cannot be the reply
                continue
        # The reply is the frame whose id matches the request; a notification
        # (progress/log) can arrive LAST and carries no result, so "the last
        # data: line" would silently answer this call with somebody else's frame.
        match = [f for f in frames if isinstance(f, dict) and f.get("id") == _id]
        if match:
            return match[-1]
        if not frames:
            sys.stderr.write("GRAPH-BAD-RESPONSE: %s\n" % raw[:400])
            sys.exit(4)
        payload = json.dumps(frames[-1])
    try:
        return json.loads(payload)
    except Exception:
        sys.stderr.write("GRAPH-BAD-RESPONSE: %s\n" % raw[:400])
        sys.exit(4)


# ⛔ A FINDING'S `--pred` IS A MEANING — AND THE CLIENT SHOULD NOT DECIDE WHAT MECHANISM IT RIDES
# (#9963, and review cycle 6's shape change). The wire used to carry a mechanism the CLIENT derived
# from a table of its own, so the mechanism was a second copy of server state: if the server's table
# moved, the client kept asserting the old polarity, and `sdk._create_operator` WARNS AND PROCEEDS
# (warn-not-block, #1934) — in the server's own words an IMPL wire carrying a NAND meaning "RAISES
# the target's confidence where the meaning says it must LOWER it". So the client now sends the
# MEANING as `relation` and lets the door do what its own comment says it does: `relation` folded
# into `SEMANTICS_MECHANISMS` (`tortoise/mcp_server.py`, the operator arm) sets `op_type` and
# `semantics` itself. Polarity becomes impossible to invert client-side, and the duplicated table
# is GONE rather than kept in sync by hand. What is left is one job the client must still own: a
# CLOSED vocabulary, because a spelling the door cannot fold would otherwise reach `_create_operator`
# as an `op_type` and be refused AFTER this client had already created the node. An unplaceable
# meaning is a loud refusal before the write, never a guess (#9963's original defect was a two-word
# blacklist that wrote `opposes` — a documented alias — as SUPPORT at exit 0).
# ⛔ WHAT THE CLIENT MUST STILL OWN: THE CLOSED VOCABULARY — AND IT MUST BE THE WHOLE TABLE
# (review cycle 7, P1). A spelling the door cannot fold reaches `_create_operator` as an `op_type`
# and is refused AFTER this client had already created the node — the orphan the pre-write check
# exists to prevent — so the spellings must be enumerated here. That enumeration is a COPY of the
# door's own foldable set, re-measured at tortoise HEAD 2026-12-10 (#4406):
#
#   pack_registry.SEMANTICS_MECHANISMS (9 rows)
#     addresses causes dependsOn hasPart produces supports mutuallySupportive refutes mutuallyExclusive
#
# It held only the five epistemic spellings, so `--pred causes` / `hasPart` / `dependsOn` /
# `addresses` / `produces` — every one of which the door folds, and every one of which THIS SCRIPT
# LANDED on main (as `relation:"IMPL"` + `semantics:<pred>`) — were REFUSED at exit 2 with the false
# reason "the mechanism cannot be derived from it". A narrowed vocabulary is a regression, not a
# tightening: the copy must be the table, or it silently re-refuses capability the verb had.
#
# ⛔ AND THE REFUSAL IS ONLY FOR THE MEANINGS §8 GIVES **NO** MECHANISM. Four `SEMANTICS_VALUES` are
# STRUCTURAL — §8 gives them `-` (no confidence transfer), so `SEMANTICS_MECHANISMS` has no row and no
# IMPL/NAND operator can carry them. A structural edge is not a finding, and the verb says so instead
# of guessing a polarity: `tortoise_link_entities` writes it as a plain edge.
_FOLDABLE_MEANINGS = frozenset({
    "addresses", "causes", "dependsOn", "hasPart", "produces",
    "supports", "mutuallySupportive", "refutes", "mutuallyExclusive",
})
# ⛔ THE BELIEF SET IS A SECOND, SMALLER VOCABULARY, AND THAT IS NOT THE DRIFT IT LOOKS LIKE.
# `_FOLDABLE_MEANINGS` answers "can the door fold this meaning?" — the pre-write guard for the
# OPERATOR write. This answers a different question: "is this a belief-polarity predicate, i.e. one a
# REASON may never hang off a decision?" (ONTOLOGY §3.1/§3.9, tortoise#15147 §4). They are not the
# same set and must not be collapsed: `produces`/`hasPart`/`dependsOn` fold fine (they are §8 meanings
# with a mechanism row AND legitimate decision predicates — `decision --pred produces` writes
# decision -> output), so folding the two questions into one tuple would REFUSE a legal structural
# edge (measured: it did, review cycle 7). What is forbidden is the four §3.1 confidence operators.
_BELIEF_PREDICATES = frozenset({"supports", "refutes", "mutuallySupportive", "mutuallyExclusive"})
# ⛔ AND THE REFUSAL IS ONLY FOR THE MEANINGS §8 GIVES **NO** MECHANISM — ALL SEVEN OF THEM (review
# cycle 8). This listed four, and `SEMANTICS_VALUES - SEMANTICS_MECHANISMS` is seven: `realises`,
# `serves` and `access` (#15642, the provisioning/use half) are STRUCTURAL for the same reason and are
# absent from the mechanism map for the same reason ("All three are STRUCTURAL — they say what the
# connection IS, not which way belief moves — so none appears in `SEMANTICS_MECHANISMS`"), and the
# plain-edge writer is their ONLY write path (`projection/edges.py`: "All three are STRUCTURAL and
# mechanism-free … so the plain-edge writer is their ONLY write path"). Listed in four, they fell to
# the GENERIC refusal and were told they were not a meaning the door can fold — a structural relation
# mis-classified, and steered onto a belief edge instead of the plain one.
# The list is MEASURED, not remembered: it is `SEMANTICS_VALUES - SEMANTICS_MECHANISMS` at HEAD.
_NO_MECHANISM_MEANINGS = frozenset({
    "related", "transacts", "ownedBy", "managedBy",
    "realises", "serves", "access",
})
# ⛔ `opposes` MUST BE CANONICALISED HERE. `SEMANTICS_TRANSITION` maps it to `mutuallyExclusive`, but
# the door folds only `SEMANTICS_MECHANISMS`' own keys — so `opposes` sent verbatim passes through as
# an `op_type` and is refused after the write. The alias is the one spelling the client must translate;
# `holds`/`funds` are here for the same reason but their canonical meanings are structural, so they
# end in the accurate refusal rather than in a write.
_MEANING_ALIASES = {
    "opposes": "mutuallyExclusive",   # `SEMANTICS_TRANSITION`
    "holds": "ownedBy",               # `SEMANTICS_TRANSITION`
    "funds": "transacts",             # `SEMANTICS_TRANSITION`
}


def _evidence_meaning(pred):
    """`--pred` → (meaning to send as `relation`, "") or (None, a LOUD pre-write refusal).

    Never guesses: an unplaceable spelling would otherwise be created-then-refused, and a guessed
    IMPL for a contradiction writes SUPPORT where the meaning says the target's confidence must LOWER
    (`sdk._create_operator` states that consequence verbatim, warn-not-block, #1934).
    """
    meaning = _MEANING_ALIASES.get(pred, pred)
    if meaning in _FOLDABLE_MEANINGS:
        return meaning, ""
    spelled = (" (a retired spelling of %r)" % meaning) if meaning != pred else ""
    if meaning in _NO_MECHANISM_MEANINGS:
        # ⛔ `access` IS NOT WRITABLE BY THE REMEDY THE OTHER SIX GET (review cycle 16). Every generic
        # edge door refuses a bare `access` — `pack_registry.bare_edge_refusal` states it carries a
        # QUALIFIER and these doors have no qualifier parameter — so `tortoise_link_entities`, the
        # remedy this branch prescribes for a structural meaning, cannot perform it. Its only write
        # path is the RELATION RECORD, which validates the qualifier. Prescribing the generic door for
        # it would be the unperformable-remedy class the SDK's own refusals warn against, and this
        # file's ALLOW-LIST header already states the same fact one section up.
        # ⛔ AND `transacts` IS NOT WRITABLE BY THAT REMEDY EITHER (review cycle 20, P1). The sentence
        # the other six members get prescribes the plain-edge door — but `transacts` is not in
        # `_VALID_EDGE_PREDICATES` at all (`projection/edges.py:730-758`), so `create_edge` answers
        # `Unknown predicate: transacts` and `sdk.link_entities` reaches that writer as its terminal
        # arm. It is a §8 MEANING with direction `-` and no §3 predicate row, so NO generic door writes
        # it. Prescribing one sends the caller into a second refusal with nowhere to go — the same
        # unperformable-remedy class `access` was fixed for, one member over.
        remedy = (
            "It carries a QUALIFIER, which no generic edge door accepts (`bare_edge_refusal`), so "
            "`tortoise_link_entities` cannot write it bare either: it belongs on the RELATION RECORD "
            "(the extraction/narrative channel that validates the qualifier)."
            if meaning == "access" else
            "No generic edge door writes it at all: `transacts` is absent from the writer's own "
            "predicate set (`projection/edges.py` `_VALID_EDGE_PREDICATES`), so "
            "`tortoise_link_entities` answers `Unknown predicate` — record the transaction on the "
            "RELATION RECORD channel (the qualifier-bearing writer), not as a finding edge."
            if meaning == "transacts" else
            "A structural edge is not a finding: write it with `tortoise_link_entities` (a plain edge)."
        )
        return None, (
            "REFUSED(EVIDENCE-PRED): %r%s is STRUCTURAL — ONTOLOGY §8 gives it NO mechanism (`-`), so "
            "no IMPL/NAND operator can carry it and this verb cannot place it. Nothing was written. "
            "%s Or use one of: %s.\n"
            % (pred, spelled, remedy, ", ".join(sorted(_FOLDABLE_MEANINGS)))
        )
    return None, (
        "REFUSED(EVIDENCE-PRED): %r is not a meaning the link door can fold, so the mechanism "
        "(IMPL/NAND) it would ride cannot be derived from it (ONTOLOGY §3.1/§8) and the door would "
        "refuse it AFTER the point existed. Nothing was written. Use one of: %s.\n"
        % (pred, ", ".join(sorted(_FOLDABLE_MEANINGS | {"opposes"})))
    )


def tool(name, args=None, allow_empty=True, empty_hint=""):
    if ROUTE.get("kind") == "route":
        name, args = _v2_tool_call(name, args)
    r = call("tools/call", {"name": name, "arguments": args or {}})
    if "error" in r:
        sys.stderr.write("GRAPH-TOOL-ERROR(%s): %s\n" % (name, json.dumps(r["error"])[:400]))
        sys.exit(4)
    # ⛔ A 2xx that carries no `result` is NOT a success. "An empty answer read as a
    # fine graph" is the exact failure this primitive exists to prevent: a write that
    # never landed and a read of nothing both look identical to exit 0.
    if not isinstance(r.get("result"), dict):
        sys.stderr.write("GRAPH-EMPTY-RESULT(%s): HTTP 2xx with no result field: %s\n"
                         % (name, json.dumps(r)[:300]))
        sys.exit(4)
    res = r["result"]
    out = []
    for c in res.get("content", []) or []:
        if c.get("type") == "text":
            out.append(c.get("text", ""))
    text = "\n".join(out)
    if res.get("isError"):
        sys.stderr.write("GRAPH-TOOL-ERROR(%s): %s\n" % (name, text[:400]))
        sys.exit(4)
    if not text.strip():
        sys.stderr.write("GRAPH-EMPTY-RESULT(%s): the tool returned no text — never read as OK\n" % name)
        sys.exit(4)
    # ⛔ A RETIRED TOOL IS NOT A RESULT. The server keeps answering a retired tool AND appends a
    # `RETIRED TOOL: …` notice as a SECOND text content block, which the join above folds into the
    # payload — so `get`/`health`/`stats` printed their JSON *plus* a paragraph, and the documented
    # contract ("prints the tool result as JSON on stdout") silently stopped holding while every exit
    # code stayed 0 (#3883 retired `tortoise_get_point`, `tortoise_health` and
    # `tortoise_list_pointkinds` after the verbs below were written). ⛔ AND #3883 KEPT GOING: it also
    # retired `tortoise_overview`, the handler those first three were pointed AT, so the replacement
    # can itself be retired out from under this file. `tortoise_graph_overview(section=…)` is the
    # currently advertised orientation handler; verify with `tools/list`, never with this comment.
    # Failing CLOSED here, rather than
    # stripping the notice, is deliberate: stripping would hide the NEXT retirement behind a clean
    # exit 0, which is the failure this whole file exists to prevent. The verbs below call the
    # ADVERTISED handlers; this arm is what makes a future retirement loud instead of corrupt.
    if RETIRED.search(text):
        sys.stderr.write(
            "GRAPH-RETIRED-TOOL(%s): the server reports this tool as RETIRED and mixes the notice into "
            "the payload, so its answer is not the tool's result. Call the advertised handler instead "
            "(`tortoise_graph_overview`, `tortoise_get_entity`, `tools/list`). Refusing to print it.\n" % name
        )
        sys.stderr.write("  server notice: %s\n" % RETIRED.search(text).group(0)[:300])
        sys.exit(4)
    # ⛔ AN EMPTY OBJECT IS NOT AN ANSWER EITHER. The server's not-found convention is `{}` with
    # `isError: false` (measured on `tortoise_get_point` and `tortoise_get_entity`), so a mistyped id
    # printed `{}` and exited 0 — a lane asking "did the point land?" got a green from a call that
    # found nothing. `allow_empty=False` is set by the read-one-entity verb; a LIST verb may legally
    # answer `[]`, so this cannot be a blanket rule.
    if not allow_empty:
        try:
            parsed = json.loads(text)
        except ValueError:
            parsed = None
        if parsed in ({}, []):
            sys.stderr.write(
                "GRAPH-EMPTY-RESULT(%s): the tool answered %s — nothing matched. Never read as OK%s\n"
                % (name, text.strip()[:40], (" " + empty_hint) if empty_hint else "")
            )
            sys.exit(4)
        # ⛔ `residency: "not-hot"` IS THE SAME FALSE PASS, ONE FIELD OVER (#13093). With the record
        # leg armed, the entity door answers a cold cache with this verdict instead of an entity — the
        # server's OWN statement that nobody who could see the node was consulted. It is a dict, so the
        # `{}` arm above walked past it, and a mistyped id would print "not-hot" as the node at exit 0.
        if isinstance(parsed, dict) and parsed.get("residency") == "not-hot":
            sys.stderr.write(
                "GRAPH-EMPTY-RESULT(%s): the tool answered residency=\"not-hot\" — the record leg was not "
                "consulted, so this is not an answer about the node. Never read as OK\n" % name
            )
            sys.exit(4)
    return text


def main(argv):
    _configure_route()
    if not argv:
        sys.stderr.write(__doc__ or "usage: tortoise-graph.sh <verb> …\n")
        return 2
    verb, rest = argv[0], argv[1:]

    if verb == "closure-read":
        waived_entities = set()
        while rest and rest[0] in {"--waive-workitem-entity", "--waive-goal-entity"}:
            waived_entities.add(rest[0].removeprefix("--waive-").removesuffix("-entity"))
            rest = rest[1:]
        if len(rest) not in (2, 3):
            sys.stderr.write("usage: tortoise-graph.sh closure-read [--waive-workitem-entity] "
                             "[--waive-goal-entity] <workitem> <goal> [<graph>]\n")
            return 2
        graph = {"graph": rest[2]} if len(rest) == 3 else {}
        result = {}
        for role, node_id in zip(("workitem", "goal"), rest[:2]):
            try:
                entity = json.loads(tool("tortoise_get", {"id_or_url": node_id, **graph},
                                         allow_empty=False))
            except (SystemExit, ValueError) as exc:
                if role not in waived_entities or (isinstance(exc, SystemExit) and exc.code != 4):
                    raise
                entity = None
            if isinstance(entity, dict) and isinstance(entity.get("node"), dict):
                entity = entity["node"]
            expected_kind = {"workitem": "core:WorkItem", "goal": "core:goal"}[role]
            if (entity is not None or role not in waived_entities) and (
                not isinstance(entity, dict) or not entity.get("id")
                or entity.get("objectKind") != expected_kind
            ):
                sys.stderr.write(f"Closure graph UNVERIFIED: missing unique {role} identity\n")
                return 4
            resolved = entity["id"] if entity is not None else node_id
            walk = json.loads(tool("tortoise_explore",
                                   {"node_id_or_query": resolved, "hops": 2,
                                    "include_content": False, **graph}, allow_empty=False))
            if (not isinstance(walk, dict) or not isinstance(walk.get("entity"), dict)
                    or walk["entity"].get("id") != resolved
                    or not isinstance(walk.get("connected"), dict) or not walk["connected"]
                    or walk.get("degraded") or walk.get("truncated")):
                sys.stderr.write(f"Closure graph UNVERIFIED: incomplete {role} walk\n")
                return 4
            result[role] = {"entity": entity, "walk": walk}
        print(json.dumps(result))
        return 0

    if verb == "health":
        # ⛔ `tortoise_health` is RETIRED (#3883): it still answers, but is no longer advertised and
        # appends a retirement notice to its payload. `tortoise_graph_overview(section="health")` is
        # the advertised handler and returns the SAME object (measured live at a 31248-point graph
        # size — `tools/list` advertises `tortoise_graph_overview` and NOT `tortoise_overview`, which
        # #3883 also retired; calling the retired name made this verb exit 4 on every box).
        print(tool("tortoise_graph_overview", {"section": "health"}))
        return 0

    if verb == "search":
        parsed = _text_and_type(rest)
        if parsed is None:
            return 2
        q, etype = parsed
        if not q:
            sys.stderr.write("usage: tortoise-graph.sh search <text> [--type T]\n")
            return 2
        # ⛔ `tortoise_search` is RETIRED (#11609; bridge-table row 88 -> `search_knowledge`). It is
        # the graph mandate's most-used READ verb and it was the one this file never migrated, so
        # every lane following AGENTS.md's "read the graph first" got `GRAPH-RETIRED-TOOL` and
        # silently degraded to "no prior knowledge". `tortoise_search_knowledge` is the advertised
        # single search door; `query` is its parameter name (not `q`, not `text`).
        # ⛔ `entity_type` IS ONLY SENT WHEN ASKED FOR. The served schema defaults it, and a bare
        # `search` must stay byte-compatible with every lane that already parses the unfiltered answer.
        args = {"query": q}
        if etype:
            args["entity_type"] = etype
        print(tool("tortoise_search_knowledge", args))
        return 0

    if verb == "get":
        if not rest:
            sys.stderr.write("usage: tortoise-graph.sh get <point-id> [--type T]\n")
            return 2
        # ⛔ The ADVERTISED handler is `tortoise_get_entity(id, type)` — `tortoise_get_point` is
        # RETIRED (#3883) and mixes its retirement notice into the payload, so this verb printed a
        # point object followed by a paragraph. `id` is the parameter name on both; `point_id` is not
        # a parameter of any tool on the surface (it fails argument validation), which is why this
        # verb was dead before. A `{}` answer means NOT FOUND, not "here is your point".
        # ⛔ `type` DEFAULTS TO `point` AND IS OVERRIDABLE (#4406). It was HARDCODED, so a decision
        # written as an `:Event {eventKind: "decision"}` — the canonical shape — could not be read back
        # by the verb that wrote it: every read answered `{}` (not found) for a node standing right
        # there. A bare `get <id>` keeps the exact {id, type:"point"} payload.
        parsed = _id_and_type(rest)
        if parsed is None:
            # `_id_and_type` already named the malformed part (a flag with no value, an unknown flag,
            # two ids) — a second generic usage line would bury that specific message.
            return 2
        eid, etype, explicit = parsed
        if not eid:
            sys.stderr.write("usage: tortoise-graph.sh get <point-id> [--type T]\n")
            return 2
        print(tool("tortoise_get_entity", {"id": eid, "type": etype}, allow_empty=False,
                   # ⛔ SAY THE REMEDY WHEN THE DEFAULT MAY BE THE REASON (review cycle 6). `type`
                   # defaults to `point`, and the server dispatches `type="point"` to the POINT door —
                   # so `get <eventId>` on a decision this very client just wrote answers `{}` and the
                   # refusal said "nothing matched": a false statement about a node that exists. The
                   # node is not missing, it is an `:Event`, and the caller was never told that the
                   # default had excluded it.
                   empty_hint=("" if explicit else
                               "— NOTE: `--type` was not given, so the default type 'point' was "
                               "asked for. A decision is an `:Event`: retry with `--type event`.")))
        return 0

    if verb == "stats":
        # also retired (#3883); the `pointkinds` section is the advertised equivalent and returns the
        # identical `[{"kind": …, "count": …}, …]` payload.
        print(tool("tortoise_graph_overview", {"section": "pointkinds"}))
        return 0

    if verb in ("evidence", "decision"):
        if not rest:
            sys.stderr.write("usage: tortoise-graph.sh %s '<text>' [--to ID] [--pred P]\n" % verb)
            return 2
        text, to, pred, meaning = None, None, None, None
        i = 0
        while i < len(rest):
            tok = rest[i]
            if tok == "--":
                # ⛔ `--` ENDS THE FLAGS (POSIX). It used to be folded into the claim TEXT, so a
                # caller writing it as prose punctuation got an extra " --" inside a graph record —
                # and a caller who wrote it to mean "no more flags" got a claim, not a terminator.
                # Everything after it is prose, verbatim, dashes included.
                tail = " ".join(rest[i + 1:])
                if tail:
                    text = (text + " " + tail) if text else tail
                break
            if tok in ("--to", "--pred"):
                # A flag with no value must never be folded into the point's CONTENT:
                # that writes a wrong artifact and reports exit 0. An EMPTY value is the
                # same defect from the other side: `--to "$POINT"` with POINT unset is
                # `--to ''`, and truthiness would then silently write NO edge at exit 0.
                if i + 1 >= len(rest):
                    sys.stderr.write("usage: %s needs a value\n" % tok)
                    return 2
                value = rest[i + 1]
                if not value.strip() or value.startswith("-"):
                    sys.stderr.write("usage: %s needs a value (got %r)\n" % (tok, value))
                    return 2
                if tok == "--to":
                    # ⛔ A REPEATED FLAG IS A REFUSAL, NOT A LAST-ONE-WINS (review cycle 16). The
                    # overwrite wrote the SECOND operand at exit 0 and silently dropped the edge the
                    # caller asked for first — the same silent-discard class this loop refuses for
                    # every other spelling (`-to`, `---to`, `--to=`), and the sibling parser already
                    # refuses a second POSITIONAL rather than picking one.
                    if to is not None:
                        sys.stderr.write("usage: %s given twice (got %r and %r)\n" % (tok, to, value))
                        return 2
                    to = value
                else:
                    if pred is not None:
                        sys.stderr.write("usage: %s given twice (got %r and %r)\n" % (tok, pred, value))
                        return 2
                    pred = value
                i += 2
                continue
            if tok.startswith("-"):
                # ⛔ EVERY DASH-LED TOKEN THAT IS NOT AN EXACT FLAG IS A REFUSAL (review cycle 7).
                # The old guard required `--` + an ALNUM, which let three spellings through SILENTLY:
                # `-to` / `---to` were folded into the claim while their edge was never written (exit
                # 0 — a finding reporting itself as linked), and a bare `--` went in as text. That is
                # the cycle-6 defect one character class over, so the rule is now on the DASH, not on
                # the prefix: no spelling of a known flag can become prose by losing or gaining one.
                # `lstrip("-")` also catches `--pred=refutes` (a `=` spelling), which used to be an
                # "unknown flag" and would otherwise be re-folded here.
                name = tok.lstrip("-").split("=", 1)[0]
                if name in ("to", "pred"):
                    sys.stderr.write(
                        "usage: %s: %r is not how --%s is spelled — a doubled or missing dash would "
                        "be folded into the CLAIM while its edge is never written. Write `--%s VALUE`, "
                        "or `--` to end the flags.\n" % (verb, tok, name, name)
                    )
                else:
                    sys.stderr.write(
                        "usage: %s takes '<text>' and the flags --to ID / --pred P (unknown flag %r; "
                        "write `--` to end the flags if it is part of the text)\n" % (verb, tok)
                    )
                return 2
            text = (text + " " + tok) if text else tok
            i += 1
        if not text:
            sys.stderr.write("usage: tortoise-graph.sh %s '<text>' [--to ID]\n" % verb)
            return 2
        if verb == "evidence":
            # ⛔ A finding needs a NUMBER or a SOURCE. Refuse to write a bare opinion.
            if not any(ch.isdigit() for ch in text):
                sys.stderr.write(
                    "REFUSED(NO-NUMBER): a finding needs a NUMBER or a SOURCE "
                    "('tests are slow' is not a finding). Add the measurement or use 'decision'.\n"
                )
                return 2
            # ⛔ AND VALIDATED ONLY WHEN THERE IS A LINK TO WRITE — the rule the decision arm states
            # one branch down, applied to the verb that did not have it (review cycle 17). `--pred`
            # with no `--to` describes no edge: no operator is attempted and nothing is refused
            # "AFTER the point existed", so that refusal was false about the shape it fired on AND
            # it blocked `evidence 'MEASURED: …' --pred related`, a spelling this wrapper's own usage
            # header advertises. Two verbs answering one question differently is the defect this
            # parser has had to re-earn twice; keep the two arms mirrored.
            pred = pred or "supports"
            if to:
                meaning, refusal = _evidence_meaning(pred)
                if refusal:
                    sys.stderr.write(refusal)
                    return 2
        else:
            pred = pred or "selectedIn"
            # ⛔ A REASON NEVER HANGS OFF A DECISION (#15147 §4) — REFUSED BEFORE THE WRITE. The
            # epistemic predicates are the vocabulary of the BELIEF graph (ONTOLOGY §3.1); a decision
            # is decision evidence on the TIMELINE, whose menu/selection are `consideredIn`/`selectedIn`
            # (§3.9). Validating AFTER `tortoise_create_entity` would leave an ORPHAN Event on the
            # timeline for every refused call — a write that could not be linked, reported as exit 2,
            # i.e. a refusal that still mutated the graph. So the check is here, ahead of the write.
            # ⛔ AND ONLY WHEN THERE IS A LINK TO WRITE. `--pred` with no `--to` is inert: there is no
            # edge for it to describe, so refusing it refuses nothing and blocks a decision that names
            # no option at all — while the refusal's own remedy ("record the decision alone by omitting
            # `--to`") is exactly what the caller just did (measured, review cycle 3).
            # ⛔ ONE BELIEF VOCABULARY, NOT TWO. This was a hardcoded four-name tuple while the
            # evidence arm was centralised on its OWN meaning table, which also knows `opposes` —
            # so `opposes` fell through to the ALLOW-LIST refusal instead and was told it "is not a
            # predicate the link door can write", steering the caller to `related` when the real menu
            # was `selectedIn`/`consideredIn` all along (measured, review cycle 5). Membership is now
            # `_BELIEF_PREDICATES`, the one list that answers THIS question — not the foldable-meanings
            # table, which answers a different one and would have refused `produces` (review cycle 7).
            if to and _MEANING_ALIASES.get(pred, pred) in _BELIEF_PREDICATES:
                sys.stderr.write(
                    "REFUSED(DECISION-LINK): %r is an epistemic predicate and a decision is not a belief "
                    "(ONTOLOGY §3.9, #15147 §4). Link an OPTION to the decision instead: "
                    "`--pred selectedIn` (what it chose) or `--pred consideredIn` (what it weighed). "
                    "Nothing was written.\n" % pred
                )
                return 2
            # ⛔ AND A PREDICATE THE LINK DOOR CANNOT WRITE IS REFUSED HERE TOO — BEFORE THE EVENT EXISTS.
            # `aboutPoint` is valid §3.2 vocabulary that `create_edge` does not accept (it lives only on
            # `create_about_edge`), so validating after the write would leave an ORPHAN decision on the
            # timeline at exit 4. See `_DECISION_LINK_PREDICATES` for the measured set and why it is an
            # allow-list.
            if to and pred not in _DECISION_LINK_PREDICATES:
                sys.stderr.write(
                    "REFUSED(DECISION-LINK): %r is not a predicate this verb can write for a decision, "
                    "so nothing was written.%s Use one of: %s — or record the decision alone by "
                    "omitting `--to`.\n"
                    % (pred, _unwritable_predicate_reason(pred),
                       ", ".join(sorted(_DECISION_LINK_PREDICATES)))
                )
                return 2
        # ⛔ `tortoise_create_point` is RETIRED (#11609; bridge-table row 19 -> `create_entity`). This
        # is a WRITE verb, so the failure that matters is the quiet one: a lane believes it recorded
        # a finding and did not. `tortoise_create_entity`'s `type="point"` arm relays to the same
        # `create_point` path (so every gate on it is still reached), but the arguments MOVED:
        # `name` is the claim's content and the kind rides `props={"pointKind": …}` — the container
        # has no per-kind parameter. Sending the retired `{kind, content}` shape is refused by
        # `additionalProperties: false`, which is why this is a migration and not a rename.
        #
        # ⛔ THE KIND IS THE CANONICAL ONTOLOGY KIND, NOT THE VERB NAME (#4406). This wrote
        # `pointKind: "evidence"` / `"decision"`, and BOTH are wrong per `docs/ONTOLOGY.md` §5:
        #   * `evidence` is not in §5's Point Kind Vocabulary AT ALL — the sole logic-layer write kind
        #     is `statement` (state-centric alignment, 2026-08-12);
        #   * `decision` is a LEGACY write-compat Point kind — a decision is a TIMELINE record, i.e. an
        #     `:Event {eventKind: "decision"}` (§4.5, §5).
        # On the server `DECIDE_PART_KINDS = {decision, option, criterion, evidence}` auto-stamps
        # `baseline_source="system-default"`, which Postgres REFUSES on a cut-over graph
        # (`chk_point_baseline_author_set`), so 100% of `evidence`/`decision` writes answered
        # `refusal='write_failed'` — a lane believed it recorded a finding and the finding was dropped.
        if verb == "evidence":
            created = tool("tortoise_create_entity", {
                "type": "point", "name": text, "props": {"pointKind": "statement"},
            })
        else:
            # `status: "live"` with NO `endedAt` is the legal "open" row of §4.5's decision state
            # table (the write door REFUSES a combination outside that table), and an unset `status`
            # would read as `live` anyway — it is written explicitly so the intent is on the record.
            created = tool("tortoise_create_entity", {
                "type": "event", "name": text,
                "props": {
                    "eventKind": "decision",
                    "status": "live",
                    "startedAt": datetime.now(timezone.utc).isoformat(),
                },
            })
        print(created)
        if to:
            src = _first_id(created)
            if not src:
                # The point landed but the edge did not: exit 0 here would report a
                # linked finding that is not linked.
                sys.stderr.write("GRAPH-NO-ID: the point was created but no id could be read "
                                 "from the reply, so no edge to %s was written\n" % to)
                sys.exit(4)
            # ⛔ `tortoise_create_operator` is RETIRED too (#11609; bridge-table row 18 ->
            # `link_entities`) — the write side of the same retirement, and the reason `--to` was
            # dead on both verbs. `tortoise_link_entities` is ONE linking verb for five writers and
            # the `relation` decides HOW: `IMPL` WITHOUT `operator=true` writes a bare direct edge,
            # while `operator=true` (or a `supports`/`refutes`/… relation) writes the carrying
            # operator Point the retired tool always wrote. This verb's contract is an OPERATOR with
            # a predicate, so `operator=true` is passed explicitly rather than inferred from the
            # relation — dropping it would silently downgrade every linked finding to a bare edge.
            # `from_id`/`target_ids` are the retired `source_id`/`target_ids` under their served
            # names, and the predicate still rides `semantics` (whose closed vocabulary resolves
            # direction) — there is no `op_type` on this tool, so the retired spelling is refused.
            if verb == "evidence":
                # ⛔ THE RELATION MUST FOLLOW THE PREDICATE (#9963). `relation: "IMPL"` was hardcoded,
                # so `--pred refutes` / `mutuallyExclusive` wrote SUPPORT for a contradictory finding —
                # the polarity was INVERTED and nothing said so. NAND is the operator kind for
                # contradiction (§3.1); every other predicate is an IMPL carrying its `semantics`.
                # ⛔ THE MEANING IS THE `relation` — THE SERVER DERIVES THE MECHANISM (review cycle 6).
                # Sending a client-derived IMPL/NAND made the polarity a SECOND copy of server state,
                # and the door stores the mechanism the caller NAMES (warn-not-block, #1934), so drift
                # there is a silently inverted edge. `tortoise/mcp_server.py`'s operator arm folds
                # `relation` through `SEMANTICS_MECHANISMS` and sets BOTH `op_type` and `semantics`
                # from it — and it refuses a `semantics` that conflicts with a meaning passed as
                # `relation`, so passing one would be a second statement of the same fact. One keyword,
                # one meaning; the client sends it and stops having an opinion about polarity.
                # ⛔ AND THE DIRECTION IS DELIBERATELY **NOT** STATED (#4406). The server resolves it
                # from `semantics` (ONTOLOGY §8's table: `->` for supports/refutes/addresses/causes,
                # `<->` for the `mutually*` pair and hasPart, `<-` for produces, `-` for
                # related/transacts) — but only when the caller has NOT stated one: a one-way token
                # OUTRANKS the meaning (`sdk._declares_direction` / `live.is_default_direction`, and
                # `relation_write._DIRECTION_STATED` names this exact hazard). So the hardcoded
                # `unidirectional` this verb used to send recorded a MUTUAL relation as a one-way
                # flow, a `produces` edge inverted, and a direction on the neutral `related`. Stating
                # nothing is what makes the meaning authoritative.
                _link_and_print(tool("tortoise_link_entities", {
                    "relation": meaning,
                    "from_id": src,
                    "target_ids": [to], "operator": True,
                }), to)
            elif pred in _DECISION_AS_TARGET:
                # ⛔ THESE PREDICATES POINT AT THE DECISION, whichever family they come from — the
                # `--to` operand is the SOURCE and the decision just written is the TARGET, the
                # OPPOSITE direction from a finding. `selectedIn`/`consideredIn` by §3.9 (the
                # operand is the option it chose / weighed), `performs`/`participatesIn` by
                # §3.5/§3.6's `Subject -> Event` rule (the operand is the subject, and a decision
                # is an `:Event`), and `aboutEvent` by §3.2's `Point → Event` ("Event is a TARGET
                # only — Events don't describe other Events", so the operand POINT describes the
                # decision). All of them would otherwise be stored INVERTED at exit 0 — see
                # `_DECISION_AS_TARGET`. A scalar `to_id` is what the served schema offers for a
                # plain structural edge: `operator`/`semantics`/`direction` belong to the OPERATOR
                # writer and would write a carrying Point where ONTOLOGY promises "plain edges with
                # no properties".
                _link_and_print(tool("tortoise_link_entities", {
                    "relation": pred, "from_id": to, "to_id": src,
                }), to)
            else:
                # `produces` / `about*` / any other structural predicate: source → target, the same
                # direction every other structural edge in §3.5/§3.2 uses.
                _link_and_print(tool("tortoise_link_entities", {
                    "relation": pred, "from_id": src, "to_id": to,
                }), to)
        return 0

    sys.stderr.write("unknown verb: %s\n" % verb)
    return 2


def _link_and_print(reply, target):
    """Print a LINK reply and FAIL CLOSED when the door reports the edge was not written.

    Takes the ALREADY-FETCHED reply, never a tool name: `tests/tortoise-graph-client/check-emitted-tools.py`
    enumerates every `tool("<literal>", …)` the source can emit, so a helper holding the tool name as a
    PARAMETER makes the emission UNENUMERABLE and reddens that pin (measured, #4406 review cycle 3). The
    literal therefore stays at the call site and only the reply is handed here.

    ⛔ `created: false` IS NOT A SUCCESS, AND IT IS NOT AN ERROR EITHER — that is what makes it
    dangerous. An unresolvable endpoint does not raise: the server's plain-edge writer returns "no edge
    was written" as an ordinary reply (`projection/edges.py`: `if not sources or not targets: return
    False`), which `sdk.link_entities` relays as `{"edge": …, "created": False, "nudges": […]}`
    (`sdk.py`, the `result` dict after `proj.create_edge`) with `isError: false`. So `tool()` sees a
    healthy answer, this verb printed it and exited 0 — the caller was told a finding/decision was
    LINKED when nothing pointed at anything (review cycle 3). Worse for `decision --pred selectedIn`,
    where the SDK has already stamped the decision concluded before the edge is attempted: the graph
    keeps a concluded decision that selected nothing, and the exit code said fine.

    A FAIL-CLOSED CHECK ON THE ABSENCE OF `created` WOULD BE A FALSE BLOCK: the operator arm answers
    with an operator point instead (`{id, op_type, source_id, …}`, no `created` key), so only an
    EXPLICIT `created: false` refuses. A reply that is not JSON at all is left to the caller's own
    contract — every caller prints it verbatim, and inventing a refusal for it would refuse replies
    this client has not necessarily measured.
    """
    print(reply)
    try:
        parsed = json.loads(reply)
    except ValueError:
        return reply
    if isinstance(parsed, dict) and parsed.get("created") is False:
        # ⛔ AND THE DECISION MAY ALREADY BE CONCLUDED. For `selectedIn`/`consideredIn` the SDK stamps
        # the decision's `endedAt` BEFORE it attempts the edge (`sdk._file_decision`'s selection arm)
        # and echoes that stamp into the reply as `concluded`. So the half-landed write is not always
        # "a live decision with no edge": it can be a CONCLUDED decision that selected nothing, and
        # a caller who re-links later and re-reads `status: live` + `endedAt` set is told nothing
        # about it unless this refusal says so. The datum is already in hand — name it (cycle 4).
        _concluded = ""
        if parsed.get("concluded"):
            _concluded = (
                " The decision was ALSO stamped concluded (`concluded` in the reply): it now stands "
                "as a finished decision that selected nothing."
            )
        sys.stderr.write(
            "GRAPH-LINK-DROPPED(tortoise_link_entities): the server answered, but reported "
            "`created: false` — the edge to %s was NOT written (an endpoint id it could not resolve). "
            "The node above WAS created, so this is a half-landed write: link it by its id, or delete "
            "it. Refusing to report the pair as landed.%s\n" % (target, _concluded)
        )
        sys.exit(4)
    return reply


def _text_and_type(rest):
    """`<text…> [--type T]` → (text, type-or-None); `None` on a malformed flag, already reported.

    `text` may be EMPTY (no positional at all) — the caller owns that usage line, because only it
    knows the verb. Returning `None` for both cases is what made a bare `search` exit 2 in silence.
    """
    text, etype, i = None, None, 0
    while i < len(rest):
        if rest[i] == "--type":
            if i + 1 >= len(rest):
                sys.stderr.write("usage: --type needs a value\n")
                return None
            value = rest[i + 1]
            if not value.strip() or value.startswith("-"):
                sys.stderr.write("usage: --type needs a value (got %r)\n" % value)
                return None
            # ⛔ THE SAME REPEAT RULE THE WRITE VERBS ADOPTED (review cycle 19, cycle 16's finding one
            # parser over): a second `--type` overwrote the first at exit 0, handing back a read
            # filtered by a value the caller never asked for and discarding the one they DID ask for,
            # with no diagnostic. One parser, one answer — the whole point of this file.
            if etype is not None:
                sys.stderr.write("usage: --type given twice (got %r and %r)\n" % (etype, value))
                return None
            etype = value
            i += 2
        elif rest[i] == "--":
            # Same terminator as the write verbs: after it, dashes are prose.
            tail = " ".join(rest[i + 1:])
            if tail:
                text = (text + " " + tail) if text else tail
            break
        elif rest[i].startswith("-"):
            # ⛔ THE SAME RULE `get` ALREADY APPLIED, for the same reason: an unknown flag must never
            # be folded into the QUERY. `search 'x' --typ event` (and `--type=event`) exited 0 having
            # searched `"x --typ event"` — an UNFILTERED answer reported as a filtered one, which is
            # the "silently degraded to no prior knowledge" class on the graph mandate's most-used
            # read verb (measured, review cycle 5). The prefix test was `--`, so the SAME false pass
            # survived one character class over with `search 'x' -t event` (review cycle 7): the rule
            # is on the DASH.
            sys.stderr.write(
                "usage: search takes the text and an optional --type (unknown flag %r; write `--` to "
                "end the flags if it is part of the query)\n" % rest[i]
            )
            return None
        else:
            text = (text + " " + rest[i]) if text else rest[i]
            i += 1
    return text or "", etype


def _id_and_type(rest):
    """`<id> [--type T]` → (id, type); `type` defaults to `point`, so `get <id>` is unchanged.

    Returns `None` on a malformed part, having already said which one; an EMPTY id comes back as
    `""` so the caller prints its own usage line.
    """
    eid, etype, explicit, i = None, "point", False, 0
    while i < len(rest):
        if rest[i] == "--type":
            if i + 1 >= len(rest):
                sys.stderr.write("usage: --type needs a value\n")
                return None
            value = rest[i + 1]
            if not value.strip() or value.startswith("-"):
                sys.stderr.write("usage: --type needs a value (got %r)\n" % value)
                return None
            # A repeated `--type` is a REFUSAL here too (review cycle 19). `get <id> --type a
            # --type b` exited 0 and read `b`, so the caller's first filter vanished — the same
            # silent discard the write verbs refuse, one parser over.
            if explicit:
                sys.stderr.write("usage: --type given twice (got %r and %r)\n" % (etype, value))
                return None
            etype = value
            explicit = True
            i += 2
        elif rest[i] == "--":
            # The same terminator `_text_and_type` and the write verbs honour. Without this branch
            # `get -- <id>` exited 2 `unknown flag '--'` — on the verb whose own refusals tell
            # callers to write `--` (review cycle 10: the header states the contract, so the parser
            # must keep it). After the terminator a dash-led token is the ID, not a flag.
            tail = rest[i + 1:]
            # ⛔ REFUSE ONLY A SECOND ID, never a bare trailing terminator. `get <id> --` is a NO-OP
            # here and in `_text_and_type` (`search x --` is fine), so refusing it as "got 'pt_a'"
            # blamed a VALID id for a legal spelling (measured, review cycle 11) — a false block.
            # What MUST be refused is `get A -- B`: the server would answer about B while the caller
            # named A, i.e. a WRONG ANSWER at exit 0. The two ids are kept distinct because only the
            # second is a false PASS; the trailing form is merely redundant syntax.
            if len(tail) > 1 or (tail and eid is not None):
                sys.stderr.write(
                    "usage: get takes ONE id (got %r)\n"
                    % " ".join([t for t in [eid] + tail if t is not None])
                )
                return None
            if tail:
                eid = tail[0]
            break
        elif rest[i].startswith("-"):
            # An unknown flag must never be folded into the ID — a mistyped flag would then be read
            # as "an id that does not exist", i.e. a not-found answer for a malformed command. The
            # DASH is the test, not the `--` prefix: `get -t event` became the id `-t`.
            sys.stderr.write("usage: get takes one id and an optional --type (unknown flag %r)\n" % rest[i])
            return None
        else:
            if eid is not None:
                sys.stderr.write("usage: get takes ONE id (got %r as well as %r)\n" % (eid, rest[i]))
                return None
            eid = rest[i]
            i += 1
    return eid or "", etype, explicit


def _first_id(created):
    """The id of the node a WRITE just created, read from the tool's text reply.

    ⛔ JSON FIRST, REGEX LAST (#4406). The old body was a bare regex for `"id"`, and an `:Event`
    reply carries its id as **`eventId`** (ONTOLOGY §4.5) — so a created decision answered "no id",
    `--to` refused with GRAPH-NO-ID and the edge was never written, even though the write landed. The
    reply nests the node (`{"node": {...}, "nudges": [...]}`), so the walk looks INSIDE it first;
    the regex remains only as the fallback for a reply that is not JSON at all.
    """
    try:
        parsed = json.loads(created)
    except ValueError:
        parsed = None
    if isinstance(parsed, dict):
        node = parsed.get("node")
        for obj in (node, parsed):
            if not isinstance(obj, dict):
                continue
            for key in ("id", "eventId"):
                value = obj.get(key)
                if isinstance(value, str) and value.strip():
                    return value
    for pattern in (r'"eventId"\s*:\s*"([^"]+)"', r'"id"\s*:\s*"([^"]+)"',
                    r"\b(1a[0-9a-f]{8,}-[0-9a-f]{8,})\b"):
        m = re.search(pattern, created)
        if m:
            return m.group(1)
    return ""


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
