#!/usr/bin/env bash
# tests/tortoise-graph-client/run.sh — R5: the fallback client calls the SERVED surface.
#
# WHY THIS SUITE EXISTS. The PR that delivered `scripts/tortoise-graph.sh` + its client shipped two
# call sites that did not match the served tool signatures (`point_id` for `id`; `label` for the
# predicate field). The lesson recorded from that was "verify calls against the served surface" —
# and then the surface RETIRED three of the handlers the client calls (#3883), which no arm noticed:
#
#   * `tortoise_get_point`, `tortoise_health`, `tortoise_list_pointkinds` are no longer advertised.
#     They still ANSWER, and every answer carries a SECOND text content block — a
#     `RETIRED TOOL: …` notice — which the client folds into the payload with `"\n".join`.
#   * So `get`/`health`/`stats` printed their JSON *plus* a paragraph, exit code 0, and the file's
#     own documented contract ("Prints the tool result as JSON on stdout") stopped holding.
#     `get <id> | python3 -c 'json.load(sys.stdin)'` fails. Nothing reddened.
#
# The arms below therefore assert FOUR things, and the fourth is what would have caught #4303:
#   1. THE CALL: the recorded `tools/call` name is an ADVERTISED tool, with the right arguments.
#   2. THE PAYLOAD: stdout parses as JSON on its own — a retired-tool notice is a REFUSAL (exit 4),
#      not a commentary appended to the answer.
#   3. THE NOT-FOUND CASE: `{}` from the server is a failed read (exit 4), never a green.
#   4. THE PIN (`check-emitted-tools.py`): every tool name the client's SOURCE can emit is in the
#      recorded surface snapshot — so a name on a path no arm drives is still covered. SCOPE, STATED
#      HONESTLY: it compares the client to a COMMITTED snapshot, so it catches CLIENT-side drift (a
#      lane reintroducing a retired name — the direction that shipped in #4303). A SERVER-side
#      retirement leaves this pin green; that is caught at call time by the client's
#      `GRAPH-RETIRED-TOOL` guard, and by `scripts/tortoise_surface_snapshot.py --check` on a box
#      with a key (opt-in here via TORTOISE_GRAPH_LIVE_CHECK=1, and skipped loudly otherwise).
#
# ⛔ AND IT HAPPENED AGAIN, ONE LEVEL UP (#4303). #11609 retired `tortoise_search`,
# `tortoise_create_point` and `tortoise_create_operator` — three of the client's five verbs — and
# EVERY ARM BELOW STAYED GREEN (26 of them), because this suite's fixture held a HAND-WRITTEN tool
# list. A fixture that restates the surface does not detect drift, it FREEZES it: the client called
# retired handlers and the suite certified the retired names as "advertised". The surface is now
# `served-surface.json`, RECORDED FROM THE SERVER by `scripts/tortoise_surface_snapshot.py --record`
# (dated) and served verbatim by `stub.py` — one copy, one provenance.
#
# Hermetic: a local stub (`stub.py`) answers every call; no network, no key, no real graph.
# `TORTOISE_API_URL` points the wrapper at it — the same seam a self-hosted box uses.
set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
WRAPPER="$ROOT/scripts/tortoise-graph.sh"
STUB="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/stub.py"
# The link-wire PROPERTY assertion (relation / semantics / direction / operator / endpoints). Arms use
# it instead of comparing the argument dict with equality: an equal `semantics` is inert at the door
# and must not redden a suite (measured, #4406 review cycle 7).
LINKWIRE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/link_wire.py"
TMP="$(mktemp -d "${TMPDIR:-/tmp}/graph-client-suite.XXXXXX")"
UNSCOPED="$TMP/unscoped"
mkdir -p "$UNSCOPED"
CALL_CWD="$UNSCOPED"
CALL_SCOPED_KEY=""
CALL_WS_KEY="stub-key"
CALL_API_URL=""
SRV_PID=""
cleanup() {
  [ -n "$SRV_PID" ] && kill "$SRV_PID" 2>/dev/null
  [ -n "$SRV_PID" ] && wait "$SRV_PID" 2>/dev/null
  rm -rf "$TMP"
}
trap cleanup EXIT
checks=0
failures=0
pass() { checks=$((checks + 1)); echo "   ✅ $1"; }
fail() { checks=$((checks + 1)); failures=$((failures + 1)); echo "   ❌ $1"; }

[ -f "$WRAPPER" ] && [ -f "$STUB" ] || { echo "   ❌ missing $WRAPPER or $STUB"; echo "FAILURES=1"; exit 1; }

# A port nobody is on. Bound to loopback only, so the suite never listens on a routable address.
PORT="$(python3 -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1",0)); print(s.getsockname()[1]); s.close()')"
[ -n "$PORT" ] || { echo "   ❌ could not allocate a loopback port"; echo "FAILURES=1"; exit 1; }

echo "== the stub MCP server"
python3 "$STUB" "$TMP" "$PORT" >"$TMP/stub.log" 2>&1 &
SRV_PID=$!
ok_server=0
for _ in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20; do
  if python3 - "$PORT" <<'PY' >/dev/null 2>&1
import socket, sys
s = socket.create_connection(("127.0.0.1", int(sys.argv[1])), 0.2)
s.close()
PY
  then ok_server=1; break; fi
  sleep 0.1
done
if [ "$ok_server" -eq 1 ]; then
  pass "the stub is answering on 127.0.0.1:$PORT (loopback only; no network, no key)"
else
  fail "the stub never came up — every arm below would be unattributable"; cat "$TMP/stub.log"
  echo "FAILURES=$failures"; exit 1
fi

mode() { printf '%s' "$1" > "$TMP/mode"; : > "$TMP/calls.jsonl"; : > "$TMP/headers.jsonl"; }
call() {   # call <args…>; sets OUT/ERR/RC; runs from CALL_CWD (default: unscoped fixture)
  OUT="$(cd "$CALL_CWD" && env -u TORTOISE_API_KEY \
         TORTOISE_API_URL="${CALL_API_URL:-http://127.0.0.1:$PORT}" TORTOISE_MCP_API_KEY="$CALL_WS_KEY" \
         TORTOISE_AGENT_INFRA_API_KEY="$CALL_SCOPED_KEY" \
         bash "$WRAPPER" "$@" 2>"$TMP/err")"
  RC=$?
  ERR="$(cat "$TMP/err")"
}
# ⛔ A CHECKER THAT COULD NOT RUN IS NOT A PASS (review cycle 8, P1). The arms used to read
# `_why="$(python3 "$LINKWIRE" …)"; [ -z "$_why" ]` — which discards the EXIT STATUS, so a checker that
# exits 2 with its reason on STDERR (bad usage, an unreadable log) has an EMPTY stdout and read as
# "property holds". Measured: with `operator:true` dropped from the link call (normally 14 reds) AND
# the checker's reason moved to stderr, the suite printed `OK`. So the verdict is taken from the
# STATUS, and the reason (either stream) is carried into the message.
WIRE_RC=0; WIRE_WHY=""
wire() {   # wire <args…> → sets WIRE_RC/WIRE_WHY; never loses the checker's status
  WIRE_WHY="$(python3 "$LINKWIRE" "$TMP/calls.jsonl" "$@" 2>&1)"
  WIRE_RC=$?
}
# The name+arguments of the LAST tools/call the server received ("-" when there was none). This is
# what pins the CALL SITE — an assertion on stdout alone cannot tell a migrated client from one that
# still calls the retired handler (both would print a point, one of them with a notice appended).
last_call() {
  python3 - "$TMP/calls.jsonl" <<'PY'
import json, sys
name, args = "-", "-"
try:
    for line in open(sys.argv[1]):
        b = json.loads(line)
        if b.get("method") == "tools/call":
            name = (b.get("params") or {}).get("name", "-")
            args = json.dumps((b.get("params") or {}).get("arguments") or {}, sort_keys=True)
except FileNotFoundError:
    pass
print("%s\t%s" % (name, args))
PY
}
# ⛔ THE SERVED SURFACE IS READ FROM THE SERVER THAT SERVES IT, NEVER RESTATED HERE (#3374 review P2).
# The set used to exist THREE times — in the stub, in the R5 arm below, and in an `advertised()`
# helper that nothing ever called — so the arm compared the client against a hand-written list that
# agreed with another hand-written list, not against the surface. That is how `tortoise_create_operator`
# (which the client's write path calls) stayed MISSING from the "advertised" set while R5 stayed green.
# One full list, owned by the stub, fetched here over the same loopback `tools/list` a client would use.
#
# `WRITE_TOOLS` is NOT a second copy of that list: it is this suite's REQUIREMENT of the surface (the
# two handlers the write path must be able to call), declared once and passed to every arm that needs
# it — the surface probe below and the non-vacuity check in the R5 python. It was
# `tortoise_create_point tortoise_create_operator` until #11609 retired BOTH; the current write path
# is `tortoise_create_entity(type="point", …)` plus `tortoise_link_entities(…)` (#4303).
WRITE_TOOLS="tortoise_create_entity tortoise_link_entities"
served_list() {   # served_list — POST tools/list, write the names to $TMP/served.json, print them
  python3 - "$PORT" "$TMP/served.json" "$TMP/served-schema.json" <<'PY'
import json, sys, urllib.request
body = json.dumps({"jsonrpc": "2.0", "id": 1, "method": "tools/list"}).encode()
req = urllib.request.Request("http://127.0.0.1:%s/" % sys.argv[1], data=body,
                             headers={"Content-Type": "application/json"})
tools = json.load(urllib.request.urlopen(req, timeout=5))["result"]["tools"]
names = sorted(t["name"] for t in tools if isinstance(t, dict) and t.get("name"))
json.dump(names, open(sys.argv[2], "w"))
# The ARGUMENTS half of the surface, beside the names (#3374 review P2). Written from the served
# `inputSchema`, so the argument arm below compares against the SERVER's declarations and never
# against a hand-kept copy.
schema = {}
for t in tools:
    if isinstance(t, dict) and t.get("name"):
        s = t.get("inputSchema") or {}
        props = s.get("properties")
        if isinstance(props, dict):
            schema[t["name"]] = {"properties": sorted(props), "required": sorted(s.get("required") or [])}
json.dump(schema, open(sys.argv[3], "w"))
print(",".join(names))
PY
}

# The surface is fetched ONCE, before any arm, and asserted NON-EMPTY: an empty set makes every
# membership test below pass vacuously.
echo "== the SERVED surface: read from the server's own tools/list, which is what R5 asserts against"
SERVED="$(served_list)"
SERVED_N="$(printf '%s\n' "$SERVED" | awk -F, '{print NF}')"
[ -n "$SERVED" ] && [ "$SERVED_N" -gt 0 ] \
  && pass "tools/list answers with a non-empty surface (${SERVED_N} tools) — R5 has something to compare against" \
  || fail "tools/list returned NOTHING — an EMPTY served set makes every membership test pass, so R5 would certify a client that calls anything"
# NON-VACUITY OF THE SURFACE ITSELF: the two handlers the WRITE path calls must be advertised by the
# server, or R5's "every call is advertised" is a comparison against a set that omits the very tools
# the defect lived on.
for NEED in $WRITE_TOOLS; do
  # ⛔ A HERE-STRING, NEVER `printf … | grep -q` (#3374 review, round 11 P2). Under `set -uo pipefail`
  # a producer that feeds an early-exiting consumer takes SIGPIPE, the PIPELINE reports 141, and the
  # `&& pass || fail` chain takes the FAIL branch on a payload that visibly contains the pattern — a
  # false RED in the very suite this PR cites as its R5 evidence, now that `scripts/run-bash-shards.sh`
  # discovers `tests/*/run.sh` as a shard. Measured on a 40-run concurrency probe: 5 failed, and an
  # instrumented copy caught `grc=141` from `printf` (the mechanism is written down in this repo at
  # `scripts/cloud-cell-bringup.sh:954`, and `scripts/check-no-sigpipe-grep.sh`'
  # blessed form is the here-string). `${SERVED//,/$'\n'}` splits with no process at all.
  grep -qx "$NEED" <<<"${SERVED//,/$'\n'}" \
    && pass "…and the served surface advertises $NEED (the write handler R5 must be able to check)" \
    || fail "tools/list does not advertise $NEED — the surface R5 compares against is missing a handler the client calls, so the write path cannot be covered"
done

echo "== get: the ADVERTISED handler, the right arguments, and nothing else on stdout"
mode ok
call get pt_abc
[ "$RC" -eq 0 ] && pass "get exits 0 against a healthy answer" \
  || fail "get exited $RC on a healthy answer (stderr: $ERR)"
name="$(last_call | cut -f1)"
args="$(last_call | cut -f2)"
[ "$name" = "tortoise_get_entity" ] && pass "get calls tortoise_get_entity (not the RETIRED tortoise_get_point)" \
  || fail "get called '$name' — #3883 RETIRED tortoise_get_point, so this verb reads a handler the surface no longer advertises"
[ "$args" = '{"id": "pt_abc", "type": "point"}' ] && pass "get passes {id, type:\"point\"} — the served signature" \
  || fail "get passed $args — the served signature is (id, type)"
printf '%s' "$OUT" | python3 -c 'import json,sys; d=json.load(sys.stdin); sys.exit(0 if d.get("id")=="pt_abc" else 1)' 2>/dev/null \
  && pass "get PRINTS PARSEABLE JSON on stdout (the flag did not end up in the payload)" \
  || fail "get's stdout is not a JSON object — a lane doing 'get <id> | json.load' dies (got: $(printf '%s' "$OUT" | head -c 120))"

echo "== a RETIRED-tool notice is a REFUSAL, not a paragraph appended to the answer (#3883)"
mode retired
call get pt_abc
[ "$RC" -eq 4 ] && pass "a RETIRED TOOL notice exits 4 — the answer is not the tool's result" \
  || fail "a retired-tool answer exited $RC (must be 4): the payload is contaminated, so exit 0 reports 'a point' where the server said 'this tool is retired'"
grep -q 'GRAPH-RETIRED-TOOL' <<<"$ERR" \
  && pass "…and NAMES it: GRAPH-RETIRED-TOOL on stderr, with the server's own notice" \
  || fail "…but never named the retirement (stderr: $ERR)"
[ -z "$OUT" ] && pass "…and prints NOTHING on stdout, so a piped consumer sees no half-answer" \
  || fail "…but still printed a payload on stdout: $(printf '%s' "$OUT" | head -c 120)"
# ⛔ THE FALSE-BLOCK DIRECTION. A point whose CONTENT discusses retirement is a healthy read. The
# guard matches a LINE START of a notice block, never the substring anywhere in the document.
mode poison
call get pt_abc
[ "$RC" -eq 0 ] && pass "a point whose CONTENT mentions \"RETIRED TOOL:\" still READS (exit 0) — the guard is not a substring trap" \
  || fail "a healthy read was refused because the point's text mentions retirement (rc=$RC) — the guard is too broad"

echo "== get: the server's not-found convention is a FAILED read, not a green"
mode empty
call get pt_nope
[ "$RC" -eq 4 ] && pass "get '\{\}' → exit 4 (nothing matched is never OK)" \
  || fail "get on a nonexistent point exited $RC — a mistyped id reads as a landed write"
