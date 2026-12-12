#!/usr/bin/env python3
"""Assert the PROPERTY of a `tortoise_link_entities` call — not its literal argument dict.

WHY THIS EXISTS. Arms in `run.sh` compared the recorded arguments with exact equality
(`link == {"relation": …, "from_id": …, "to_id": …}`), so a change that is BEHAVIOURALLY IDENTICAL
reddened them: adding `semantics` EQUAL to the relation is inert (the door refuses only a
CONFLICTING one — `mcp_server.tortoise_link_entities`), yet it broke eight arms (measured, #4406
review cycle 7). An arm that pins shape rather than behaviour fails when the design legitimately
improves — and the natural response to a red arm is to edit the arm, not to read the code.

THE PROPERTY, in the door's own terms (measured at tortoise HEAD 2026-12-10):

  * `relation` is the meaning the caller stated. This is the ONE thing the client must get right: the
    door folds it through `pack_registry.SEMANTICS_MECHANISMS` into `op_type` + `semantics`;
  * `semantics` is the OPERATOR ARM'S argument only. On the operator arm an EQUAL value is inert
    (the door refuses only a CONFLICTING one); on the relation-decided (single-target) arm the door
    refuses `semantics` OUTRIGHT — `mcp_server.tortoise_link_entities` answers "`semantics` is the
    OPERATOR arm's meaning argument … On the relation-decided arm the RELATION itself is the meaning"
    (measured at tortoise HEAD `32e88853`, `mcp_server.py:8112-8120`). The two arms differ, so the
    tolerance is scoped to `operator is True` — a plain call carrying the field is a call that does
    not land, and the checker that said otherwise certified an unwritable write (#4406 review cycle 19);
  * `direction`, if present, is EMPTY/None — a STATED token OUTRANKS the meaning
    (`sdk._declares_direction` / `live.is_default_direction`), which is the defect this client
    removed, so a stated token is a real regression and absence/None is not;
  * `operator` decides WHICH WRITER runs (`true` = the carrying-operator arm, absent/false = the
    plain pair edge), so it is a contract, not a preference, and the caller states which it expects;
  * there is no `op_type` key at all — the retired spelling the server refuses;
  * the endpoints: `from_id` + `to_id` (plain arm) or `from_id` + `target_ids` (operator arm) — and
    NOT both. `mcp_server.tortoise_link_entities` resolves
    `_parse(target_ids if target_ids is not None else to_id)`, so a call carrying BOTH silently
    ignores `to_id` and writes the edge to the list's endpoint: a checker that only asserts the key it
    was asked about would certify a call that lands somewhere else (review cycle 8).

usage: link_wire.py <calls.jsonl> --relation R [--from-id ID] [--to-id ID] [--target-id ID]
                                 [--operator | --plain] [--count N]
exit 0 = the property holds; 1 = it does not (reason on stdout); 2 = the CHECKER could not run
(bad usage, unreadable log) — and a caller must never read 2 as a pass: an empty verdict is not a
clean one, which is the whole class this file exists to catch.
"""
import json
import sys


def link_calls(path):
    out = []
    for line in open(path):
        try:
            body = json.loads(line)
        except ValueError:
            continue
        if body.get("method") != "tools/call":
            continue
        params = body.get("params") or {}
        if params.get("name") != "tortoise_link_entities":
            continue
        out.append(params.get("arguments") or {})
    return out


