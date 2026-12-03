#!/usr/bin/env python3
"""THE PIN (#4303): every tool name `scripts/tortoise_graph_client.py` can EMIT is in the snapshot.

WHY THIS IS NOT THE SUITE'S OTHER ARMS. `run.sh` already asserts that every recorded `tools/call`
was to an advertised tool — but "recorded" means *driven*: a verb whose arm never runs, or a verb
that stops before the server (a usage error still exits 2), contributes no record, so a stale name
sits on an undriven path and the suite stays green. That is exactly how `tortoise_create_operator`
stayed missing from the advertised set while R5 stayed green (#3374), and how `tortoise_search`,
`tortoise_create_point` and `tortoise_create_operator` shipped retired (#4303).

So this checker reads the CLIENT SOURCE, not a call log: it extracts every literal tool name the
code can pass to `tool(…)` and asserts each is a member of the recorded surface snapshot. A name on
a path no test drives is covered, because the source is the population.

FAIL-CLOSED ON WHAT IT CANNOT SEE. A `tools/call` whose tool name is not a literal is only legal
inside the `tool()` wrapper itself (its `name` parameter is the plumbing). Any OTHER dynamic call
site means this checker cannot enumerate the surface, and it refuses rather than reporting on the
names it happened to see — an unreadable population is not an empty one.

usage: check-emitted-tools.py <client.py> <served-surface.json>
EXIT: 0 every emittable tool name is advertised · 1 not · 2 usage / unreadable / unenumerable
"""
import ast
import json
import sys


def literal_tool_calls(tree):
    """(literal names emitted, dynamic `tools/call` sites the walk cannot read)."""
    names, dynamic = [], []

    def enclosing_func(stack):
        for node in reversed(stack):
            if isinstance(node, (ast.FunctionDef, ast.AsyncFunctionDef)):
                return node.name
        return None

    def first_name_arg(node):
        """The tool-name expression of a `tool(...)` call — positional OR `name=` (review P1).

        `def tool(name, args=None, allow_empty=True)` is callable BOTH ways, and an earlier version
        of this checker only looked at `node.args`. Measured: `tool(name="tortoise_search", args={})`
        emitted a RETIRED name while the pin printed OK, its population silently falling from 5 names
        to 4. A keyword spelling is not exotic — it is one edit away.
        """
        if node.args:
            return node.args[0], node.lineno
        for kw in node.keywords:
            if kw.arg == "name":
                return kw.value, node.lineno
        return None, node.lineno

    def walk(node, stack):
        if isinstance(node, ast.Call):
            fn = node.func
            fname = fn.id if isinstance(fn, ast.Name) else (fn.attr if isinstance(fn, ast.Attribute) else "")
            # `tool("name", {...})` / `tool(name="name", ...)` — the client's one emission point.
            if fname == "tool":
                arg, line = first_name_arg(node)
                if isinstance(arg, ast.Constant) and isinstance(arg.value, str):
                    names.append((arg.value, line))
                else:
                    # `tool` is the wrapper: a call to it with a computed name is not enumerable.
                    dynamic.append(("tool(...) with a non-literal name", line))
            # `call("tools/call", {...})` — legal ONLY inside the wrapper. Any other shape is
            # UNENUMERABLE, not merely "not a Dict": `dict(name=...)`, `{**d}`, a variable, or a
            # helper's return all carry a name this walk cannot read. An earlier version refused
            # only the literal-Dict case — measured: a second `call("tools/call", dict(name=n))`
            # path left the pin reporting OK: 5 names.
            if fname == "call" and node.args and isinstance(node.args[0], ast.Constant) \
                    and node.args[0].value == "tools/call" and enclosing_func(stack) != "tool":
                params = node.args[1] if len(node.args) >= 2 else None
                readable = isinstance(params, ast.Dict) and all(
                    isinstance(k, ast.Constant) and isinstance(k.value, str) for k in params.keys)
                if not readable:
                    dynamic.append(
                        ("tools/call outside tool() with params this walk cannot read", node.lineno))
                else:
                    for k, v in zip(params.keys, params.values):
                        if k.value == "name" and not (
                                isinstance(v, ast.Constant) and isinstance(v.value, str)):
                            dynamic.append(
                                ("tools/call with a non-literal name outside tool()", node.lineno))
        for child in ast.iter_child_nodes(node):
            walk(child, stack + [node])

    walk(tree, [])
    return names, dynamic


def main(argv):
    if len(argv) != 2:
        sys.stderr.write(__doc__ or "")
        return 2
    client, snap_path = argv
    try:
        tree = ast.parse(open(client, encoding="utf-8").read(), filename=client)
    except (OSError, SyntaxError) as e:
        sys.stderr.write("UNREADABLE(client): %s\n" % e)
        return 2
    try:
        snap = json.load(open(snap_path, encoding="utf-8"))
    except (OSError, ValueError) as e:
        sys.stderr.write("UNREADABLE(snapshot): %s\n" % e)
        return 2
    advertised = set((snap.get("tools") or {}))
    if not advertised:
        sys.stderr.write("EMPTY-SURFACE: %s advertises no tools — every membership test would pass\n"
                         % snap_path)
        return 2

    names, dynamic = literal_tool_calls(tree)
    if dynamic:
        for what, line in dynamic:
            sys.stderr.write("UNENUMERABLE: %s at %s:%d — the pin cannot see what this can emit\n"
                             % (what, client, line))
        return 2
    emitted = sorted(set(n for n, _ in names))
    if not emitted:
        sys.stderr.write("VACUOUS: %s emits no literal tool name — the pin checked nothing\n" % client)
        return 2

    stale = [n for n in emitted if n not in advertised]
    if stale:
        where = ", ".join("%s:%d" % (n, l) for n, l in names if n in stale)
        sys.stderr.write(
            "STALE-TOOL-NAME: %s emits %s, which the surface recorded %s does NOT advertise.\n"
            "  The server will refuse these, or answer them with a RETIRED TOOL notice.\n"
            "  Re-record with `scripts/tortoise_surface_snapshot.py --record` and migrate the\n"
            "  client in the same change.\n" % (client, ", ".join(stale), snap.get("recorded"))
        )
        sys.stderr.write("  emitted-but-unadvertised: %s\n" % where)
        return 1
    print("OK: %d emittable tool name(s) %s are all advertised by the surface recorded %s (%d tools)"
          % (len(emitted), ",".join(emitted), snap.get("recorded"), len(advertised)))
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