grep -q 'GRAPH-EMPTY-RESULT' <<<"$ERR" \
  && pass "…and says GRAPH-EMPTY-RESULT, not a silent success" \
  || fail "…without naming the empty result (stderr: $ERR)"
# …but a LIST verb may legally answer `[]`. The rule is scoped to the read-one-entity verb, so this
# arm exists to keep a later "reject empty" from becoming a false block on every list.
mode empty_list
call search 'nothing matches this'
[ "$RC" -eq 0 ] && pass "search '\[]' → exit 0 (an empty LIST is a legitimate answer, not an error)" \
  || fail "search exited $RC on a legitimate empty list — the empty-result rule leaked into a list verb"

echo "== a server-side tool ERROR is a REFUSAL, not a result"
# The stub's `budget` mode is the real shape of a server-side tool error (`isError: true` + a text
# block). Before this arm NOTHING set that mode, so the client's `isError` branch was never driven by
# the suite: a timed-out write that answered `isError` could print its error text on stdout at exit 0
# and every arm stayed green.
mode budget
call get pt_abc
[ "$RC" -eq 4 ] && pass "an isError answer (the server's wait-budget shape) exits 4 — an error is not a result" \
  || fail "an isError answer exited $RC (must be 4): the tool's error text is then read as an answer, and a lane reports a value the server refused to produce"
grep -q 'GRAPH-TOOL-ERROR' <<<"$ERR" \
  && pass "…and NAMES it: GRAPH-TOOL-ERROR on stderr" \
  || fail "…but never named the tool error (stderr: $ERR)"
[ -z "$OUT" ] && pass "…and prints NOTHING on stdout (no error text dressed as data)" \
  || fail "…but still printed a payload on stdout: $(printf '%s' "$OUT" | head -c 120)"

echo "== health and stats call the ADVERTISED handlers"
mode ok
call health
name="$(last_call | cut -f1)"; args="$(last_call | cut -f2)"
[ "$RC" -eq 0 ] && [ "$name" = "tortoise_graph_overview" ] && [ "$args" = '{"section": "health"}' ] \
  && pass "health calls tortoise_graph_overview(section=\"health\") — tortoise_health AND its tortoise_overview replacement are RETIRED (#3883)" \
  || fail "health called '$name' $args (rc=$RC) — tortoise_health and tortoise_overview are both retired; the advertised handler is tortoise_graph_overview"
mode ok
call stats
name="$(last_call | cut -f1)"; args="$(last_call | cut -f2)"
[ "$RC" -eq 0 ] && [ "$name" = "tortoise_graph_overview" ] && [ "$args" = '{"section": "pointkinds"}' ] \
  && pass "stats calls tortoise_graph_overview(section=\"pointkinds\") — tortoise_list_pointkinds and tortoise_overview are RETIRED" \
  || fail "stats called '$name' $args (rc=$RC) — tortoise_list_pointkinds and tortoise_overview are retired; the advertised handler is tortoise_graph_overview"
# ⛔ SEARCH GOT NO PER-VERB ASSERTION AT ALL (#3374 review P2). health and stats each pinned their
# handler AND arguments, but the client's most-used READ verb was covered only by the log-level
# membership arm below — and that arm's non-vacuity guard accepts ANY non-empty call log. Measured: a
# mutant making `search` return 0 without calling the server left the whole suite at `OK: 25 arms`,
# exit 0, because `evidence`/`decision` still wrote 2 records. A verb may not be asserted only by a
# neighbouring verb's traffic.
mode ok
call search 'attestation staleness'
name="$(last_call | cut -f1)"; args="$(last_call | cut -f2)"
[ "$RC" -eq 0 ] && [ "$name" = "tortoise_search_knowledge" ] \
  && case "$args" in *'attestation staleness'*) true ;; *) false ;; esac \
  && pass "search calls tortoise_search_knowledge with the query it was given (#11609 RETIRED tortoise_search)" \
  || fail "search called '$name' $args (rc=$RC) — tortoise_search is RETIRED; the advertised single search door is tortoise_search_knowledge"

echo "== the canonical ONTOLOGY §5 write kinds (#4406)"
# ⛔ WHAT THIS SECTION EXISTS FOR. The client wrote `pointKind: "evidence"` (NOT in §5's Point Kind
# Vocabulary) and `pointKind: "decision"` (a LEGACY write-compat Point kind — a decision is an
# `:Event {eventKind: "decision"}`), and every write on a cut-over hosted graph answered
# `refusal='write_failed'`. The arms below pin the CANONICAL shapes: `statement`, an `:Event`, the
# NAND polarity, and `selectedIn` pointing AT the decision.
mode ok
call evidence 'measured 7 things' --pred refutes --to pt_target
wire --relation refutes --from-id pt_abc --target-id pt_target --operator
[ "$WIRE_RC" -eq 0 ] && pass "evidence --pred refutes links the finding with the MEANING as relation (operator arm, no conflicting 'semantics', no stated direction) — so a refutation cannot be recorded as support" \
  || fail "evidence --pred refutes did not produce the operator-arm property ($WIRE_WHY): naming a client-derived IMPL/NAND is a second copy of the server's table, and a STATED direction outranks the meaning — either way drift there is a silently inverted edge (log: $(tail -1 "$TMP/calls.jsonl"))"
# ⛔ THE CHECKER ITSELF NEEDS CONTROLS, OR IT IS THE SAME DEFECT ONE LEVEL DOWN (review cycle 9).
# `link_wire.py` is where EVERY link verdict in this file comes from, and its two guards were added in
# cycle 8 with no mutant: deleting either left the suite at `OK` with 0 reds. This suite already
# applies that rule to `check-emitted-tools.py` and to the argument checker; the checker the arms now
# depend on is no different.
# ⚠️ And the mutant must isolate the guard it names: an earlier version of this control ALSO failed the
# endpoint VALUE check, so deleting the complement guard stayed green — a control that passes for the
# wrong reason pins nothing. The file below carries the CORRECT target_ids plus a stray to_id, so the
# complement is the only thing that can refuse it.
printf '%s\n' '{"method":"tools/call","params":{"name":"tortoise_link_entities","arguments":{"relation":"supports","from_id":"pt_abc","to_id":"pt_elsewhere","target_ids":["pt_target"],"operator":true}}}' > "$TMP/wire-both.jsonl"
python3 "$LINKWIRE" "$TMP/wire-both.jsonl" --relation supports --target-id pt_target --operator >/dev/null 2>&1
_wire_rc=$?
[ "$_wire_rc" -eq 1 ] \
  && pass "…and the checker CATCHES a call carrying BOTH endpoint keys — the door prefers target_ids and silently drops to_id, so the edge lands where the arm did not assert" \
  || fail "link_wire accepted a call carrying to_id AND target_ids (rc=$_wire_rc, want 1) — a link to the LIST's endpoint would be certified as the one the arm asked about"
printf '%s\n' '{"method":"tools/call","params":{"name":"tortoise_link_entities","arguments":{"relation":"selectedIn","from_id":"pt_opt","to_id":"ev_abc","target_ids":["ev_abc"]}}}' > "$TMP/wire-both-plain.jsonl"
python3 "$LINKWIRE" "$TMP/wire-both-plain.jsonl" --relation selectedIn --from-id pt_opt --to-id ev_abc --plain >/dev/null 2>&1
_wire_rc=$?
[ "$_wire_rc" -eq 1 ] \
  && pass "…from the PLAIN side too — a stray target_ids beside a to_id would let the door write the list's endpoint" \
  || fail "link_wire accepted a plain call carrying to_id AND target_ids (rc=$_wire_rc, want 1)"
python3 "$LINKWIRE" "$TMP/wire-both.jsonl" --relation supports --targt-id pt_target >/dev/null 2>&1
_wire_rc=$?
[ "$_wire_rc" -eq 2 ] \
  && pass "…and an unknown option is exit 2 — a typo'd arm flag drops that assertion, and a dropped assertion must never read as green" \
  || fail "link_wire accepted an unknown option (rc=$_wire_rc, want 2) — an arm would silently check less than it says"
# ⛔ THE `semantics` TOLERANCE IS THE OPERATOR ARM'S ALONE (review cycle 19, P2). The checker used to
# accept an EQUAL `semantics` on BOTH arms, so a plain call carrying the field was certified while
# `mcp_server.tortoise_link_entities` answers it with "`semantics` is the OPERATOR arm's meaning
# argument … On the relation-decided arm the RELATION itself is the meaning" — a guard's FALSE PASS,
# and on the decision path the `:Event` is created BEFORE the link, so that call leaves the orphan.
# Both halves are pinned: the plain arm REFUSES the field, the operator arm still tolerates an equal one.
printf '%s\n' '{"method":"tools/call","params":{"name":"tortoise_link_entities","arguments":{"relation":"selectedIn","from_id":"pt_opt","to_id":"ev_abc","semantics":"selectedIn"}}}' > "$TMP/wire-sem-plain.jsonl"
python3 "$LINKWIRE" "$TMP/wire-sem-plain.jsonl" --relation selectedIn --from-id pt_opt --to-id ev_abc --plain >/dev/null 2>&1
_wire_rc=$?
[ "$_wire_rc" -eq 1 ] \
  && pass "…and a PLAIN call carrying \`semantics\` is a violation even when it equals the relation — the door refuses the field outright on that arm, so the checker must not certify the call" \
  || fail "link_wire accepted a plain call carrying semantics (rc=$_wire_rc, want 1) — that call does not land, and on the decision path the :Event is already created"
printf '%s\n' '{"method":"tools/call","params":{"name":"tortoise_link_entities","arguments":{"relation":"supports","from_id":"pt_abc","target_ids":["pt_target"],"operator":true,"semantics":"supports"}}}' > "$TMP/wire-sem-op.jsonl"
python3 "$LINKWIRE" "$TMP/wire-sem-op.jsonl" --relation supports --target-id pt_target --operator >/dev/null 2>&1
_wire_rc=$?
[ "$_wire_rc" -eq 0 ] \
  && pass "…while the OPERATOR arm still tolerates an EQUAL \`semantics\` — the door refuses only a CONFLICTING one there, so an inert equivalent must not redden 8 arms" \
  || fail "link_wire refused an operator call whose semantics EQUALS the relation (rc=$_wire_rc, want 0) — the relaxation that stopped an inert equivalent reddening the suite is gone"
# ⛔ AND THE WHOLE VOCABULARY IS DRIVEN, because both refusals are CLOSED lists and a spelling missing
# from them is a hard error for a real caller. The polarity used to be a two-word blacklist, so `opposes`
# (a documented alias of `mutuallyExclusive` in `pack_registry`'s TRANSITION table) was written IMPL —
# SUPPORT for a contradiction — and `mutuallySupportive` had no arm at all, so mutating it kept this
# suite green (measured, reviews 4 and 5).
# ⛔ AND THE TABLE IS THE DOOR'S OWN FOLD SET, NOT JUST THE POLARITY OWN (review cycle 7, P1):
# `pack_registry.SEMANTICS_MECHANISMS` has NINE rows, and this arm drove five. The other four
# (`addresses`, `causes`, `dependsOn`, `hasPart`, `produces`) fold at the door and every one of them
# LANDED on main, so a narrower client vocabulary REFUSED capability the verb had — at exit 2, with
# the false reason "the mechanism cannot be derived from it". One arm drives the whole table.
# `opposes` must be CANONICALISED, because the door folds only the canonical meaning and would refuse
# the alias as an op_type after the node existed.
for pair in supports:supports mutuallySupportive:mutuallySupportive refutes:refutes \
            mutuallyExclusive:mutuallyExclusive opposes:mutuallyExclusive \
            addresses:addresses causes:causes dependsOn:dependsOn hasPart:hasPart produces:produces; do
  _spelling="${pair%%:*}"; _want="${pair##*:}"
  mode ok
  call evidence 'measured 5 things' --pred "$_spelling" --to pt_target
  wire --relation "$_want" --from-id pt_abc --target-id pt_target --operator
  [ "$WIRE_RC" -eq 0 ] && pass "evidence --pred $_spelling sends the canonical meaning '$_want' as relation — the client names the meaning, the server owns the mechanism" \
    || fail "evidence --pred $_spelling did not send relation='$_want' ($WIRE_WHY): a meaning the door folds must never be refused, and an alias the door cannot fold reaches _create_operator as an op_type and is refused AFTER the node was created"
done
# ⛔ AND THE MEANINGS §8 GIVES **NO** MECHANISM ARE REFUSED WITH THE TRUE REASON (review cycle 7).
# `related`/`transacts`/`ownedBy`/`managedBy` are STRUCTURAL — §8 gives them `-`, so no IMPL/NAND
# operator can carry them — and `holds`/`funds` are RETIRED spellings whose canonical meanings are two
# of those. Refused before the write, with the canonical word named, never guessed into a polarity.
for _structural in related transacts ownedBy managedBy holds funds realises serves access; do
  mode ok
  call evidence 'measured 5 things' --pred "$_structural" --to pt_target
  [ "$RC" -eq 2 ] && grep -q 'NO mechanism' <<<"$ERR" && [ ! -s "$TMP/calls.jsonl" ] \
    && pass "evidence --pred $_structural is REFUSED with the true reason (§8 gives it no mechanism) and writes NOTHING" \
    || fail "evidence --pred $_structural exited $RC with '${ERR}' and $(grep -c '"tools/call"' "$TMP/calls.jsonl") call(s) — want exit 2, the NO-mechanism reason, and an empty log (a structural relation is not a finding, and a guessed polarity is an inverted edge)"
done
# ⛔ `access` IS THE ONE STRUCTURAL MEANING WHOSE GENERIC-DOOR REMEDY DOES NOT EXIST (review cycle 16).
# Every generic edge door refuses a bare `access` (`pack_registry.bare_edge_refusal`: it carries a
# QUALIFIER and those doors have no qualifier parameter), so the sentence the other six get — "write it
# with the plain-edge call" — names a call that cannot perform it, contradicting this file's own
# allow-list header one section up ("it must not write it bare … lands on the RELATION RECORD").
mode ok
call evidence 'measured 5 things' --pred access --to pt_target
[ "$RC" -eq 2 ] && grep -q 'QUALIFIER' <<<"$ERR" && grep -q 'RELATION RECORD' <<<"$ERR" && ! grep -q 'write it with .tortoise_link_entities' <<<"$ERR" \
  && pass "evidence --pred access refuses with the PERFORMABLE remedy (a QUALIFIER only a relation record carries), not the plain-edge call the door itself refuses" \
  || fail "evidence --pred access exited $RC with '${ERR}' — want exit 2 naming the qualifier / relation-record path and NOT prescribing the generic door it cannot use"
