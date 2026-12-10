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
TMP="$(mktemp -d "${TMPDIR:-/tmp}/graph-client-suite.XXXXXX")"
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

mode() { printf '%s' "$1" > "$TMP/mode"; : > "$TMP/calls.jsonl"; }
call() {   # call <desc-out-var-prefix> <args…>; sets OUT/ERR/RC
  OUT="$(TORTOISE_API_URL="http://127.0.0.1:$PORT" TORTOISE_MCP_API_KEY="stub-key" \
         bash "$WRAPPER" "$@" 2>"$TMP/err")"
  RC=$?
  ERR="$(cat "$TMP/err")"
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
python3 - "$TMP/calls.jsonl" <<'PY' && pass "evidence --pred refutes sends the MEANING as relation and no 'semantics' — the door derives NAND from it, so a refutation cannot be recorded as support at all" \
  || fail "evidence --pred refutes did not send {relation:\"refutes\", from_id, target_ids, operator:true} with NO semantics: naming a client-derived IMPL/NAND is a second copy of the server's table, and the door stores the mechanism the caller NAMES (warn-not-block, #1934) — so drift there is a silently inverted edge (log: $(tail -1 "$TMP/calls.jsonl"))"
import json, sys
link = None
for line in open(sys.argv[1]):
    b = json.loads(line)
    if b.get("method") == "tools/call" and (b.get("params") or {}).get("name") == "tortoise_link_entities":
        link = (b.get("params") or {}).get("arguments") or {}
ok = (link or {}).get("relation") == "refutes" and "semantics" not in (link or {})
sys.exit(0 if ok else 1)
PY
# ⛔ AND THE WHOLE VOCABULARY IS DRIVEN, because the refusal is a CLOSED list and a spelling missing
# from it is a hard error for a real caller. The polarity used to be a two-word blacklist, so `opposes`
# (a documented alias of `mutuallyExclusive` in `pack_registry`'s TRANSITION table) was written IMPL —
# SUPPORT for a contradiction — and `mutuallySupportive` had no arm at all, so mutating it kept this
# suite green (measured, reviews 4 and 5). ONE arm drives the table; `opposes` must be CANONICALISED,
# because the door folds only the canonical meaning and would refuse the alias as an op_type.
for pair in supports:supports mutuallySupportive:mutuallySupportive refutes:refutes mutuallyExclusive:mutuallyExclusive opposes:mutuallyExclusive; do
  _spelling="${pair%%:*}"; _want="${pair##*:}"
  mode ok
  call evidence 'measured 5 things' --pred "$_spelling" --to pt_target
  python3 - "$TMP/calls.jsonl" "$_spelling" "$_want" <<'PY' && pass "evidence --pred $_spelling sends the canonical meaning '$_want' as relation — the client names the meaning, the server owns the mechanism" \
    || fail "evidence --pred $_spelling did not send relation='$_want' (log: $(tail -1 "$TMP/calls.jsonl")): an alias the door cannot fold reaches _create_operator as an op_type and is refused AFTER the node was created"
import json, sys
spelling, want = sys.argv[2], sys.argv[3]
links = []
for line in open(sys.argv[1]):
    b = json.loads(line)
    if b.get("method") == "tools/call" and (b.get("params") or {}).get("name") == "tortoise_link_entities":
        links.append((b.get("params") or {}).get("arguments") or {})
link = links[0] if len(links) == 1 else {}
sys.exit(0 if link.get("relation") == want and "semantics" not in link else 1)
PY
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
python3 - "$TMP/calls.jsonl" <<'PY' && pass "decision writes an :Event {eventKind:decision, status:live, startedAt} and links (pt_opt)-[:selectedIn]->(the decision) by its eventId" \
  || fail "decision did not write the canonical pair: an :Event {eventKind:\"decision\", status:\"live\", startedAt} plus {relation:\"selectedIn\", from_id:<--to>, to_id:<eventId>}. A legacy pointKind=decision point fails every hosted write, and a missing/!eventId read drops the selection edge silently (log: $(tail -2 "$TMP/calls.jsonl"))"
import json, sys
created = link = None
for line in open(sys.argv[1]):
    b = json.loads(line)
    p = b.get("params") or {}
    if b.get("method") != "tools/call":
        continue
    if p.get("name") == "tortoise_create_entity":
        created = p.get("arguments") or {}
    if p.get("name") == "tortoise_link_entities":
        link = p.get("arguments") or {}
props = (created or {}).get("props") or {}
ok_created = ((created or {}).get("type") == "event"
              and props.get("eventKind") == "decision"
              and props.get("status") == "live"
              and bool((props.get("startedAt") or "").strip()))