def problem(link, want_relation, from_id=None, to_id=None, target_id=None, operator=None):
    """The first way `link` violates the property, or "" when it holds."""
    if link.get("relation") != want_relation:
        return "relation is %r, want %r" % (link.get("relation"), want_relation)
    semantics = link.get("semantics")
    if semantics is not None:
        # ⛔ THE TOLERANCE IS THE OPERATOR ARM'S ALONE. Scoping it to both arms was a false PASS: the
        # plain arm refuses `semantics` unconditionally (`mcp_server.py:8112`, "`semantics` is the
        # OPERATOR arm's meaning argument"), so an arm asserting the plain shape certified a call the
        # door rejects — and on the decision path the `:Event` is created BEFORE the link, so the
        # rejected call leaves the orphan this suite exists to catch (review cycle 19).
        # ⛔ CYCLE 20's WIDENING WAS REVERTED (cycle 21 review, F1/F2): keying this on the door's
        # `operator_arm` predicate certifies a call the door still REJECTS (`operator: false` with a
        # list target is refused outright on that arm) and still refuses calls it lands, and no arm
        # can reach the widened branch (every `semantics` fixture passes under BOTH predicates), so
        # the widening was an unprotected false PASS rather than a fix. The residual FALSE BLOCK —
        # a list-target call with no `operator` flag is tolerated by the door and refused here — is
        # disclosed on PR #4408, not silently patched: the client never emits that shape, so the
        # checker is stricter than the door on an unreachable arm, which fails closed.
        if operator is not True:
            return ("semantics is %r — the door REFUSES `semantics` outright on the relation-decided "
                    "(single-target) arm: it is the OPERATOR arm's argument, and there the RELATION "
                    "is the meaning. This call would not land" % (semantics,))
        if semantics != want_relation:
            return ("semantics is %r, which CONFLICTS with relation %r — the door refuses a "
                    "conflicting one, so this call would not land" % (semantics, want_relation))
    direction = link.get("direction")
    if direction is not None and direction != "":
        return ("direction is %r — a STATED direction OUTRANKS the meaning (§8), which is the defect "
                "this client removed" % (direction,))
    if "op_type" in link:
        return "op_type is present — the retired spelling; the meaning belongs in `relation`"
    if operator is True and link.get("operator") is not True:
        return ("operator is %r, want true — WITHOUT it an IMPL relation writes a BARE EDGE and the "
                "carrying operator the verb promises is silently downgraded" % (link.get("operator"),))
    if operator is False and link.get("operator") not in (None, False):
        return ("operator is %r, want absent/false — `true` switches the door to the OPERATOR arm, "
                "which writes a carrying Point where ONTOLOGY §3.9 promises a plain pair edge"
                % (link.get("operator"),))
    if from_id is not None and link.get("from_id") != from_id:
        return "from_id is %r, want %r" % (link.get("from_id"), from_id)
    # ⛔ THE COMPLEMENT IS PART OF THE PROPERTY. The door takes `target_ids` when it is present and
    # drops `to_id` silently, so a call carrying both sends the edge to whichever the LIST says — an
    # arm asserting only its own key would certify a link that lands somewhere else.
    if to_id is not None:
        if link.get("to_id") != to_id:
            return "to_id is %r, want %r" % (link.get("to_id"), to_id)
        if "target_ids" in link:
            return ("to_id is combined with target_ids=%r — the door prefers the LIST and silently "
                    "drops to_id, so the edge lands on %r" % (link.get("target_ids"),
                                                              link.get("target_ids")))
    if target_id is not None:
        if link.get("target_ids") != [target_id]:
            return "target_ids is %r, want [%r]" % (link.get("target_ids"), target_id)
        if "to_id" in link:
            return ("target_ids is combined with to_id=%r — a plain-edge key on the operator arm; "
                    "the door keys off the LIST, so the stray key is a second, disagreeing endpoint"
                    % (link.get("to_id"),))
    return ""


KNOWN = {"relation", "from-id", "to-id", "target-id", "count"}


def main(argv):
    if not argv:
        sys.stderr.write(__doc__ or "")
        return 2
    path, opts = argv[0], {}
    i = 1
    while i < len(argv):
        tok = argv[i]
        if tok in ("--operator", "--plain"):
            opts["operator"] = tok == "--operator"
            i += 1
            continue
        # ⛔ AN UNKNOWN OPTION IS AN EXIT 2, NOT A SILENTLY UNUSED KEY (review cycle 8). Storing it
        # meant a typo in the ARM (`--targt-id X`) dropped that endpoint assertion with no error — the
        # arm went green while checking less than it says it does.
        if tok.lstrip("-") not in KNOWN:
            sys.stderr.write("link_wire: unknown option %r\n" % tok)
            return 2
        if i + 1 >= len(argv):
            sys.stderr.write("link_wire: %s needs a value\n" % tok)
            return 2
        opts[tok.lstrip("-").replace("-", "_")] = argv[i + 1]
        i += 2
    want = opts.get("relation")
    if not want:
        sys.stderr.write("link_wire: --relation is required\n")
        return 2
    try:
        count = int(opts.get("count", 1))
    except (TypeError, ValueError):
        sys.stderr.write("link_wire: --count needs an integer, got %r\n" % (opts.get("count"),))
        return 2
    try:
        calls = link_calls(path)
    except OSError as exc:
        sys.stderr.write("link_wire: cannot read %r: %s\n" % (path, exc))
        return 2
    if len(calls) != count:
        print("%d link call(s) recorded, want %d" % (len(calls), count))
        return 1
    for link in calls:
        why = problem(link, want, opts.get("from_id"), opts.get("to_id"),
                      opts.get("target_id"), opts.get("operator"))
        if why:
            print(why)
            return 1
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