# ⛔ AND `transacts` IS THE SECOND MEMBER THAT REMEDY CANNOT PERFORM (review cycle 20, P1). It is
# absent from the writer's own `_VALID_EDGE_PREDICATES`, so `create_edge` answers `Unknown predicate`.
# Prescribing the plain-edge door sent the caller into a second refusal with nowhere to go. Pinned as
# the ABSENCE of that prescription plus the accurate path — the property, not the prose.
for _t in transacts funds; do
  mode ok
  call evidence 'measured 5 things' --pred "$_t" --to pt_target
  [ "$RC" -eq 2 ] && grep -q 'RELATION RECORD' <<<"$ERR" && ! grep -q 'write it with .tortoise_link_entities' <<<"$ERR" \
    && pass "evidence --pred $_t refuses without prescribing the plain-edge door that answers 'Unknown predicate' for it — the remedy names the channel that can write it" \
    || fail "evidence --pred $_t exited $RC with '${ERR}' — want exit 2, no plain-edge prescription, and the relation-record path: a remedy the door refuses sends the caller into a second refusal"
done
# ⛔ A REPEATED FLAG IS A REFUSAL, NOT LAST-ONE-WINS (review cycle 16). The second `--to` overwrote the
# first and a second `--pred` overwrote the stated meaning, both at exit 0 — an edge the caller asked
# for, or a stated polarity, dropped silently. That is the class this loop refuses for every other
# spelling, and the sibling parser already refuses a second positional rather than picking one.
for _dup in "--to pt_one --to pt_two" "--pred refutes --pred supports"; do
  for _verb in evidence decision; do
    mode ok
    call "$_verb" 'MEASURED: 42 things' $_dup
    [ "$RC" -eq 2 ] && grep -q 'given twice' <<<"$ERR" && [ ! -s "$TMP/calls.jsonl" ] \
      && pass "$_verb with a repeated flag exits 2 and writes NOTHING (a second value never silently discards the first)" \
      || fail "$_verb '…' $_dup exited $RC with '${ERR}' and $(grep -c '"tools/call"' "$TMP/calls.jsonl") call(s) — want exit 2, a 'given twice' reason, and an empty log: last-one-wins dropped a requested edge at exit 0"
  done
done
# ⛔ AND AN UNKNOWN FLAG IS REFUSED ON THE WRITE VERBS TOO (review cycle 6, P1). This loop used to fold
# every unrecognised token into the CLAIM, so `--prd refutes` wrote the text "… --prd refutes" and linked
# it with the DEFAULT `supports`: a contradiction recorded as SUPPORT at exit 0 — the exact class
# `_EVIDENCE_PRED_MEANING` exists to prevent, one typo away. `get`/`search` already refused this input.
for _bad in --prd --pred=refutes --to=pt_target; do
  for _verb in evidence decision; do
    mode ok
    call "$_verb" 'MEASURED: 5 things' "$_bad" refutes --to pt_target
    [ "$RC" -eq 2 ] && [ ! -s "$TMP/calls.jsonl" ] \
      && pass "$_verb with the unknown flag $_bad exits 2 and writes NOTHING (a typo never becomes part of the claim, nor a silently default predicate)" \
      || fail "$_verb '…' $_bad … exited $RC and called the server ($(grep -c '"tools/call"' "$TMP/calls.jsonl") call(s)) — the flag was folded into the TEXT and the default predicate was used"
  done
done
# ⛔ AND THE WHOLE DASH CLASS, NOT JUST THE `--` PREFIX (review cycle 7). The guard tested `--` + an
# ALNUM, so three more spellings went through SILENTLY: `-to` / `---to` were folded into the CLAIM
# while their edge was never written (exit 0 — a finding reporting itself as linked), and a bare `--`
# went in as text. The rule is now on the DASH, so no spelling of a known flag can become prose.
for _bad in -to -pred ---to ---pred -to=pt_target; do
  for _verb in evidence decision; do
    mode ok
    call "$_verb" 'MEASURED: 5 things' "$_bad" pt_target
    [ "$RC" -eq 2 ] && [ ! -s "$TMP/calls.jsonl" ] \
      && pass "$_verb with the misspelled flag $_bad exits 2 and writes NOTHING" \
      || fail "$_verb '…' $_bad … exited $RC and called the server — the token was folded into the CLAIM while its edge was never written (a finding that reports itself as linked)"
  done
done
# ⛔ A BARE `--` ENDS THE FLAGS (POSIX), so a caller can write prose that starts with a dash. It used
# to be folded into the claim, which made the terminator itself text.
mode ok
call evidence 'MEASURED: 7 things' --to pt_target -- 'a -5 delta matters'
[ "$RC" -eq 0 ] \
  && pass "a bare -- ends the flags: the prose after it is recorded, dashes and all" \
  || fail "evidence with '--' before prose exited $RC (want 0) — the terminator is not honoured (stderr: $ERR)"
python3 - "$TMP/calls.jsonl" <<'PY' && pass "…and the claim is the VERBATIM tail (no flag-shaped token stripped, no ' --' injected)" \
  || fail "the claim written after '--' is not the verbatim tail (log: $(head -1 "$TMP/calls.jsonl"))"
import json, sys
name = ""
for line in open(sys.argv[1]):
    b = json.loads(line)
    p = b.get("params") or {}
    if b.get("method") == "tools/call" and p.get("name") == "tortoise_create_entity":
        name = (p.get("arguments") or {}).get("name") or ""
sys.exit(0 if name.endswith("a -5 delta matters") and "--" not in name else 1)
PY
wire --relation supports --from-id pt_abc --target-id pt_target --operator
[ "$WIRE_RC" -eq 0 ] && pass "…and the edge is still written, so ending the flags never drops the link" \
  || fail "the '--' invocation lost its edge ($WIRE_WHY)"
# ⛔ AND THE `--type` VALUE, WHICH IS THE SAME DEFECT ONE FIELD OVER (review cycle 8): the token guard
# refused a dash-led FLAG, but the flag's own VALUE was only checked against `--`, so
# `search 'x' --type -t event` exited 0 having sent `{entity_type: "-t", query: "x event"}` — a mistyped
# flag became a FILTER and its leftover joined the QUERY. `get` takes the same flag.
for _verb in search get; do
  for _bad in -t --nope; do
    mode ok
    # `search`/`get` both take `--type VALUE` as the LAST argument here: a trailing positional would
    # refuse on the OLD guard too ("get takes ONE id"), so the arm would not discriminate the fix.
    call "$_verb" x --type "$_bad"
    [ "$RC" -eq 2 ] && [ ! -s "$TMP/calls.jsonl" ] \
      && pass "$_verb with a dash-led --type VALUE ($_bad) is refused with exit 2 and calls NOTHING" \
      || fail "$_verb --type $_bad exited $RC and called the server ($(grep -c '"tools/call"' "$TMP/calls.jsonl") call(s)) — the value was used as a filter"
  done
done
# …and the leftover token, which is the second half of the same defect: it joined the QUERY.
mode ok
call search 'attestation staleness' --type -t event
[ "$RC" -eq 2 ] && [ ! -s "$TMP/calls.jsonl" ] \
  && pass "…and the token after a dash-led --type value does not become part of the query either" \
  || fail "search --type -t event exited $RC with $(grep -c '"tools/call"' "$TMP/calls.jsonl") call(s) — a mistyped flag became a FILTER and its tail joined the QUERY (an unfiltered answer reported as a filtered one)"
# ⛔ AND `get`'s HALF OF THE DASH RULE (review cycle 8): reverting that guard reddened NOTHING, because
# only `search` had arms. `get -t event` made `-t` the ID — a not-found answer for a malformed command.
mode ok
call get -t
[ "$RC" -eq 2 ] && [ ! -s "$TMP/calls.jsonl" ] \
  && pass "get with a dash-led token is refused (exit 2, no call) instead of reading -t as an ID" \
  || fail "get -t exited $RC and called the server ($(grep -c '"tools/call"' "$TMP/calls.jsonl") call(s)) — the flag became the ID, so a mistyped flag reads as 'no such node' and exit 0"
# ⛔ AND THE `--` TERMINATOR MUST WORK ON `get` TOO (review cycle 10). The header tells callers to
# write `--` to end the flags, and the refusals above tell them the same — but `_id_and_type` had no
# `--` branch, so `get -- <id>` exited 2 `unknown flag '--'`: the contract the verb publishes was
# rejected by the verb. A dash-led ID after the terminator is an ID.
mode ok
call get -- pt_abc
[ "$RC" -eq 0 ] && pass "get -- <id> reaches the node — the documented terminator ends the flags on the read verb too" \
  || fail "get -- pt_abc exited $RC (want 0) with $(grep -c '"tools/call"' "$TMP/calls.jsonl") call(s) — the verb refuses the terminator its own refusals prescribe (stderr: $ERR)"
[ "$(last_call | cut -f2)" = '{"id": "pt_abc", "type": "point"}' ] \
  && pass "…and the id after the terminator is the ID — not folded into an unknown flag or dropped" \
  || fail "get -- pt_abc passed $(last_call | cut -f2) — the terminator consumed or corrupted the id"
# ⛔ THE TERMINATOR IS TWO DIFFERENT THINGS AND ONLY ONE IS A REFUSAL (review cycle 11). `get <id> --`
# is a redundant-but-legal spelling (`search x --` is accepted), so refusing it blamed a VALID id for
# a legal form. `get A -- B` is the dangerous one: the server answers about B while the caller named A
# — a WRONG ANSWER at exit 0, the false-PASS class. Deleting the branch's guards reddened NOTHING
# before these two arms (measured: 0 reds of 134, and `get pt_a -- pt_b` read pt_b at exit 0).
mode ok
call get pt_abc --
[ "$RC" -eq 0 ] && pass "a bare TRAILING terminator is a no-op on get — it must not blame a valid id for a legal spelling" \
  || fail "get pt_abc -- exited $RC (want 0) — a trailing '--' was read as a second id, so the caller is told their correct id is malformed (stderr: $ERR)"
mode ok
call get pt_a -- pt_b
[ "$RC" -eq 2 ] && [ ! -s "$TMP/calls.jsonl" ] \
  && pass "a SECOND id after the terminator is refused with no call — the server must never answer about pt_b when the caller named pt_a" \
  || fail "get pt_a -- pt_b exited $RC and called the server ($(grep -c '"tools/call"' "$TMP/calls.jsonl") call(s)) — the second id silently replaced the first, i.e. an answer about a node the caller did not ask for"

# ⛔ AN UNPLACEABLE MEANING IS A LOUD REFUSAL, NOT A GUESS: `refute` is a typo, and a client that
# guesses IMPL writes support for a contradiction. The empty log is the assertion (no node created).
mode ok
call evidence 'measured 3 things' --pred refute --to pt_target
[ "$RC" -eq 2 ] && pass "evidence --pred <a meaning the client cannot place> is REFUSED with exit 2 before anything is written" \
  || fail "evidence --pred refute exited $RC (want 2) — an unplaceable meaning was guessed into a mechanism (stderr: $ERR)"
[ ! -s "$TMP/calls.jsonl" ] \
  && pass "…and wrote NOTHING — an unplaceable polarity never reaches the server" \
  || fail "the refused evidence STILL called the server ($(grep -c '"tools/call"' "$TMP/calls.jsonl") tools/call(s))"
# ⛔ ONE INVOCATION, TWO ASSERTIONS, ONE ARM — create AND link are the same behaviour here (`decision
# --to` is a decision PLUS its selection), and a suite that asserts them separately lets a half-landed
# pair pass (the Event written, nothing selecting it). `ev_abc` is what the stub's `:Event` reply calls
# the node: the client must read `eventId`, because a regex for `"id"` answers "no id" on an Event and
# the edge would never be written (#4406).
mode ok
call decision 'DECIDED: 9 measured things' --to pt_opt
python3 - "$TMP/calls.jsonl" <<'PY' && pass "decision writes an :Event {eventKind:decision, status:live, startedAt} with the eventId on stdout (the edge is asserted by the next arm, so a half-landed pair cannot pass as one arm)" \
  || fail "decision did not write the canonical :Event: an :Event {eventKind:\"decision\", status:\"live\", startedAt} with its eventId readable. A legacy pointKind=decision point fails every hosted write, and a missing/!eventId read drops the selection edge silently (log: $(tail -2 "$TMP/calls.jsonl"))"
import json, sys
created = None
for line in open(sys.argv[1]):
    b = json.loads(line)
    p = b.get("params") or {}
    if b.get("method") != "tools/call":
        continue
    if p.get("name") == "tortoise_create_entity":
        created = p.get("arguments") or {}
props = (created or {}).get("props") or {}
ok_created = ((created or {}).get("type") == "event"
              and props.get("eventKind") == "decision"
              and props.get("status") == "live"
              and bool((props.get("startedAt") or "").strip()))
sys.exit(0 if ok_created else 1)
PY
wire --relation selectedIn --from-id pt_opt --to-id ev_abc --plain
[ "$WIRE_RC" -eq 0 ] && pass "…and links (pt_opt)-[:selectedIn]->(the decision) by its eventId — a PLAIN pair edge, no carrying operator" \
  || fail "decision's selection edge is not the plain pair edge ONTOLOGY §3.9 promises ($WIRE_WHY) — the pair points AT the decision, and 'operator'/'semantics' belong to the operator writer"
# The FIRST reply on stdout is the created node (the `--to` link reply follows it), so the arm reads
# line 1 rather than pretending the verb prints one document for a two-call write.
printf '%s\n' "$OUT" | head -1 | python3 -c 'import json,sys; d=json.load(sys.stdin); sys.exit(0 if (d.get("node") or {}).get("eventId")=="ev_abc" else 1)' 2>/dev/null \
  && pass "…and the created :Event is on stdout with its eventId in the node wrapper, so a caller can link to what it wrote" \
  || fail "decision's first stdout reply is not the created :Event (got: $(printf '%s' "$OUT" | head -c 120)) — a lane then reports a decision whose id it cannot read"
mode ok
call decision 'DECIDED: 3 options weighed' --pred consideredIn --to pt_opt
wire --relation consideredIn --from-id pt_opt --to-id ev_abc --plain
[ "$WIRE_RC" -eq 0 ] && pass "decision --pred consideredIn writes (pt_opt)-[:consideredIn]->(the decision) — the MENU edge, a plain pair edge pointing AT the decision" \
  || fail "decision --pred consideredIn did not write the menu edge ($WIRE_WHY) — ONTOLOGY §3.9 makes the pair point AT the decision, so the direction is part of the contract"
# ⛔ THE DIRECTION IS DELIBERATELY ABSENT (#4406). A stated one-way token OUTRANKS the meaning that
# resolves it (sdk._declares_direction / live.is_default_direction), so the old hardcoded
# `unidirectional` recorded a MUTUAL relation one-way, inverted `produces` (`<-` in §8) and gave the
# neutral `related` (`-`) a direction. Absence is what makes ONTOLOGY §8's table authoritative — and
# with the MEANING as `relation`, the server derives BOTH the mechanism and (absent a token) the
# direction, so the client states neither.
mode ok
call evidence 'measured 5 things' --pred mutuallyExclusive --to pt_target
wire --relation mutuallyExclusive --from-id pt_abc --target-id pt_target --operator
[ "$WIRE_RC" -eq 0 ] && pass "evidence --pred mutuallyExclusive sends relation=\"mutuallyExclusive\" with NO stated direction, so §8's <-> is entirely the server's to resolve" \
  || fail "evidence --pred mutuallyExclusive got the operator arm wrong ($WIRE_WHY): a stated one-way token outranks the meaning and stores a MUTUAL relation as a one-way flow, and a conflicting 'semantics' is refused by the door (log: $(tail -1 "$TMP/calls.jsonl"))"