ok_link = link == {"relation": "selectedIn", "from_id": "pt_opt", "to_id": "ev_abc"}
sys.exit(0 if ok_created and ok_link else 1)
PY
# The FIRST reply on stdout is the created node (the `--to` link reply follows it), so the arm reads
# line 1 rather than pretending the verb prints one document for a two-call write.
printf '%s\n' "$OUT" | head -1 | python3 -c 'import json,sys; d=json.load(sys.stdin); sys.exit(0 if (d.get("node") or {}).get("eventId")=="ev_abc" else 1)' 2>/dev/null \
  && pass "…and the created :Event is on stdout with its eventId in the node wrapper, so a caller can link to what it wrote" \
  || fail "decision's first stdout reply is not the created :Event (got: $(printf '%s' "$OUT" | head -c 120)) — a lane then reports a decision whose id it cannot read"
mode ok
call decision 'DECIDED: 3 options weighed' --pred consideredIn --to pt_opt
python3 - "$TMP/calls.jsonl" <<'PY' && pass "decision --pred consideredIn writes (pt_opt)-[:consideredIn]->(the decision) — the menu edge, same direction as selectedIn" \
  || fail "decision --pred consideredIn did not write {relation:\"consideredIn\", from_id:<--to>, to_id:<eventId>} — ONTOLOGY §3.9 makes the pair point AT the decision, so the direction is part of the contract (log: $(tail -1 "$TMP/calls.jsonl"))"
import json, sys
link = None
for line in open(sys.argv[1]):
    b = json.loads(line)
    p = b.get("params") or {}
    if b.get("method") == "tools/call" and p.get("name") == "tortoise_link_entities":
        link = p.get("arguments") or {}
sys.exit(0 if link == {"relation": "consideredIn", "from_id": "pt_opt", "to_id": "ev_abc"} else 1)
PY
# ⛔ THE DIRECTION IS DELIBERATELY ABSENT (#4406). A stated one-way token OUTRANKS the meaning that
# resolves it (sdk._declares_direction / live.is_default_direction), so the old hardcoded
# `unidirectional` recorded a MUTUAL relation one-way, inverted `produces` (`<-` in §8) and gave the
# neutral `related` (`-`) a direction. Absence is what makes ONTOLOGY §8's table authoritative — and
# with the MEANING as `relation`, the server derives BOTH the mechanism and (absent a token) the
# direction, so the client states neither.
mode ok
call evidence 'measured 5 things' --pred mutuallyExclusive --to pt_target
python3 - "$TMP/calls.jsonl" <<'PY' && pass "evidence --pred mutuallyExclusive sends relation=\"mutuallyExclusive\" alone — NO semantics and NO direction, so §8's <-> is entirely the server's to resolve" \
  || fail "evidence --pred mutuallyExclusive stated a mechanism, a semantics or a direction of its own: a stated one-way token outranks the meaning and stores a MUTUAL relation as a one-way flow, and a 'semantics' beside a meaning-valued 'relation' is refused by the door (log: $(tail -1 "$TMP/calls.jsonl"))"
import json, sys
link = None
for line in open(sys.argv[1]):
    b = json.loads(line)
    if b.get("method") == "tools/call" and (b.get("params") or {}).get("name") == "tortoise_link_entities":
        link = (b.get("params") or {}).get("arguments") or {}
sys.exit(0 if (link or {}).get("relation") == "mutuallyExclusive"
         and "semantics" not in (link or {})
         and "direction" not in (link or {}) else 1)
PY
# ⛔ A STRUCTURAL PREDICATE GOES SOURCE → TARGET (the decision is what produces / is about the node),
# the opposite direction from the decision pair. This arm exists because that branch had NO recorded
# tools/call at all, so its arguments were proven only by reading the code.
mode ok
call decision 'DECIDED: 3 measured things' --pred produces --to pt_out
python3 - "$TMP/calls.jsonl" <<'PY' && pass "decision --pred produces links (the decision)-[:produces]->(pt_out) — a structural predicate runs src -> to" \
  || fail "decision --pred produces did not write {relation:\"produces\", from_id:\"ev_abc\", to_id:\"pt_out\"} (log: $(tail -1 "$TMP/calls.jsonl"))"
import json, sys
link = None
for line in open(sys.argv[1]):
    b = json.loads(line)
    if b.get("method") == "tools/call" and (b.get("params") or {}).get("name") == "tortoise_link_entities":
        link = (b.get("params") or {}).get("arguments") or {}
sys.exit(0 if link == {"relation": "produces", "from_id": "ev_abc", "to_id": "pt_out"} else 1)
PY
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
for _bad in --typ --type=event; do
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
# still write the wrong shape, which is why the dicts below are exact equality, not membership.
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
link = seen.get("tortoise_link_entities") or {}
pt = seen.get("tortoise_create_entity") or {}
ok_link = link == {
    "relation": "supports",
    "from_id": "pt_abc",
    "target_ids": ["pt_target"],
    "operator": True,
}
ok_pt = pt.get("type") == "point" and bool((pt.get("name") or "").strip()) \
    and (pt.get("props") or {}).get("pointKind") == "statement"
sys.exit(0 if ok_link and ok_pt else 1)
PY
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