# ⛔ A STRUCTURAL PREDICATE GOES SOURCE → TARGET (the decision is what produces / is about the node),
# the opposite direction from the decision pair. This arm exists because that branch had NO recorded
# tools/call at all, so its arguments were proven only by reading the code.
mode ok
call decision 'DECIDED: 3 measured things' --pred produces --to pt_out
wire --relation produces --from-id ev_abc --to-id pt_out --plain
[ "$WIRE_RC" -eq 0 ] && pass "decision --pred produces links (the decision)-[:produces]->(pt_out) — a structural predicate runs src -> to" \
  || fail "decision --pred produces did not write the src -> to structural edge ($WIRE_WHY) (log: $(tail -1 "$TMP/calls.jsonl"))"
# ⛔ `performs`/`participatesIn` ARE `Subject -> Event` (§3.5/§3.6), and a decision IS an `:Event` — so
# they run `--to operand -> decision`, the SAME direction as the decision pair, NOT src -> to. Left in
# the generic branch they stored the pair INVERTED at exit 0 (`(decision)-[:performs]->(subject)`),
# and a plain pair edge carries no property, so the pair order IS the fact (review cycle 10).
for _pred in performs participatesIn; do
  mode ok
  call decision "DECIDED: 4 measured things" --pred "$_pred" --to subj_daniel
  wire --relation "$_pred" --from-id subj_daniel --to-id ev_abc --plain
  [ "$WIRE_RC" -eq 0 ] && pass "decision --pred $_pred links (subj_daniel)-[:$_pred]->(the decision) — §3.5/§3.6 rule Subject -> Event, and a decision is an Event" \
    || fail "decision --pred $_pred did not write (subject)-[:$_pred]->(decision) ($WIRE_WHY) — the inverted pair records a decision performing its own actor, at exit 0"
done
# ⛔ AND `aboutEvent` IS THE SAME DIRECTION DEFECT ONE MEMBER OVER (review cycle 13). §3.2 rules
# `aboutEvent` `Point -> Event` and says so in words: "Event is a target only — Events don't
# describe other Events". A decision IS an `:Event`, so the operand POINT describes the decision and
# the generic source→target branch stored it inverted at exit 0.
mode ok
call decision 'DECIDED: 5 measured things' --pred aboutEvent --to pt_described
wire --relation aboutEvent --from-id pt_described --to-id ev_abc --plain
[ "$WIRE_RC" -eq 0 ] && pass "decision --pred aboutEvent links (the point)-[:aboutEvent]->(the decision) — §3.2 rules Point -> Event and an Event is a target ONLY" \
  || fail "decision --pred aboutEvent did not write (point)-[:aboutEvent]->(decision) ($WIRE_WHY) — 'Events don't describe other Events', yet the decision was stored as the describer at exit 0"
# ⛔ A PREDICATE THE LINK DOOR CANNOT WRITE MUST BE REFUSED BEFORE THE EVENT EXISTS. `aboutPoint` is
# valid ONTOLOGY §3.2 vocabulary, but `link_entities`' plain-edge arm validates against `create_edge`'s
# set, which excludes it — so validating after the write created the decision and THEN failed the
# link, leaving an ORPHAN Event on the timeline at exit 4. The empty LOG is the assertion.
mode ok
call decision 'DECIDED: 6 measured things' --pred aboutPoint --to pt_out
[ "$RC" -eq 2 ] && pass "decision --pred aboutPoint is REFUSED with exit 2 before the write (the link door's plain-edge arm cannot write it)" \
  || fail "decision --pred aboutPoint exited $RC (want 2) — the :Event is then created and the link fails after it, orphaning a decision on the timeline"
grep -q 'REFUSED(DECISION-LINK)' <<<"$ERR" \
  && pass "…and NAMES the refusal, listing the predicates the door does accept" \
  || fail "…without naming the refusal (stderr: $ERR)"
[ ! -s "$TMP/calls.jsonl" ] \
  && pass "…and wrote NOTHING — no orphan :Event for a link that could never land" \
  || fail "the refused decision STILL called the server ($(grep -c '"tools/call"' "$TMP/calls.jsonl") tools/call(s)) — a write that reports exit 2 must not leave a node behind"
# ⛔ AND A REFUSAL MUST NOT STATE A FALSEHOOD (review cycle 7). The message said the plain-edge set
# "excludes e.g. `aboutPoint` and `wasDerivedFrom`". `aboutPoint` yes; `wasDerivedFrom` NO — it IS in
# `_VALID_EDGE_PREDICATES`, and what excludes it is `sdk.link_entities` ROUTING it to the derivation
# writer, which stores the pair INVERTED. A refusal that misnames the mechanism sends the caller to a
# remedy that does not exist, so each one is now named for what it actually is.
grep -q 'create_about_edge' <<<"$ERR" && grep -q 'props' <<<"$ERR" && grep -q 'aboutPoint' <<<"$ERR" \
  && pass "…naming the REAL mechanism (only the about-edge writer accepts it) and the REAL remedy (a prop on the event, which this verb does not pass through)" \
  || fail "the aboutPoint refusal does not name its real mechanism and remedy (stderr: $ERR) — 'link it yourself' does not work for a predicate create_edge refuses"
# ⛔ AND A REFUSAL MUST ALSO REFUSE FOR THE RIGHT REASON WHEN THE PREDICATE IS *WRITABLE* (review
# cycle 12). `references` is in `_VALID_EDGE_PREDICATES`, so nothing about the writer refuses it — but
# §3.4 rules it `Source → Event` (`ONTOLOGY.md` :198), and this verb builds every edge FROM the
# operand, so `decision --pred references --to <source>` stored `(decision)-[:references]->(source)`:
# an Event→Source direction §3.4 never declares, at exit 0. The direction is not the fix — an Object
# operand is equally undeclared — so it is refused by name, and the empty log is the assertion.
mode ok
call decision 'DECIDED: 7 measured things' --pred references --to src_doc_1
[ "$RC" -eq 2 ] && [ ! -s "$TMP/calls.jsonl" ] \
  && pass "decision --pred references is REFUSED with exit 2 and no call — §3.4 runs Source → Event, so a decision can only be its TARGET" \
  || fail "decision --pred references exited $RC and called the server ($(grep -c '"tools/call"' "$TMP/calls.jsonl") call(s)) — an Event→Source references edge was stored at exit 0, a direction §3.4 never declares"
grep -q 'Source' <<<"$ERR" && grep -q 'from_id' <<<"$ERR" \
  && pass "…and gives the remedy that keeps the direction: the same call from the SOURCE side" \
  || fail "the references refusal does not name the direction or the from-the-source-side remedy (stderr: $ERR)"
# …and the remedy must be the ANCHORED arm (review cycle 13): the message says the provenance writer
# anchors the edge and then, in its first version, recommended the BARE call — the one `sdk.link_entities`
# documents as minting "no sourceVersion anchor and nothing will add one later". An edge nothing can
# re-read is never stale, so the staleness baseline for that lineage is silently lost.
# ⛔ AND THE SLOT MUST BE A URL (review cycle 14). `from_id` is passed through verbatim as the
# `:Source {url:$url}` MERGE KEY, so a NODE ID in that slot makes the writer AUTO-CREATE
# `(:Source {url: "<node id>", contentHash: ""})` and anchor `sourceVersion` to NULL — exit 0, no
# error, on a fabricated Source with no anchor. That is the exact outcome this sentence exists to
# prevent, and reverting `<source-url>` to `<source-id>` left the suite green until this pin.
grep -q 'entity_label=' <<<"$ERR" && grep -q '<source-url>' <<<"$ERR" \
  && pass "…and names the ANCHORED arm (entity_label) with a URL in the Source slot, not the bare call its own sentence says loses the anchor" \
  || fail "the references remedy omits entity_label or puts a node id in the URL slot, so it recommends a writer that auto-creates a Source with a blank contentHash and anchors sourceVersion to NULL (stderr: $ERR)"
mode ok
call decision 'DECIDED: 3 measured things' --pred wasDerivedFrom --to pt_out
[ "$RC" -eq 2 ] && [ ! -s "$TMP/calls.jsonl" ] \
  && pass "decision --pred wasDerivedFrom is refused before the write (it would be ROUTED to the derivation writer and stored inverted)" \
  || fail "decision --pred wasDerivedFrom exited $RC with $(grep -c '"tools/call"' "$TMP/calls.jsonl") call(s) — want exit 2 and an empty log"
grep -q 'create_derivation' <<<"$ERR" \
  && pass "…naming the route that actually excludes it (create_derivation, which inverts the pair) instead of claiming the vocabulary excludes it" \
  || fail "the wasDerivedFrom refusal does not name create_derivation (stderr: $ERR)"
# ⛔ AND THE FOURTH WRITER REFUSAL, WHICH THE ALLOW-LIST MISSED ONE ROUND AFTER `hasMember` (review
# cycle 9). `access` is in the vocabulary and ALWAYS in the operator's hand, but
# `pack_registry.bare_edge_refusal` refuses it on every door with no qualifier parameter and
# `sdk.link_entities` raises before any writer runs — so accepting it here created the `:Event` and
# refused the link afterwards. The empty LOG is again the assertion.
mode ok
call decision 'DECIDED: 3 measured things' --pred access --to pt_thing
[ "$RC" -eq 2 ] && [ ! -s "$TMP/calls.jsonl" ] \
  && pass "decision --pred access is REFUSED before the write (a bare access is refused by bare_edge_refusal on every generic door — it needs a qualifier only a relation RECORD can carry)" \
  || fail "decision --pred access exited $RC with $(grep -c '"tools/call"' "$TMP/calls.jsonl") call(s) — want exit 2 and an empty log: accepting it created the :Event and refused the link afterwards, the orphan one predicate over"
# …and `realises`/`serves` must STAY accepted: they take no qualifier, so dropping them with `access`
# would be a false block (the narrowed-vocabulary class, cycle 7).
mode ok
call decision 'DECIDED: 3 measured things' --pred serves --to pt_thing
wire --relation serves --from-id ev_abc --to-id pt_thing --plain
[ "$RC" -eq 0 ] && [ "$WIRE_RC" -eq 0 ] \
  && pass "…while decision --pred serves still writes its edge (a structural verb a generic door CAN write)" \
  || fail "decision --pred serves exited $RC / wire rc $WIRE_RC ($WIRE_WHY) — the access removal must not take the qualifier-free #15642 verbs with it"
# ⛔ THE SAME ORPHAN, ONE PREDICATE OVER — AND THE SET WAS WRONG ABOUT IT. `hasMember` IS in
# `_VALID_EDGE_PREDICATES`, so the allow-list accepted it, but `sdk._create_edge` refuses it BY NAME
# and unconditionally (#15195: membership has one writer, `tortoise_choices`). The allow-list is a COPY
# of the writer's vocabulary, and the vocabulary is the wider of the two layers — so the pre-write check
# passed, the `:Event` was created, and the link was refused afterwards. The empty log is the assertion.
mode ok
call decision 'DECIDED: 5 measured things' --pred hasMember --to pt_set
[ "$RC" -eq 2 ] && pass "decision --pred hasMember is REFUSED with exit 2 before the write (the link door refuses a bare hasMember edge by name — #15195)" \
  || fail "decision --pred hasMember exited $RC (want 2) — the :Event is then created and the link is refused after it, orphaning a decision on the timeline"
[ ! -s "$TMP/calls.jsonl" ] \
  && pass "…and wrote NOTHING — a predicate the writer refuses outright never reaches the server" \
  || fail "the refused decision STILL called the server ($(grep -c '"tools/call"' "$TMP/calls.jsonl") tools/call(s)) — the orphan this check exists to prevent, one predicate over"
# ⛔ `--pred` WITH NO `--to` DESCRIBES NOTHING. It used to be validated anyway, and the refusal's own
# remedy ("record the decision alone by omitting `--to`") is literally the call being refused — a
# documented way forward that the same check rejected (measured, review cycle 3).
mode ok
call decision 'DECIDED: 2 measured things' --pred aboutPoint
[ "$RC" -eq 0 ] && pass "decision --pred aboutPoint with NO --to records the decision (an inert predicate must not refuse a decision that links nothing)" \
  || fail "decision --pred aboutPoint with no --to exited $RC (want 0) — the refusal's own remedy is rejected by the refusal (stderr: $ERR)"
python3 - "$TMP/calls.jsonl" <<'PY' && pass "…and wrote EXACTLY the one :Event, with no link call" \
  || fail "the inert-predicate decision did not make exactly one create_entity(event) call (log: $(cat "$TMP/calls.jsonl"))"
import json, sys
calls = [json.loads(l) for l in open(sys.argv[1])]
calls = [c for c in calls if c.get("method") == "tools/call"]
names = [(c.get("params") or {}).get("name") for c in calls]
args = [(c.get("params") or {}).get("arguments") or {} for c in calls]
sys.exit(0 if names == ["tortoise_create_entity"] and args[0].get("type") == "event" else 1)
PY
# ⛔ THE EPISTEMIC HALF OF THE SAME GATE — `aboutPoint` above is caught by the ALLOW-LIST gate, so on
# its own it leaves the epistemic gate unpinned: dropping that gate's `to` guard kept this suite green
# (measured, review cycle 4). `supports` with no `--to` is the refusal's own documented remedy.
mode ok
call decision 'DECIDED: 4 measured things' --pred supports
[ "$RC" -eq 0 ] && pass "decision --pred supports with NO --to records the decision (the epistemic gate is inert without a link too)" \
  || fail "decision --pred supports with no --to exited $RC (want 0) — the remedy the refusal names is rejected by the refusal (stderr: $ERR)"
python3 - "$TMP/calls.jsonl" <<'PY' && pass "…and made exactly one create_entity(event) call, with ZERO link calls" \
  || fail "the inert epistemic-predicate decision did not make exactly one create_entity(event) call (log: $(cat "$TMP/calls.jsonl"))"
import json, sys
calls = [json.loads(l) for l in open(sys.argv[1])]
calls = [c for c in calls if c.get("method") == "tools/call"]
names = [(c.get("params") or {}).get("name") for c in calls]
sys.exit(0 if names == ["tortoise_create_entity"] else 1)
PY
# ⛔ THE SAME RULE ON THE EVIDENCE VERB, WHICH DID NOT HAVE IT (review cycle 17). `--pred` describes the
# EDGE, so with no `--to` there is no operator to place and nothing can be refused "AFTER the point
# existed" — yet the evidence arm validated unconditionally, refusing a claim-only write for a reason
# that was false about that shape, and the wrapper's usage header advertises the two flags as
# independent (`evidence 'MEASURED: …' [--to ID] [--pred <meaning>]`). Structural meaning, deliberately:
# it is the branch the old check refused.
mode ok
call evidence 'MEASURED: 7 measured things' --pred related
[ "$RC" -eq 0 ] && pass "evidence --pred related with NO --to writes the claim (an inert predicate cannot refuse a write that links nothing)" \
  || fail "evidence --pred related with no --to exited $RC (want 0) — a flag describing no edge refused the write (stderr: $ERR)"
python3 - "$TMP/calls.jsonl" <<'PY' && pass "…and made EXACTLY one create_entity(point) call, with ZERO link calls" \
  || fail "the inert-predicate evidence call did not make exactly one create_entity(point) call (log: $(cat "$TMP/calls.jsonl"))"
import json, sys
calls = [json.loads(l) for l in open(sys.argv[1])]
calls = [c for c in calls if c.get("method") == "tools/call"]
names = [(c.get("params") or {}).get("name") for c in calls]
args = [(c.get("params") or {}).get("arguments") or {} for c in calls]
sys.exit(0 if names == ["tortoise_create_entity"] and args[0].get("type") == "point" else 1)
PY
# ⛔ `created: false` IS A DROPPED EDGE, NOT AN ANSWER. The plain-edge writer returns it for an
# endpoint it cannot resolve, with `isError: false` — so a client that prints the reply and exits 0
# reports a linked finding/decision that points at nothing, and (for `selectedIn`) the SDK has already
# stamped the decision concluded. Half-landed writes must be loud.
mode link_dropped
call decision 'DECIDED: 2 measured things' --to pt_nope
[ "$RC" -eq 4 ] && pass "a link the door reports as created:false FAILS the verb (exit 4) instead of being printed as one that landed" \
  || fail "decision --to exited $RC (want 4) — 'created: false' was reported as a landed link (stdout: $(printf '%s' "$OUT" | head -c 120))"
grep -q 'GRAPH-LINK-DROPPED' <<<"$ERR" \
  && pass "…and NAMES it: GRAPH-LINK-DROPPED, saying the node was created but the edge was not" \
  || fail "…without naming the dropped edge (stderr: $ERR)"
# ⛔ AND THE DECISION MAY ALREADY BE CONCLUDED. For `selectedIn`, the SDK stamps `endedAt` on the
# decision BEFORE it attempts the edge and echoes that stamp as `concluded` — so the half-landed write
# can be a FINISHED decision that selected nothing. The client already holds the datum; a caller who
# re-links later must not have to discover it from a `status: live` + `endedAt` they were never told.
mode link_dropped_concluded
call decision 'DECIDED: 2 measured things' --to pt_nope
grep -q 'concluded' <<<"$ERR" \
  && pass "…and says the decision was ALSO stamped concluded, when the reply echoes it" \
  || fail "the dropped-link refusal is silent about 'concluded' (stderr: $ERR) — a finished decision that selected nothing reads as a live one"

# ⛔ THE ORPHAN ARM. `#15147` §4: reasons never hang off a decision. The refusal must happen BEFORE
# `tortoise_create_entity` — validating after it leaves an ORPHAN Event on the timeline for every
# refused call, i.e. an exit 2 that still mutated the graph. So this arm asserts the empty LOG, not
# merely the exit code: a refused verb that already wrote has done the thing it refused to do.
mode ok
call decision 'DECIDED: 4 measured things' --to pt_opt --pred supports
[ "$RC" -eq 2 ] && pass "decision --pred supports is REFUSED with exit 2 (an epistemic predicate is not how an option relates to a decision)" \
  || fail "decision --pred supports exited $RC (want 2) — a reason is then attached to a decision, the shape #15147 §4 rules out"
grep -q 'REFUSED(DECISION-LINK)' <<<"$ERR" \
  && pass "…and NAMES the refusal: REFUSED(DECISION-LINK), with the predicates that are correct instead" \
  || fail "…without naming the refusal (stderr: $ERR)"
[ ! -s "$TMP/calls.jsonl" ] \
  && pass "…and wrote NOTHING: 0 calls reached the server, so no ORPHAN :Event is left on the timeline by a refused call" \
  || fail "the refused decision STILL called the server ($(grep -c '"tools/call"' "$TMP/calls.jsonl") tools/call(s)) — a refusal that creates the node it refused to link is a write that reports exit 2"
# ⛔ THE SAME GATE, EXERCISED THROUGH AN ALIAS — AND IT MUST GIVE the EPISTEMIC reason. The decision
# gate hardcoded four names while the evidence arm used `_EVIDENCE_PRED_MECHANISM` (which also knows
# `opposes`, an alias of `mutuallyExclusive`), so `opposes` was caught by the ALLOW-LIST instead and
# told it "is not a predicate the link door can write" — steering the caller to `related` rather than
# the real menu, `selectedIn`/`consideredIn`. Two lists of one vocabulary, disagreeing.
mode ok
call decision 'DECIDED: 4 measured things' --pred opposes --to pt_opt
[ "$RC" -eq 2 ] && grep -q 'is an epistemic predicate' <<<"$ERR" \
  && pass "decision --pred opposes is refused AS AN EPISTEMIC PREDICATE (the alias resolves to the same refusal, not to 'not writable')" \
  || fail "decision --pred opposes exited $RC with stderr '${ERR}' — want exit 2 and the epistemic refusal: one meaning must not have two different reasons"
[ ! -s "$TMP/calls.jsonl" ] \
  && pass "…and wrote NOTHING — the alias is refused before the :Event exists, like the canonical spelling" \
  || fail "the refused decision --pred opposes STILL called the server ($(grep -c '"tools/call"' "$TMP/calls.jsonl") tools/call(s)) — a refusal that already wrote is the bypass this gate exists to close"

echo "== the read verbs reach the canonical shapes (#4406)"
mode ok
call get ev_abc --type event
name="$(last_call | cut -f1)"; args="$(last_call | cut -f2)"
[ "$RC" -eq 0 ] && [ "$name" = "tortoise_get_entity" ] && [ "$args" = '{"id": "ev_abc", "type": "event"}' ] \
  && pass "get <id> --type event reads an :Event — the verb that WRITES a decision can read it back" \
  || fail "get --type event called '$name' $args (rc=$RC) — type was HARDCODED to \"point\", so a canonical :Event decision answered {} (not found) for a node standing right there"
printf '%s' "$OUT" | python3 -c 'import json,sys; sys.exit(0 if json.load(sys.stdin).get("eventId")=="ev_abc" else 1)' 2>/dev/null \
  && pass "…and PRINTS the event on stdout" \
  || fail "get --type event's stdout is not the event (got: $(printf '%s' "$OUT" | head -c 120))"
mode ok
call search 'attestation staleness' --type event
args="$(last_call | cut -f2)"
case "$args" in *'"entity_type": "event"'*) true ;; *) false ;; esac \
  && pass "search <text> --type event passes entity_type to tortoise_search_knowledge (:Event decisions are searchable)" \
  || fail "search --type event did not pass entity_type (args: $args) — search omitted the filter entirely, so decisions written as :Event were invisible to the graph mandate's read verb"
mode ok
call search 'attestation staleness'
args="$(last_call | cut -f2)"
case "$args" in *entity_type*) false ;; *) true ;; esac \
  && pass "…and a BARE search still omits entity_type, so its answer stays byte-compatible with every lane already parsing it" \
  || fail "a bare search sent entity_type (args: $args) — the filter must only ride an explicit --type"
# ⛔ `residency: "not-hot"` IS A DICT, so the `{}` not-found arm above walked straight past it (#13093):
# the server's record leg answers a cold cache with this verdict when nobody who could see the node
# was consulted. Printing it is a "found it" for a node nobody looked up.
mode not_hot
call get ev_nope --type event
[ "$RC" -eq 4 ] && pass "get on a residency=\"not-hot\" answer exits 4 — a cold-cache verdict is NOT the node" \
  || fail "a residency=\"not-hot\" answer exited $RC (must be 4): the verdict is a non-empty dict, so a mistyped id reads as 'here is your node' with a fake id on stdout"
grep -q 'GRAPH-EMPTY-RESULT' <<<"$ERR" \
  && pass "…and says GRAPH-EMPTY-RESULT, not a silent success" \
  || fail "…without naming the empty result (stderr: $ERR)"
[ -z "$OUT" ] && pass "…and prints NOTHING on stdout" \
  || fail "…but printed a payload on stdout: $(printf '%s' "$OUT" | head -c 120)"

# ⛔ AND A DEFAULT THE CALLER NEVER CHOSE MUST NOT IMITATE A MISSING NODE (review cycle 6, P2).
# `type` defaults to `point`, and the server dispatches that to the POINT door — so `get <eventId>`
# on a decision this client just wrote answers `{}` and the refusal said "nothing matched": a FALSE
# statement about a node standing right there, whose only problem was that the default excluded it.
# Both directions are asserted: the hint appears when the type was IMPLICIT, and NOT when the caller
# named a type and the node genuinely is not there (a hint there would be noise, and noise in a
# refusal is how a real remedy stops being read).
mode empty
call get pt_x
[ "$RC" -eq 4 ] && grep -q 'type event' <<<"$ERR" \
  && pass "get <id> with NO --type names the remedy (a decision is an :Event) instead of asserting 'nothing matched' about a node that exists" \
  || fail "a bare get's empty-answer refusal exited $RC and did not name '--type event' (stderr: $ERR) — the default type was the reason, and the caller was never told"
mode empty
call get ev_abc --type event
[ "$RC" -eq 4 ] && ! grep -q 'type event`' <<<"$ERR" \
  && pass "…and an explicit --type gets NO hint — the caller already named the type, so its absence is a real not-found" \
  || fail "get --type event answered empty and still printed the implicit-default hint (stderr: $ERR) — a hint about a choice the caller made is noise in a refusal"
# ⛔ A REPEATED `--type` IS A REFUSAL ON BOTH READ VERBS (review cycle 19, P2). The write verbs have
# refused a repeated `--to`/`--pred` since cycle 16; the two read parsers silently kept the LAST value,
# so `search foo --type point --type event` returned an answer filtered by a value the caller never
# asked for and discarded the one they did, at exit 0 with no diagnostic — two parsers, one command
# line, opposite answers, which is the class this PR exists to close.
for _verb in 'search foo' 'get pt_abc'; do
  mode ok
  call $_verb --type point --type event
  [ "$RC" -eq 2 ] && grep -q 'given twice' <<<"$ERR" && [ ! -s "$TMP/calls.jsonl" ] \
    && pass "a repeated \`--type\` on '${_verb%% *}' is refused with a 'given twice' reason and NO server call — not last-one-wins at exit 0" \
    || fail "'${_verb%% *}' with --type twice exited $RC with '${ERR}' and $(grep -c '"tools/call"' "$TMP/calls.jsonl") call(s) — want exit 2, a 'given twice' reason, and an empty log: the caller's first filter was silently discarded"
done

# A REFUSAL THAT SAYS NOTHING IS A DIFFERENT DEFECT FROM A WRONG ANSWER (#4406). A bare `search`
# answered exit 2 with an EMPTY stderr once the flag parsing moved into a helper, so a lane saw a bare
# exit code and no reason.
call search
[ "$RC" -eq 2 ] && [ -n "$ERR" ] \
  && pass "a bare search exits 2 AND prints its usage on stderr" \
  || fail "a bare search exited $RC with stderr '${ERR}' — a refusal with no reason is unactionable"
# ⛔ A MISTYPED FLAG IS NOT PART OF THE QUERY. `get` refused an unknown flag from the start; `search`
# FOLDED it into the text, so `search 'x' --typ event` searched `"x --typ event"` at exit 0 — an
# UNFILTERED answer reported as a filtered one, on the verb the graph mandate tells every lane to run
# first. Same input, two parsers in the same file, opposite answers (measured, review cycle 5).
# ⛔ AND THE CLASS IS THE DASH, NOT THE `--` PREFIX (review cycle 7): `search 'x' -t event` was the
# same false pass one character class over, so `-t` is in this list.
for _bad in --typ --type=event -t -type; do
  mode ok
  call search 'attestation staleness' "$_bad" event
  [ "$RC" -eq 2 ] && [ ! -s "$TMP/calls.jsonl" ] \
    && pass "search with the unknown flag $_bad exits 2 and searches NOTHING (a mistyped filter never becomes part of the query)" \
    || fail "search 'x' $_bad event exited $RC and called the server ($(grep -c '"tools/call"' "$TMP/calls.jsonl") call(s)) — the flag was folded into the query, so an unfiltered answer reads as a filtered one"
done

echo "== R5 as data: no verb calls a tool the surface does not advertise"
mode ok
# ⛔ THE WRITE PATH IS DRIVEN TOO (#3374 review P2). It used to cover only health/stats/search/get,
# i.e. exactly the READS — while the defect this suite exists for (`label` vs `semantics` on
# `tortoise_create_operator`) lived on the write path and stayed uncovered. A toolkit that calls an
# unadvertised WRITE handler is the worse half of R5: the read fails loudly, the write can half-land.
for verb in "health" "stats" "search attestation" "get pt_abc" \
            "evidence measured-42-things" "decision DECIDED-measured-42-things"; do
  # shellcheck disable=SC2086
  call $verb
  [ "$RC" -le 4 ] || fail "verb '$verb' exited $RC — not a documented exit (0/2/4)"
done
# ⛔ NON-VACUITY ON THE LOG ITSELF (#3374 review P2). There was no `[ -s … ]` guard, so a loop that
# made ZERO calls stayed green: `call get` with no id is a USAGE error (exit 2, which the `-le 4`
# above accepts) and never reaches the server, so the membership arm below compared an EMPTY log
# against the surface and printed `✅ every recorded tools/call is an ADVERTISED handler` for a client
# that called nothing. An empty log and a perfect log must not be indistinguishable.
[ -s "$TMP/calls.jsonl" ] \
  && pass "the R5 loop really drove the client ($(grep -c '"tools/call"' "$TMP/calls.jsonl") tools/call record(s) in the log) — the membership arm below is not vacuous" \
  || fail "the R5 loop recorded NO tools/call at all — every verb stopped before the server (a usage error still exits 2), so the membership arm below would pass against an empty log"
call evidence 'measured 42 things' --to pt_target
[ "$RC" -eq 0 ] || fail "evidence --to exited $RC (the write+edge path)"
# ⛔ THE WRITE CALLS ARE PINNED BY THEIR ARGUMENTS, NOT BY THEIR NAMES (#3374 review P1). Asserting
# names + exit codes let the defect this suite EXISTS FOR ship green: re-`label` for `semantics` on
# `tortoise_create_operator` and every arm still passed — the point lands, the predicate is dropped
# or rejected AFTER the write, the verb exits 0, and a lane reports "the finding is linked with
# supports" when it is not. The stub ignores `arguments` by design (it dispatches on mode), so the
# record in calls.jsonl is the only evidence — which is why it is asserted HERE, exactly as the read
# verbs do at their own arms.
#
# ⛔ AND #11609 MOVED EVERY ONE OF THESE ARGUMENTS (#4303). The retired `tortoise_create_point`
# took `{kind, content}`; its replacement `tortoise_create_entity` takes `{type, name, props}` with
# the kind inside `props.pointKind`. The retired `tortoise_create_operator` took
# `{op_type, source_id, …}`; its replacement `tortoise_link_entities` takes `{relation, from_id, …}`
# plus `operator: true` (WITHOUT it, an `IMPL` relation writes a BARE EDGE and the carrying operator
# the verb's contract promises is silently downgraded — the same class of quiet half-write the
# `label`/`semantics` defect was). A rename-only migration would therefore pass a name check and
# still write the wrong shape, which is why the argument KEYS below are exact, not membership —
# while the parts that are behaviourally inert are checked as PROPERTIES (see `link_wire.py`: an equal
# `semantics` or an absent `direction` are not regressions, and pinning the dict reddened eight arms
# for exactly those, measured in review cycle 7).
# ⛔ THE POINT KIND IS THE CANONICAL §5 KIND, NOT THE VERB NAME (#4406). `evidence` is not in
# `docs/ONTOLOGY.md` §5's Point Kind Vocabulary at all — the sole logic-layer write kind is
# `statement` — and on the server `DECIDE_PART_KINDS` auto-stamped `baseline_source="system-default"`
# for it, which Postgres refuses on a cut-over graph, so EVERY `evidence`/`decision` write answered
# `refusal='write_failed'`. The pin above is exact equality, so the old kind cannot come back quietly.
python3 - "$TMP/calls.jsonl" <<'PY' && pass "the WRITE calls carry the SERVED arguments (create_entity{type,name,props.pointKind:\"statement\"}; link_entities{relation=<meaning>,from_id,target_ids,operator:true} and NOTHING the server would have to ignore)" \
  || fail "a write call's arguments are not the served signature — on tortoise_create_entity/tortoise_link_entities that means the retired {kind,content}/{op_type,source_id} spelling, or a link without operator:true (a BARE edge where a predicate was promised), and the verb still exits 0"
import json, sys
seen = {}
for line in open(sys.argv[1]):
    b = json.loads(line)
    if b.get("method") == "tools/call":
        p = b.get("params") or {}
        seen[p.get("name", "-")] = p.get("arguments") or {}
pt = seen.get("tortoise_create_entity") or {}
ok_pt = pt.get("type") == "point" and bool((pt.get("name") or "").strip()) \
    and (pt.get("props") or {}).get("pointKind") == "statement"
sys.exit(0 if ok_pt else 1)
PY
wire --relation supports --from-id pt_abc --target-id pt_target --operator
[ "$WIRE_RC" -eq 0 ] && pass "…and the LINK carries the served signature (relation=<meaning>, from_id, target_ids, operator:true) and NOTHING the server would have to ignore" \
  || fail "the write path's link is not the served signature ($WIRE_WHY) — the retired {op_type, source_id} spelling, or a link without operator:true (a BARE edge where a predicate was promised), and the verb still exits 0"
# ⛔ THE PIN ABOVE IS AGAINST A HAND-WRITTEN EXPECTATION, NOT AGAINST THE SERVED SCHEMA (#3374
# review, round 10 P2). It asserts `semantics` and not `label` because someone wrote that dict — so
# the suite proves the client agrees with ITS AUTHOR, which is a different question from whether it
# agrees with the SERVER. Measured on 2026-11-05 the served surface does declare `semantics` (and
# does NOT declare `label`), so the client is RIGHT; but nothing in the suite could have caught it if
# it were wrong, and that is the defect class this whole suite exists for — one level up. The arm
# below closes it with the SERVER's own `inputSchema`: every argument KEY a recorded call sends must
# be a property that tool declares, and every `required` property must be present on the write path.
# A rename on either side (the client's or the server's) now reddens the suite instead of shipping.
_arg_schema() { python3 - "$1" "$2" <<'PY'
import json, sys
schema = json.load(open(sys.argv[2]))
seen, bad = set(), []
for line in open(sys.argv[1]):
    b = json.loads(line)
    if b.get("method") != "tools/call":
        continue
    p = b.get("params") or {}
    name, args = p.get("name", "-"), p.get("arguments") or {}
    seen.add(name)
    decl = schema.get(name)
    if decl is None:
        continue          # no measured schema for this tool: the NAME arm above already covers it
    undeclared = sorted(k for k in args if k not in decl["properties"])
    if undeclared:
        bad.append("%s sends undeclared %s" % (name, ",".join(undeclared)))
    missing_req = sorted(r for r in decl["required"] if r not in args)
    if missing_req:
        bad.append("%s omits required %s" % (name, ",".join(missing_req)))
# NON-VACUITY: with no call carrying a schema'd tool, an empty `bad` would mean "nothing checked".
schema_seen = sorted(seen & set(schema))
if not schema_seen:
    bad.append("(VACUOUS: no recorded call targets a tool with a measured schema)")
print(" | ".join(bad))
PY
}
bad_args="$(_arg_schema "$TMP/calls.jsonl" "$TMP/served-schema.json")"
[ $? -eq 0 ] && [ -z "$bad_args" ] \
  && pass "every recorded tools/call sends only properties the SERVED inputSchema declares (names AND arguments agree with the server, not with this file)" \
  || fail "a recorded call's arguments do not match the SERVED schema — $bad_args. On tortoise_create_operator that means the predicate is dropped or rejected AFTER the point was written while the verb exits 0"
# THE CONTROL: the same checker must CATCH a call spelled the old way. Without this the arm above can
# be satisfied by a checker that never inspects anything (an unreadable schema, a key-name typo in
# the lookup) — a green that measures the checker's silence rather than the client's correctness.
# The old spelling moved with #11609: `tortoise_create_entity` has no `kind`/`content` (its served
# properties are `type`, `name`, `props`, and `name` is REQUIRED), so the control drives the retired
# `{kind, content}` payload — the exact shape a rename-only migration would still send.
printf '%s\n' '{"method":"tools/call","params":{"name":"tortoise_create_entity","arguments":{"type":"point","kind":"evidence","content":"x"}}}' > "$TMP/calls-badold.jsonl"
bad_args="$(_arg_schema "$TMP/calls-badold.jsonl" "$TMP/served-schema.json")"
grep -q 'undeclared content,kind' <<<"$bad_args" \
  && pass '…and the checker CATCHES the retired {kind, content} spelling (undeclared on tortoise_create_entity, whose served property is `name`)' \
  || fail "the argument checker did NOT catch a call sending the retired {kind, content} payload to tortoise_create_entity (got: '${bad_args}') — the arm above is then measuring its own silence, which is the very 'pins against belief' defect it was added to close"
grep -q 'omits required name' <<<"$bad_args" \
  && pass '…and the MISSING REQUIRED side too: the same call omits `name`, which the served schema requires' \
  || fail "the argument checker did not report the missing required 'name' (got: '${bad_args}')"
# ⛔ THE HERE-DOC LIVES IN A FUNCTION BODY, NEVER INSIDE THE `$( )` (#2248, #2930). bash 3.2's
# substitution scanner walks the body as if it were code, so a here-doc nested in a command
# substitution desynchronises the parse state for the REST OF THE FILE. Measured on the real
# 3.2.57 parser (`bash:3.2@sha256:b6252c62…`): this suite reported `line 298: syntax error:
# unexpected end of file` — the EOF, 30 lines below the defect — while parsing fine under bash 5.
# `/bin/bash` on macOS IS 3.2.57, so the suite was unrunnable on the harness's own platform.
_r5_bad() { python3 - "$TMP/calls.jsonl" "$TMP/served.json" "$WRITE_TOOLS" <<'PY'
import json, sys
ADVERTISED = set(json.load(open(sys.argv[2])))
seen, bad = set(), []
for line in open(sys.argv[1]):
    b = json.loads(line)
    if b.get("method") == "tools/call":
        n = (b.get("params") or {}).get("name", "-")
        seen.add(n)
        if n not in ADVERTISED:
            bad.append(n)
# NON-VACUITY: a set that never names the WRITE tools is the defect this arm was blind to. The names
# are THIS SUITE'S requirement (argv[3]), passed in rather than restated — the surface itself is
# argv[2], read from the server.
missing = sorted(set(sys.argv[3].split()) - seen)
if missing:
    bad.append("(NOT EXERCISED: %s)" % ",".join(missing))
print(",".join(sorted(set(bad))))
PY
}
bad="$(_r5_bad)"
if [ $? -ne 0 ]; then
  # ⛔ AN UNREADABLE SURFACE IS A RED, NOT AN EMPTY `bad` (#3374 review P2 class). Before this, a
  # failed python wrote nothing to stdout, `bad` came back EMPTY, and the arm below printed
  # `✅ every recorded tools/call is an ADVERTISED handler` — the same vacuity the `[ -s … ]` guard
  # closes for the log, one file over.
  fail "could not evaluate R5: $TMP/served.json or $TMP/calls.jsonl is unreadable, so 'every call is advertised' was never actually checked"
else
  [ -z "$bad" ] && pass "every recorded tools/call is an ADVERTISED handler — and both WRITE tools were exercised" \
    || fail "the client calls UNadvertised handler(s), or the write path was never driven: $bad — the surface will append a retirement notice to each answer and the JSON contract breaks"
fi

# ══════════════════════════════════════════════════════════════════════════════════════════════════
# THE PIN (#4303): every tool name the client's SOURCE can emit is in the recorded surface snapshot.
# ⛔ WHY THIS IS NOT A DUPLICATE OF R5 ABOVE. R5 asserts on RECORDED calls — i.e. on what this run
# actually drove. A verb whose arm never fires, or a name on a branch no arm reaches, contributes no
# record and is invisible to it. That is precisely how three retired names shipped green in a suite
# written to catch exactly this. This checker reads the SOURCE, so the population is the client, not
# the test run.
PIN="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/check-emitted-tools.py"
SNAP="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/served-surface.json"
[ -f "$PIN" ] && [ -f "$SNAP" ] \
  && pass "the pin and its snapshot are present (${SNAP##*/}: $(python3 -c 'import json,sys;d=json.load(open(sys.argv[1]));print(d["count"],"tools recorded",d["recorded"])' "$SNAP" 2>/dev/null))" \
  || fail "missing $PIN or $SNAP — the pin cannot run, so the next retirement would go uncaught"
pin_out="$(python3 "$PIN" "$ROOT/scripts/tortoise_graph_client.py" "$SNAP" 2>&1)"
[ $? -eq 0 ] \
  && pass "PIN: $pin_out" \
  || fail "PIN RED — the client can emit a tool name the recorded surface does not advertise: $pin_out"
# THE CONTROL: the pin must RED with exit 1 (STALE-TOOL-NAME) on a retired name. ⛔ THE EXIT CODE IS
# ASSERTED, NOT `-ne 0` (review 2026-12-03 P2): exit 2 means "I could not enumerate", which is a
# DIFFERENT failure, so a control that accepts any non-zero can pass for a reason unrelated to the leak
# it claims to prove. The mutant is the MIGRATED client with one literal swapped back — the smallest
# edit a later hand could make; it is not `origin/main`'s client (that one reds on all three names,
# pasted in the PR body as the pre-fix measurement).
sed 's/tool("tortoise_search_knowledge"/tool("tortoise_search"/' "$ROOT/scripts/tortoise_graph_client.py" > "$TMP/mutant-retired.py"
pin_out="$(python3 "$PIN" "$TMP/mutant-retired.py" "$SNAP" 2>&1)"; pin_rc=$?
[ "$pin_rc" -eq 1 ] \
  && pass "…and the pin REDS (exit 1, STALE-TOOL-NAME) on a mutant that emits the RETIRED tortoise_search — it is not measuring its own silence" \
  || fail "the pin exited $pin_rc (want 1 = STALE-TOOL-NAME) on a client that emits the retired tortoise_search — a pin that cannot red, or reds for the wrong reason, is not a pin ($pin_out)"
# …and an UNENUMERABLE emission is exit 2, never a silent skip: a computed tool name would otherwise
# shrink the population the pin checks while still reporting OK.
sed 's/print(tool("tortoise_search_knowledge", args))/print(tool(VERB_TOOL, args))/' "$ROOT/scripts/tortoise_graph_client.py" > "$TMP/mutant-dynamic.py"
pin_out="$(python3 "$PIN" "$TMP/mutant-dynamic.py" "$SNAP" 2>&1)"; pin_rc=$?
[ "$pin_rc" -eq 2 ] \
  && pass "…and an UNENUMERABLE emission (a computed tool name) exits 2 — refused rather than skipped" \
  || fail "the pin exited $pin_rc (want 2) on a client whose tool name is computed at runtime ($pin_out) — it can no longer enumerate the surface, so an OK would be a claim about nothing"
# ⛔ AND THE KEYWORD SPELLING (review 2026-12-03 P1). `tool(name="x", args={})` is the same wrapper,
# and the first version of this checker read `node.args` only: measured, it emitted a retired name and
# the pin printed OK with its population silently falling from 5 names to 4.
sed 's/print(tool("tortoise_search_knowledge", args))/print(tool(name="tortoise_search", args=args))/' "$ROOT/scripts/tortoise_graph_client.py" > "$TMP/mutant-keyword.py"
pin_out="$(python3 "$PIN" "$TMP/mutant-keyword.py" "$SNAP" 2>&1)"; pin_rc=$?
[ "$pin_rc" -eq 1 ] \
  && pass "…and the same name spelled as a KEYWORD argument (tool(name=…)) is caught too, not silently dropped from the population" \
  || fail "the pin exited $pin_rc (want 1) on tool(name=\"tortoise_search\", …) — the keyword spelling is invisible to the walk, which is the leak the pin exists to close ($pin_out)"
# …and a SECOND call path that builds its params with `dict(...)` instead of a literal is refused.
{ cat "$ROOT/scripts/tortoise_graph_client.py"; printf '\n\ndef raw(name):\n    return call("tools/call", dict(name=name, arguments={}))\n'; } > "$TMP/mutant-dictpath.py"
pin_out="$(python3 "$PIN" "$TMP/mutant-dictpath.py" "$SNAP" 2>&1)"; pin_rc=$?
[ "$pin_rc" -eq 2 ] \
  && pass "…and a second tools/call path with unreadable params (dict(name=…)) is refused, not reported as an enumerated surface" \
  || fail "the pin exited $pin_rc (want 2) on a second tools/call built with dict(...) — it enumerates nothing there and said so anyway ($pin_out)"

# ⛔ SERVER-SIDE FRESHNESS IS A DIFFERENT QUESTION, AND THIS SUITE CANNOT ANSWER IT HERMETICALLY
# (review 2026-12-03 P1). Everything above compares the CLIENT to a COMMITTED snapshot: a name retired
# on the SERVER while the snapshot still lists it does NOT red here. What catches that is the client's
# runtime `GRAPH-RETIRED-TOOL` guard, and `scripts/tortoise_surface_snapshot.py --check`, which needs a
# key and therefore cannot be a CI arm. It is wired here as an explicit opt-in and SKIPPED LOUDLY —
# a skip that prints, so "no drift" is never inferred from a check that did not run.
if [ "${TORTOISE_GRAPH_LIVE_CHECK:-0}" = "1" ]; then
  live_out="$(python3 "$ROOT/scripts/tortoise_surface_snapshot.py" --check 2>&1)"; live_rc=$?
  [ "$live_rc" -eq 0 ] \
    && pass "LIVE freshness (opt-in): $live_out" \
    || fail "LIVE drift (opt-in) — the recorded snapshot no longer matches the deployed surface: $live_out"
else
  pass "SKIPPED (not a pass): live snapshot freshness needs TORTOISE_MCP_API_KEY, so this hermetic run did not check it — run 'scripts/tortoise_surface_snapshot.py --check' on a keyed box, or set TORTOISE_GRAPH_LIVE_CHECK=1. Server-side retirement is caught at call time by GRAPH-RETIRED-TOOL"
fi

echo "== a RETIRED-tool notice on a WRITE verb is a REFUSAL too (#4303 scope item 3)"
# The client already refuses a `RETIRED TOOL:` payload from ANY call — but the suite only ever drove
# that arm through `get` (a READ). The defect that matters most is the WRITE: a lane believes it
# recorded a finding. This arm drives the write path into the retired shape.
mode retired
call evidence 'measured 42 things'
[ "$RC" -eq 4 ] && pass "a RETIRED notice on an evidence WRITE exits 4 — a write that did not land is never reported as recorded" \
  || fail "a retired-tool answer on the evidence WRITE exited $RC (must be 4): a lane then reports a finding the server refused to store"
grep -q 'GRAPH-RETIRED-TOOL' <<<"$ERR" \
  && pass "…and names it: GRAPH-RETIRED-TOOL" \
  || fail "…but never named the retirement (stderr: $ERR)"
[ -z "$OUT" ] && pass "…and prints NOTHING on stdout" \
  || fail "…but printed a payload on stdout: $(printf '%s' "$OUT" | head -c 120)"

echo "== repo-scoped graph routing (#5127): route from caller cwd, headers, explicit graph, fail closed"
AI_GRAPH="g_21f41bcd658a4886b6f4ba7939"
SCOPED="$TMP/scoped-ai"
mkdir -p "$SCOPED/.git" "$SCOPED/sub/deep"
printf '%s\n' '{"name":"agent-infra"}' > "$SCOPED/package.json"
printf '%s\n' "{\"write_graph\":\"$AI_GRAPH\",\"read_graphs\":[\"$AI_GRAPH\"]}" > "$SCOPED/.tortoise.json"
CALL_CWD="$SCOPED/sub/deep"
CALL_SCOPED_KEY="scoped-key"
mode ok
call search 'scoped routing'
[ "$RC" -eq 0 ] && pass "scoped read succeeds from a nested path in an agent-infra checkout" \
  || fail "scoped read exited $RC (stderr: $ERR)"
python3 - "$TMP/calls.jsonl" "$TMP/headers.jsonl" "$AI_GRAPH" <<'PY' \
  && pass "scoped read uses the hosted v2 call with the explicit Agent Infra graph AND the scoped key + both narrowing headers" \
  || fail "scoped read did not carry the v2 tool + explicit graph + narrowing headers + scoped key"
import json, sys
calls_path, headers_path, graph = sys.argv[1:4]
calls = [json.loads(l) for l in open(calls_path) if l.strip()]
toolcalls = [c for c in calls if c.get("method") == "tools/call"]
assert len(toolcalls) == 1, toolcalls
p = toolcalls[0].get("params") or {}
assert p.get("name") == "tortoise_search", p.get("name")
args = p.get("arguments") or {}
assert args.get("graph") == graph, args
assert args.get("query") == "scoped routing", args
headers = [json.loads(l)["headers"] for l in open(headers_path) if l.strip()]
assert headers, "no request headers recorded"
for h in headers:
    assert h.get("authorization") == "Bearer scoped-key", h.get("authorization")
    assert h.get("x-tortoise-write-graph") == graph, h
    assert h.get("x-tortoise-read-graphs") == graph, h
PY
mode ok
call get pt_abc
[ "$RC" -eq 0 ] && pass "scoped get succeeds via a valid hosted v2 tool" \
  || fail "scoped get exited $RC (stderr: $ERR)"
python3 - "$TMP/calls.jsonl" "$AI_GRAPH" <<'PY' \
  && pass "scoped get maps to v2 tortoise_get(id_or_url) with explicit Agent Infra graph" \
  || fail "scoped get did not map to v2 tortoise_get(id_or_url)"
import json, sys
tc = [json.loads(l) for l in open(sys.argv[1]) if l.strip()]
tc = [c for c in tc if c.get("method") == "tools/call"]
assert len(tc) == 1, tc
p = tc[0].get("params") or {}
assert p.get("name") == "tortoise_get", p.get("name")
args = p.get("arguments") or {}
assert args.get("id_or_url") == "pt_abc" and args.get("graph") == sys.argv[2], args
PY
mode ok
call health
[ "$RC" -eq 0 ] && pass "scoped health succeeds via a valid hosted v2 tool" \
  || fail "scoped health exited $RC (stderr: $ERR)"
python3 - "$TMP/calls.jsonl" "$AI_GRAPH" <<'PY' \
  && pass "scoped health uses a valid v2 deferred call (check_connection, not invalid graph_overview section=health)" \
  || fail "scoped health used an invalid v2 graph_overview section"
import json, sys
calls = [json.loads(l) for l in open(sys.argv[1]) if l.strip()]
tc = [c for c in calls if c.get("method") == "tools/call"]
assert len(tc) == 1, tc
p = tc[0].get("params") or {}
assert p.get("name") == "tortoise_read_tool", p.get("name")
args = p.get("arguments") or {}
assert args.get("name") == "check_connection", args
assert args.get("graph") == sys.argv[2], args
PY
mode ok
call stats
[ "$RC" -eq 0 ] && pass "scoped stats succeeds via a valid hosted v2 tool" \
  || fail "scoped stats exited $RC (stderr: $ERR)"
python3 - "$TMP/calls.jsonl" "$AI_GRAPH" <<'PY' \
  && pass "scoped stats uses graph_overview(section=summary), a valid v2 section (not invalid pointkinds)" \
  || fail "scoped stats used an invalid v2 graph_overview section"
import json, sys
calls = [json.loads(l) for l in open(sys.argv[1]) if l.strip()]
tc = [c for c in calls if c.get("method") == "tools/call"]
assert len(tc) == 1, tc
p = tc[0].get("params") or {}
assert p.get("name") == "tortoise_read_tool", p.get("name")
args = p.get("arguments") or {}
assert args.get("name") == "graph_overview", args
assert (args.get("arguments") or {}).get("section") == "summary", args
assert args.get("graph") == sys.argv[2], args
PY
mode ok
call evidence 'MEASURED: 7 things' --to pt_target
[ "$RC" -eq 0 ] && pass "scoped write+link succeeds on both v2 write steps" \
  || fail "scoped write+link exited $RC (stderr: $ERR)"
python3 - "$TMP/calls.jsonl" "$TMP/headers.jsonl" "$AI_GRAPH" <<'PY' \
  && pass "scoped write AND its link both send the explicit graph, v2 tier dispatchers and narrowing headers (no unscoped fallback)" \
  || fail "scoped write/link missing explicit graph, v2 dispatcher, or narrowing headers"
import json, sys
calls_path, headers_path, graph = sys.argv[1:4]
toolcalls = [json.loads(l) for l in open(calls_path) if l.strip()]
toolcalls = [c for c in toolcalls if c.get("method") == "tools/call"]
assert len(toolcalls) == 2, len(toolcalls)
seen = {}
for c in toolcalls:
    p = c.get("params") or {}
    name, args = p.get("name"), p.get("arguments") or {}
    assert args.get("graph") == graph, (name, args)
    seen[name] = args
assert "tortoise_admin_tool" in seen and seen["tortoise_admin_tool"].get("name") == "create_entity", seen
assert "tortoise_write_tool" in seen and seen["tortoise_write_tool"].get("name") == "link_entities", seen
for hline in open(headers_path):
    h = json.loads(hline)["headers"]
    assert h.get("x-tortoise-write-graph") == graph, h
    assert h.get("x-tortoise-read-graphs") == graph, h
PY
# Generic split read/write route: reads use the read graph for the explicit
# argument, writes use the write graph (not one graph for every call).
GENERIC="$TMP/generic-split"
mkdir -p "$GENERIC/.git"
printf '%s\n' '{"name":"consumer-app"}' > "$GENERIC/package.json"
printf '%s\n' '{"org":"org_test","write_graph":"g_write","read_graphs":["g_read"]}' > "$GENERIC/.tortoise.json"
CALL_CWD="$GENERIC"
CALL_SCOPED_KEY="scoped-key"
CALL_WS_KEY="stub-key"
mode ok
call search 'generic read'
[ "$RC" -eq 0 ] && pass "generic split route: scoped read succeeds" \
  || fail "generic split route read exited $RC (stderr: $ERR)"
python3 - "$TMP/calls.jsonl" "$TMP/headers.jsonl" <<'PY' \
  && pass "generic split route: read call sends graph=g_read and headers read=g_read / write=g_write" \
  || fail "generic split route read used the wrong graph/header"
import json, sys
calls = [json.loads(l) for l in open(sys.argv[1]) if l.strip()]
tc = [c for c in calls if c.get("method") == "tools/call"]
assert len(tc) == 1, tc
p = tc[0].get("params") or {}
assert p.get("name") == "tortoise_search", p.get("name")
args = p.get("arguments") or {}
assert args.get("graph") == "g_read", args
headers = [json.loads(l)["headers"] for l in open(sys.argv[2]) if l.strip()]
for h in headers:
    assert h.get("x-tortoise-read-graphs") == "g_read", h
    assert h.get("x-tortoise-write-graph") == "g_write", h
    assert h.get("x-tortoise-org") == "org_test", h
    assert h.get("authorization") == "Bearer stub-key", h
PY
mode ok
call evidence 'MEASURED: 3 things' --to pt_target
[ "$RC" -eq 0 ] && pass "generic split route: scoped write+link succeeds" \
  || fail "generic split route write exited $RC (stderr: $ERR)"
python3 - "$TMP/calls.jsonl" <<'PY' \
  && pass "generic split route: BOTH write steps send graph=g_write (never the read graph)" \
  || fail "generic split route wrote with the wrong graph"
import json, sys
calls = [json.loads(l) for l in open(sys.argv[1]) if l.strip()]
tc = [c for c in calls if c.get("method") == "tools/call"]
assert len(tc) == 2, len(tc)
for c in tc:
    p = c.get("params") or {}
    args = p.get("arguments") or {}
    assert p.get("name") in ("tortoise_admin_tool", "tortoise_write_tool"), p.get("name")
    assert args.get("graph") == "g_write", args
PY
# Read-only route must refuse writes locally before dispatch; reads still work.
READONLY="$TMP/generic-readonly"
mkdir -p "$READONLY/.git"
printf '%s\n' '{"name":"consumer-app"}' > "$READONLY/package.json"
printf '%s\n' '{"write_graph":null,"read_graphs":["g_read"]}' > "$READONLY/.tortoise.json"
CALL_CWD="$READONLY"
mode ok
call evidence 'MEASURED: 2 things'
[ "$RC" -eq 3 ] && grep -q 'GRAPH-UNROUTED' <<<"$ERR" && [ ! -s "$TMP/calls.jsonl" ] \
  && pass "read-only route refuses a write verb BEFORE dispatch (exit 3, no request)" \
  || fail "read-only route write exited $RC with '${ERR}' and $(grep -c . "$TMP/calls.jsonl" 2>/dev/null || echo 0) request(s)"
mode ok
call search 'read allowed'
[ "$RC" -eq 0 ] && pass "read-only route still allows a read with graph=g_read" \
  || fail "read-only route read exited $RC (stderr: $ERR)"
python3 - "$TMP/calls.jsonl" "$TMP/headers.jsonl" <<'PY' \
  && pass "read-only route read sends graph=g_read, X-Tortoise-Write-Graph=__none__ and X-Tortoise-Read-Graphs=g_read" \
  || fail "read-only route read did not carry g_read / __none__ narrowing headers"
import json, sys
calls = [json.loads(l) for l in open(sys.argv[1]) if l.strip()]
tc = [c for c in calls if c.get("method") == "tools/call"]
assert len(tc) == 1 and (tc[0].get("params") or {}).get("arguments", {}).get("graph") == "g_read", tc
for line in open(sys.argv[2]):
    h = json.loads(line)["headers"]
    assert h.get("x-tortoise-write-graph") == "__none__", h
    assert h.get("x-tortoise-read-graphs") == "g_read", h
PY
# Ambiguous/absent read_graphs must refuse reads before dispatch.
for _case in ambiguous noread; do
  FX="$TMP/generic-$_case"
  mkdir -p "$FX/.git"
  printf '%s\n' '{"name":"consumer-app"}' > "$FX/package.json"
  if [ "$_case" = ambiguous ]; then
    printf '%s\n' '{"write_graph":"g_w","read_graphs":["g1","g2"]}' > "$FX/.tortoise.json"
  else
    printf '%s\n' '{"write_graph":"g_w"}' > "$FX/.tortoise.json"
  fi
  CALL_CWD="$FX"
  CALL_SCOPED_KEY=""
  mode ok
  call search 'x'
  [ "$RC" -eq 3 ] && grep -q 'GRAPH-UNROUTED' <<<"$ERR" && [ ! -s "$TMP/calls.jsonl" ] \
    && pass "generic $_case read route exits 3 GRAPH-UNROUTED with NO request" \
    || fail "generic $_case read route exited $RC with '${ERR}' and $(grep -c . "$TMP/calls.jsonl" 2>/dev/null || echo 0) request(s)"
done
# Scoped-key-only environment must work (shell wrapper does not require a workspace key).
CALL_CWD="$SCOPED/sub/deep"
CALL_SCOPED_KEY="scoped-only"
CALL_WS_KEY=""
mode ok
call search 'only scoped'
[ "$RC" -eq 0 ] && pass "scoped-key-only agent-infra box succeeds (no workspace key required)" \
  || fail "scoped-key-only box exited $RC (stderr: $ERR)"
python3 - "$TMP/headers.jsonl" <<'PY' \
  && pass "scoped-key-only request carries Bearer scoped-only + both narrowing headers" \
  || fail "scoped-key-only request used wrong credential/headers"
import json, sys
for line in open(sys.argv[1]):
    h = json.loads(line)["headers"]
    assert h.get("authorization") == "Bearer scoped-only", h.get("authorization")
    assert h.get("x-tortoise-write-graph") == "g_21f41bcd658a4886b6f4ba7939", h
    assert h.get("x-tortoise-read-graphs") == "g_21f41bcd658a4886b6f4ba7939", h
PY
# Scoped key must never be sent to an untrusted destination (fail before request).
CALL_API_URL="https://untrusted.example"
mode ok
call search 'x'
[ "$RC" -eq 3 ] && grep -q 'GRAPH-UNROUTED' <<<"$ERR" && [ ! -s "$TMP/calls.jsonl" ] \
  && pass "untrusted destination exits 3 GRAPH-UNROUTED and sends the scoped key nowhere" \
  || fail "untrusted destination exited $RC with '${ERR}' and $(grep -c . "$TMP/calls.jsonl" 2>/dev/null || echo 0) request(s)"
CALL_API_URL=""
CALL_WS_KEY="stub-key"
# Python route helper guards: IPv6 loopback trust + excluded v2 tools + tier gating.
python3 - "$ROOT/scripts/tortoise_graph_client.py" <<'PY' \
  && pass "Python route helpers: IPv6 loopback trusted, untrusted host refused, excluded v2 tools unchanged" \
  || fail "Python route helper guards failed"
import importlib.util, json, os, sys
os.environ.setdefault("TORTOISE_GRAPH_EP", "http://127.0.0.1:1/mcp/")
os.environ.setdefault("TORTOISE_GRAPH_KEY", "x")
spec = importlib.util.spec_from_file_location("tgc_probe", sys.argv[1])
m = importlib.util.module_from_spec(spec)
spec.loader.exec_module(m)
assert m._trusted_endpoint("http://[::1]:8080/mcp/"), "IPv6 loopback must be trusted"
assert m._trusted_endpoint("http://127.0.0.1:8080/mcp/")
assert not m._trusted_endpoint("https://untrusted.example/mcp/"), "untrusted host must be refused"
assert not m._trusted_endpoint("https://api.premiselabs.co:8443/mcp/"), "hosted non-default port must be untrusted"
assert not m._trusted_endpoint("http://api.premiselabs.co/mcp/"), "hosted cleartext must be untrusted"
assert not m._trusted_endpoint("https://api.premiselabs.co/other"), "hosted non-MCP path must be untrusted"
assert m._trusted_endpoint("https://api.premiselabs.co/mcp/"), "hosted canonical endpoint trusted"
assert m._trusted_endpoint("https://api.premiselabs.co./mcp/"), "hosted trailing-dot endpoint trusted"
assert not m._trusted_endpoint("https://api.premiselabs.co:abc/mcp/"), "malformed port must fail closed, not crash"
assert not m._trusted_endpoint("https://api.premiselabs.co:99999/mcp/"), "out-of-range port must fail closed"
import tempfile
with tempfile.TemporaryDirectory() as td:
    os.makedirs(os.path.join(td, ".git"))
    open(os.path.join(td, "package.json"), "w").write('{"name":"consumer-app"}')
    rp = os.path.join(td, ".tortoise.json")
    def load(obj):
        open(rp, "w").write(obj if isinstance(obj, str) else json.dumps(obj))
        return m._load_route(td)
    assert load({"org": "o", "write_graph": None, "read_graphs": []})["headers"] == {
        "X-Tortoise-Org": "o", "X-Tortoise-Write-Graph": "__none__", "X-Tortoise-Read-Graphs": "__none__"}
    wild = load({"write_graph": "g1", "read_graphs": ["g1", "g2"]})
    assert wild["headers"]["X-Tortoise-Read-Graphs"] == "g1,g2", wild
    star = load({"write_graph": "g1", "read_graphs": "*"})
    assert star["headers"]["X-Tortoise-Read-Graphs"] == "*"
    assert load({"org": "bad,org", "write_graph": "g1", "read_graphs": ["g1"]})["kind"] == "error"
    assert load({"write_graph": "bad,graph", "read_graphs": ["g1"]})["kind"] == "error"
    assert load({"write_graph": "g\u0001", "read_graphs": ["g1"]})["kind"] == "error"
    assert load({"write_graph": "g1", "read_graphs": ["bad,entry"]})["kind"] == "error"
    assert load({"write_graph": "\u00e9", "read_graphs": ["g1"]})["kind"] == "error"
m.ROUTE = {"kind": "route", "identity": "generic", "routeFile": ".tortoise.json",
           "writeGraph": None, "writeGraphPresent": True, "readOnly": True,
           "readGraphs": ["g_read"], "readGraphsPresent": True, "graph": "g_read", "headers": {}}
name, args = m._v2_tool_call("tortoise_admin_tool", {"name": "configure_workspace_source", "arguments": {"action": "list"}})
assert name == "tortoise_admin_tool" and "graph" not in args, (name, args)
name, args = m._v2_tool_call("tortoise_read_tool", {"name": "list_workspace_sources", "arguments": {}})
assert name == "tortoise_read_tool" and "graph" not in args, (name, args)
m.ROUTE["readGraphs"] = ["g1", "g2"]
assert m._route_graph_for_tool("tortoise_search_knowledge")[1], "ambiguous read must refuse"
assert m._route_graph_for_tool("tortoise_create_entity")[1], "read-only write must refuse"
m.ROUTE["readGraphs"] = ["*"]
assert m._route_graph_for_tool("tortoise_search_knowledge") == (None, None), "wildcard read passthrough"
# More schema edges: reserved sentinels, wrong types, dedupe, base-dir search order, symlink .git,
# route branch missing key, v2 conflict/default translation.
with tempfile.TemporaryDirectory() as td:
    os.makedirs(os.path.join(td, ".git"))
    open(os.path.join(td, "package.json"), "w").write('{"name":"consumer-app"}')
    rp = os.path.join(td, ".tortoise.json")
    def load2(obj):
        open(rp, "w").write(obj if isinstance(obj, str) else json.dumps(obj))
        return m._load_route(td)
    for bad in [
        {"org": "bad\u0001org", "write_graph": "g1", "read_graphs": ["g1"]},
        {"org": "\u00e9", "write_graph": "g1", "read_graphs": ["g1"]},
        {"org": "*", "write_graph": "g1", "read_graphs": ["g1"]},
        {"write_graph": "__none__", "read_graphs": ["g1"]},
        {"write_graph": "*", "read_graphs": ["g1"]},
        {"write_graph": "g1", "read_graphs": ["*"]},
        {"write_graph": "g1", "read_graphs": "g1"},
        [], "string-route",
    ]:
        assert load2(bad)["kind"] == "error", bad
    ded = load2({"write_graph": "g1", "read_graphs": ["g1", "g1"]})
    assert ded["readGraphs"] == ["g1"] and ded["headers"]["X-Tortoise-Read-Graphs"] == "g1", ded
    # Base-directory .tortoise.json wins over the checkout root.
    open(os.path.join(td, ".tortoise.json"), "w").write(json.dumps({"write_graph": "g_root", "read_graphs": ["g_root"]}))
    sub = os.path.join(td, "sub")
    os.makedirs(sub)
    open(os.path.join(sub, ".tortoise.json"), "w").write(json.dumps({"write_graph": "g_sub", "read_graphs": ["g_sub"]}))
    assert m._load_route(sub)["graph"] == "g_sub"
    deep = os.path.join(sub, "deep")
    os.makedirs(deep)
    assert m._load_route(deep)["graph"] == "g_root"
    # Python symlinked .git marker is ignored (no route found from a nested dir).
    pdir = tempfile.mkdtemp()
    os.makedirs(os.path.join(pdir, "a", "b"))
    open(os.path.join(pdir, "package.json"), "w").write('{"name":"agent-infra"}')
    open(os.path.join(pdir, ".tortoise.json"), "w").write(json.dumps({"write_graph": m._AGENT_INFRA_GRAPH, "read_graphs": [m._AGENT_INFRA_GRAPH]}))
    os.symlink(os.path.join(td, ".git"), os.path.join(pdir, ".git"))
    assert m._load_route(os.path.join(pdir, "a", "b"))["kind"] == "none"
    # _read_small_file refuses symlinks and files over its bound.
    small = os.path.join(td, "small.txt")
    open(small, "w").write("ok")
    linkf = os.path.join(td, "link.txt")
    os.symlink(small, linkf)
    assert m._read_small_file(linkf, 100) is None
    big = os.path.join(td, "big.txt")
    open(big, "w").write("x" * 101)
    assert m._read_small_file(big, 100) is None
    # Route-branch missing-key refusal (Python client itself, no workspace/scoped key).
    old_env = {k: os.environ.pop(k, None) for k in ("TORTOISE_AGENT_INFRA_API_KEY", "TORTOISE_MCP_API_KEY", "TORTOISE_API_KEY")}
    old_cwd = os.getcwd()
    os.chdir(pdir)
    m.KEY = ""
    try:
        try:
            m._configure_route()
            raise AssertionError("missing key in agent-infra route should exit 3")
        except SystemExit as exc:
            assert exc.code == 3, exc.code
    finally:
        os.chdir(old_cwd)
        m.KEY = "x"
        for k, v in old_env.items():
            if v is not None:
                os.environ[k] = v
# v2 graph conflict is refused (exit 4) and an unmapped deferred tool still gets the explicit graph.
m.ROUTE = {"kind": "route", "identity": "generic", "routeFile": ".tortoise.json",
           "writeGraph": "g_read", "writeGraphPresent": True, "readOnly": False,
           "readGraphs": ["g_read"], "readGraphsPresent": True, "graph": "g_read", "headers": {}}
m.KEY = "x"
try:
    m._v2_tool_call("tortoise_search_knowledge", {"query": "x", "graph": "g_other"})
    raise AssertionError("conflicting graph should exit 4")
except SystemExit as exc:
    assert exc.code == 4, exc.code
name, args = m._v2_tool_call("tortoise_custom_tool", {"x": 1})
assert name == "tortoise_custom_tool" and args.get("graph") == "g_read", (name, args)
PY
# Linked worktree resolves the main checkout's .tortoise.json fallback.
WT_MAIN="$TMP/scoped-wt-main"
WT="$TMP/scoped-wt"
mkdir -p "$WT_MAIN/.git/worktrees/wt" "$WT/pkg/sub"
printf '%s\n' '{"name":"agent-infra"}' > "$WT_MAIN/package.json"
printf '%s\n' "{\"write_graph\":\"$AI_GRAPH\",\"read_graphs\":[\"$AI_GRAPH\"]}" > "$WT_MAIN/.tortoise.json"
printf '%s\n' '../..' > "$WT_MAIN/.git/worktrees/wt/commondir"
printf '%s\n' '{"name":"agent-infra"}' > "$WT/package.json"
printf 'gitdir: %s/.git/worktrees/wt\n' "$WT_MAIN" > "$WT/.git"
CALL_CWD="$WT/pkg/sub"
CALL_SCOPED_KEY="scoped-key"
mode ok
call stats
[ "$RC" -eq 0 ] && pass "Python linked-worktree caller resolves the main checkout's agent-infra route" \
  || fail "linked-worktree route exited $RC (stderr: $ERR)"
python3 - "$TMP/calls.jsonl" "$AI_GRAPH" <<'PY' \
  && pass "linked-worktree scoped stats carries the Agent Infra graph" \
  || fail "linked-worktree scoped stats did not carry the graph"
import json, sys
tc = [json.loads(l) for l in open(sys.argv[1]) if l.strip()]
tc = [c for c in tc if c.get("method") == "tools/call"]
assert len(tc) == 1 and (tc[0].get("params") or {}).get("arguments", {}).get("graph") == sys.argv[2], tc
PY
# Symlinked / oversized .tortoise.json refused before any request.
for _case in symlink oversize; do
  FX="$TMP/scoped-$_case"
  mkdir -p "$FX/.git" "$FX/sub"
  printf '%s\n' '{"name":"agent-infra"}' > "$FX/package.json"
  if [ "$_case" = symlink ]; then
    ln -s "$SCOPED/.tortoise.json" "$FX/.tortoise.json"
  else
    python3 -c 'import json,sys; open(sys.argv[1],"w").write(json.dumps({"write_graph":sys.argv[2],"read_graphs":[sys.argv[2]]}) + " "*(70*1024))' "$FX/.tortoise.json" "$AI_GRAPH"
  fi
  CALL_CWD="$FX/sub"
  CALL_SCOPED_KEY="scoped-key"
  mode ok
  call search 'x'
  [ "$RC" -eq 3 ] && grep -q 'GRAPH-UNROUTED' <<<"$ERR" && [ ! -s "$TMP/calls.jsonl" ] \
    && pass "agent-infra $_case .tortoise.json exits 3 GRAPH-UNROUTED with NO request" \
    || fail "agent-infra $_case route exited $RC with '${ERR}' and $(grep -c . "$TMP/calls.jsonl" 2>/dev/null || echo 0) request(s)"
done
CALL_CWD="$UNSCOPED"
CALL_SCOPED_KEY=""
CALL_WS_KEY="stub-key"
# Missing / malformed / conflicting / forbidden-key / multi-read routes must refuse BEFORE any request.
for _case in missing malformed conflicting forbidden multiread; do
  FX="$TMP/scoped-$_case"
  mkdir -p "$FX/.git" "$FX/sub"
  printf '%s\n' '{"name":"agent-infra"}' > "$FX/package.json"
  case "$_case" in
    missing) : ;;
    malformed) printf '%s' '{bad json' > "$FX/.tortoise.json" ;;
    conflicting) printf '%s\n' '{"write_graph":"g_2b7e4c9d1a6f8035","read_graphs":["g_21f41bcd658a4886b6f4ba7939"]}' > "$FX/.tortoise.json" ;;
    forbidden) printf '%s\n' "{\"write_graph\":\"$AI_GRAPH\",\"read_graphs\":[\"$AI_GRAPH\"],\"host\":\"https://evil.example\"}" > "$FX/.tortoise.json" ;;
    multiread) printf '%s\n' "{\"write_graph\":\"$AI_GRAPH\",\"read_graphs\":[\"$AI_GRAPH\",\"g_other\"]}" > "$FX/.tortoise.json" ;;
  esac
  CALL_CWD="$FX/sub"
  mode ok
  call search 'x'
  [ "$RC" -eq 3 ] && grep -q 'GRAPH-UNROUTED' <<<"$ERR" && [ ! -s "$TMP/calls.jsonl" ] \
    && pass "agent-infra $_case route exits 3 GRAPH-UNROUTED and sends NO request" \
    || fail "agent-infra $_case route exited $RC with '${ERR}' and $(grep -c . "$TMP/calls.jsonl" 2>/dev/null || echo 0) recorded request(s) — must refuse before any call"
done
# A refusal is a single failed call — no retry without the graph and no retry with another credential.
CALL_CWD="$SCOPED/sub/deep"
mode deny
call get pt_abc
_n="$(grep -c '"method": "tools/call"' "$TMP/calls.jsonl" 2>/dev/null || echo 0)"
[ "$RC" -eq 3 ] && grep -q 'GRAPH-UNREACHABLE(HTTP 403)' <<<"$ERR" && [ "$_n" -eq 1 ] \
  && pass "a refused scoped call exits 3 after ONE request — no retry without graph, no credential/graph fallback" \
  || fail "a refused scoped call exited $RC with $_n tools/call request(s) (want 3, one request): ${ERR}"
CALL_CWD="$UNSCOPED"
CALL_SCOPED_KEY=""

echo
if [ "$failures" -eq 0 ]; then
  # ⛔ THE COUNT IS PRINTED, NOT RECOUNTED BY HAND (#3374 review, round 12 P3). It was printed only on
  # the FAILURE path, so every "N arms" in the plan doc and the PR body was a hand-run grep — and the
  # same document ended up carrying "23 arms" in one section beside a corrected "25" in another.
  echo "OK: $checks arms — the fallback client calls the SERVED surface, prints parseable JSON, and never reads nothing as a result."
else
  echo "FAILURES=$failures of $checks"
fi
[ "$failures" -eq 0 ]
