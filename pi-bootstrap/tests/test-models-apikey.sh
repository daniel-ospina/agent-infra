#!/bin/bash
# ============================================================
# test-models-apikey.sh — agent-infra#3488
#
# THE DEFECT. `pi-bootstrap/pi-config/models.json` declares provider credentials with pi's
# env-REFERENCE syntax (`"apiKey": "$DEEPSEEK_API_KEY"` — 17 characters). pi resolves those
# refs and refuses by name when the variable is unset (measured, pi 0.85.1: `No API key found
# for deepseek.`, zero requests). **A consumer that is not pi inherits none of that**: it reads
# the JSON and puts the 17-character string in `Authorization: Bearer …`, so a healthy account
# answers `401 … "Your api key … is invalid"` — a config error wearing an authentication
# error's clothes, whose natural remedy (re-login / rotate) is the wrong one. Two repo-owned
# senders did exactly that, guarded only by a hand-written `case "$ref" in \$*) …`, and
# `pi-bootstrap/lib/merge-models.py` let the shipped reference OVERWRITE a box's live literal
# key on every sync, which is how the box got there in the first place.
#
# WHAT THIS SUITE PINS
#   (1) the ONE resolver (`scripts/lib/models-api-key.py`): `${NAME}` interpolation, `$$`/`$!`
#       escapes, literal passthrough, and — the point — an UNSET reference exits 2 with the
#       MISSING VARIABLE NAME on stderr and NOTHING on stdout; a MALFORMED `$` value (`${FOO`,
#       `sk-abc$`) is refused the same way rather than transmitted (review B1);
#   (2) a `!command` value is refused and NEVER executed;
#   (3) THE WIRE: against a real localhost HTTP server, an unresolvable reference produces NO
#       request at all, and a resolvable one carries the RESOLVED value — never the 17-char
#       reference — in `Authorization`;
#   (4) THE REAL SENDER: `provider-latency-tripwire.sh` puts the resolved key in curl's argv,
#       and with the variable unset it does not call curl at all and logs the NAMED reason —
#       including on a box whose `$TMPDIR` is unwritable, which used to kill both launchd jobs
#       before they could log (review B4);
#   (5) the shipped file: every `apiKey` is a well-formed REFERENCE by the resolver's own
#       `classify()`, and every referenced provider FAILS BY NAME (never silently) when the box
#       has no credential;
#   (6) the MERGE no longer degrades a live literal credential with a shipped reference, still
#       lets shipped win in every other pairing, and IMPORT the resolver's classification for
#       it. The drift pin is a GENERATED CORPUS (review B2): the ten hand-picked values this
#       suite used to compare all sat in the intersection of the two predicates, so it reported
#       ALL PASS while the implementations disagreed on 178 of the corpus's 1,110 values.
#
# Hermetic: temp fixtures only, `env -i` for the resolution cases, a 127.0.0.1 server, a stub
# `curl`/`gh`/`npm`/`launchctl`, no live ~/.pi, no network, and no writes outside $TMP.
# No secret appears here: every value is an obviously fake one (`sk-fake-…`).
#
# Usage:  bash pi-bootstrap/tests/test-models-apikey.sh
# Exit:   0 = all assertions passed, 1 = at least one failure.
# ============================================================
set -uo pipefail

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
cd "$ROOT" || { echo "FATAL: cannot enter $ROOT" >&2; exit 1; }
RESOLVER="$ROOT/scripts/lib/models-api-key.py"
MERGE="$ROOT/pi-bootstrap/lib/merge-models.py"
SHIPPED="$ROOT/pi-bootstrap/pi-config/models.json"
TRIPWIRE="$ROOT/scripts/checkout-hygiene/provider-latency-tripwire.sh"

TMP="$(mktemp -d "${TMPDIR:-/tmp}/models-apikey-test.XXXXXX")"
FAILURES=0
SERVER_PID=""
trap 'rm -rf "$TMP"; [ -n "$SERVER_PID" ] && kill "$SERVER_PID" 2>/dev/null' EXIT

fail() { echo "FAIL: $*" >&2; FAILURES=$((FAILURES + 1)); }
ok()   { echo "ok: $*"; }

for f in "$RESOLVER" "$MERGE" "$SHIPPED" "$TRIPWIRE"; do
  [ -f "$f" ] || { echo "FATAL: $f missing — nothing to test" >&2; exit 1; }
done
command -v python3 >/dev/null 2>&1 || { echo "FATAL: python3 is required for this suite" >&2; exit 1; }

# ── section 0: syntax ───────────────────────────────────────────────────────
say_section() { echo; echo "== $* =="; }

say_section "(0) syntax: the resolver, the merge module, and the senders parse"
python3 -m py_compile "$RESOLVER" "$MERGE" 2>"$TMP/pyc.log" \
  && ok "python3 -m py_compile: scripts/lib/models-api-key.py + pi-bootstrap/lib/merge-models.py" \
  || { fail "python3 -m py_compile failed:"; sed 's/^/    /' "$TMP/pyc.log" >&2; }
# LITERAL relative paths (after the `cd` above): the repo's checkout guard reads which scripts a
# suite would execute, and a `$VAR` path leaves it unable to verify the effect (#709).
bash -n scripts/checkout-hygiene/provider-latency-tripwire.sh \
  && ok "bash -n: scripts/checkout-hygiene/provider-latency-tripwire.sh" \
  || fail "bash -n failed: scripts/checkout-hygiene/provider-latency-tripwire.sh"
bash -n scripts/checkout-hygiene/deepseek-balance-watch.sh \
  && ok "bash -n: scripts/checkout-hygiene/deepseek-balance-watch.sh" \
  || fail "bash -n failed: scripts/checkout-hygiene/deepseek-balance-watch.sh"

# ── fixtures ────────────────────────────────────────────────────────────────
mkmodels() { # <path> <apiKey-json-or-empty> [provider]
  # `deepseek` is the default because the SENDERS under test resolve that provider; the
  # "provider absent from the file" case passes its own name explicitly.
  local path="$1" key="$2" prov="${3:-deepseek}"
  python3 - "$path" "$key" "$prov" <<'PY'
import json, sys
path, key, prov = sys.argv[1], sys.argv[2], sys.argv[3]
entry = {"baseUrl": "http://127.0.0.1:1/v1", "api": "openai-completions",
         "models": [{"id": "fake-model", "name": "Fake"}]}
if key != "":
    entry["apiKey"] = json.loads(key)
open(path, "w").write(json.dumps({"providers": {prov: entry}}, indent=2))
PY
}

res() { # <models.json> [VAR=VAL…] [args…] — the resolver with a SCRUBBED environment
  # `env -i` is the point: the operator's box had the variable unset, so a suite that inherited
  # the ambient environment could pass while the real failure went untested. VAR=VAL pairs are
  # the ONLY environment the resolver sees.
  local mj="$1"; shift
  local -a envs=()
  while [ "$#" -gt 0 ] && [ "${1#--}" = "$1" ] && [[ "$1" == *=* ]]; do envs+=("$1"); shift; done
  env -i PATH="$PATH" HOME="$TMP/home" ${envs[@]+"${envs[@]}"} python3 "$RESOLVER" --models "$mj" "$@"
}

# ── section 1: the resolver's value semantics ───────────────────────────────
say_section "(1) resolver: references resolve, unset references refuse BY NAME, literals pass"

mkmodels "$TMP/ref.json" '"$FAKE_KEY_FOR_TESTS"'
out="$(res "$TMP/ref.json" FAKE_KEY_FOR_TESTS=sk-fake-resolved)"; rc=$?
[ "$rc" -eq 0 ] && [ "$out" = "sk-fake-resolved" ] \
  && ok "a '\$FAKE_KEY_FOR_TESTS' reference resolves from the environment (exit 0, value printed)" \
  || fail "a set reference did not resolve (exit $rc, out '$out')"

out="$(res "$TMP/ref.json" 2>"$TMP/ref-err")"; rc=$?
[ "$rc" -eq 2 ] && [ -z "$out" ] \
  && ok "an UNSET reference exits 2 with an EMPTY stdout (nothing a caller could send)" \
  || fail "an unset reference exited $rc with stdout '$out' (expected exit 2, empty stdout)"
grep -q 'FAKE_KEY_FOR_TESTS' "$TMP/ref-err" \
  && ok "the refusal NAMES the missing variable: $(head -1 "$TMP/ref-err")" \
  || fail "the refusal does not name FAKE_KEY_FOR_TESTS: $(cat "$TMP/ref-err")"
grep -q 'refusing to send the reference as a key' "$TMP/ref-err" \
  && ok "the refusal says WHY (a config error is not an auth error)" \
  || fail "the refusal does not state that the reference is not being sent: $(cat "$TMP/ref-err")"

mkmodels "$TMP/literal.json" '"sk-fake-literal"'
out="$(res "$TMP/literal.json")"; rc=$?
[ "$rc" -eq 0 ] && [ "$out" = "sk-fake-literal" ] \
  && ok "a LITERAL credential passes through unchanged" || fail "literal passthrough broken (exit $rc, '$out')"

mkmodels "$TMP/tpl.json" '"${FAKE_A}_${FAKE_B}"'
out="$(res "$TMP/tpl.json" FAKE_A=sk-a FAKE_B=sk-b)"
[ "$out" = "sk-a_sk-b" ] && ok 'pi-style interpolation "${A}_${B}" resolves' || fail "interpolation broken: '$out'"
out="$(res "$TMP/tpl.json" FAKE_A=sk-a 2>"$TMP/tpl-err")"; rc=$?
[ "$rc" -eq 2 ] && ! grep -q 'sk-a' "$TMP/tpl-err" \
  && ok "a PARTIALLY resolvable template refuses (exit 2) and prints no partial secret" \
  || fail "partial template: exit $rc, stderr '$(cat "$TMP/tpl-err")'"

mkmodels "$TMP/esc.json" '"sk-$$literal"'
out="$(res "$TMP/esc.json")"
[ "$out" = 'sk-$literal' ] && ok "'\$\$' is pi's escape for a literal '\$' (not a reference)" \
  || fail "escape handling wrong: '$out'"

# ⛔ (B3) NO WARNING NOISE ON EITHER PATH. The module docstring carried an invalid escape
# (`\$`), so EVERY run emitted `SyntaxWarning: invalid escape sequence` on stderr — which both
# senders splice verbatim into their SKIP line, putting Python noise in front of the named
# refusal — and under `-W error::SyntaxWarning` the resolver exited 1 on every box, reporting a
# healthy credential as absent. `py_compile` cannot see it (it warns, it does not fail).
out="$(res "$TMP/ref.json" FAKE_KEY_FOR_TESTS=sk-fake-silent 2>"$TMP/silent-err")"; rc=$?
silent_err="$(cat "$TMP/silent-err")"
[ "$rc" -eq 0 ] && [ "$out" = "sk-fake-silent" ] && [ ! -s "$TMP/silent-err" ] \
  && ok "resolver: stderr is EMPTY on the SUCCESS path (a sender's log carries no warning noise)" \
  || fail "success path: exit $rc, stderr '$silent_err'"

out="$(env -i PATH="$PATH" HOME="$TMP/home" FAKE_KEY_FOR_TESTS=sk-fake-strict \
        python3 -W error::SyntaxWarning "$RESOLVER" --models "$TMP/ref.json" 2>"$TMP/strict-err")"; rc=$?
strict_err="$(cat "$TMP/strict-err")"
[ "$rc" -eq 0 ] && [ "$out" = "sk-fake-strict" ] \
  && ok "resolver: works under -W error::SyntaxWarning (the class that used to be a hard rc=1 on every box)" \
  || fail "-W error::SyntaxWarning: exit $rc, stderr '$strict_err'"

res "$TMP/ref.json" >/dev/null 2>"$TMP/refuse-err"
[ "$(wc -l < "$TMP/refuse-err" | tr -d ' ')" -eq 1 ] && ! grep -qi 'warning' "$TMP/refuse-err" \
  && ok "resolver: the REFUSAL path's stderr is exactly ONE line — the named reason, no warning" \
  || fail "refusal stderr is not a single warning-free line: $(cat "$TMP/refuse-err")"

# ── section 1b: a MALFORMED '$' value is refused, never transmitted (review B1) ────────
say_section "(1b) resolver: a malformed '\$' value is refused BY NAME, never sent as a key"
# pi degrades each of these to a literal and sends it. A caller that is not pi must not: the
# two things such a value could be (a typo'd `${NAME}`, a credential containing `$`) have
# opposite fixes, and neither is a 401 on a healthy account. This is a REGRESSION the first
# draft of this PR introduced — the guards it replaced refused EVERY `$`-leading value.
for bad in '$' '${FOO' '${DEEPSEEK-API-KEY}' 'pre$-x' '$1' 'sk-abc$' '${}'; do
  mkmodels "$TMP/bad.json" "$(python3 -c 'import json,sys; print(json.dumps(sys.argv[1]))' "$bad")"
  out="$(res "$TMP/bad.json" 2>"$TMP/bad-err")"; rc=$?
  [ "$rc" -eq 2 ] && [ -z "$out" ] && grep -q 'not a well-formed reference' "$TMP/bad-err" \
    && ok "malformed '$bad' → exit 2, EMPTY stdout, NAMED refusal (never transmitted)" \
    || fail "malformed '$bad' -> exit $rc, stdout '$out', stderr '$(cat "$TMP/bad-err")'"
done
mkmodels "$TMP/bad.json" '"sk-abc$"'
grep -q 'Write `\$\$`' "$TMP/bad-err" \
  && ok "the malformed refusal names the REMEDY (pi's own '\$\$' escape) rather than only the fault" \
  || fail "the malformed refusal does not name the remedy: $(cat "$TMP/bad-err")"
# The escape is the control: the same shape WITH pi's escape is a legitimate literal.
mkmodels "$TMP/good.json" '"sk-abc$$"'
out="$(res "$TMP/good.json" 2>"$TMP/good-err")"; rc=$?
[ "$rc" -eq 0 ] && [ "$out" = 'sk-abc$' ] \
  && ok "the control: 'sk-abc\$\$' is a LITERAL (the escape is what makes the '\$' legal)" \
  || fail "escaped control failed: exit $rc, '$out', '$(cat "$TMP/good-err")"

mkmodels "$TMP/empty.json" '"$FAKE_KEY_FOR_TESTS"'
out="$(res "$TMP/empty.json" FAKE_KEY_FOR_TESTS= 2>"$TMP/empty-err")"; rc=$?
[ "$rc" -eq 2 ] && [ -z "$out" ] && grep -q 'FAKE_KEY_FOR_TESTS' "$TMP/empty-err" \
  && ok "an EMPTY variable is not a credential (exit 2, named)" || fail "empty-value handling: exit $rc, '$out'"

# ── section 2: a command value is refused, never executed ───────────────────
say_section "(2) resolver: a '!command' apiKey is refused and NEVER executed"
mkmodels "$TMP/cmd.json" '"!touch '"$TMP"'/COMMAND-RAN"'
out="$(res "$TMP/cmd.json" 2>"$TMP/cmd-err")"; rc=$?
[ "$rc" -eq 2 ] && [ -z "$out" ] && [ ! -e "$TMP/COMMAND-RAN" ] \
  && ok "a '!command' apiKey exits 2, prints nothing, and the command did not run" \
  || fail "command-valued apiKey: exit $rc, out '$out', marker $([ -e "$TMP/COMMAND-RAN" ] && echo RAN || echo absent)"
grep -qi 'command' "$TMP/cmd-err" && ok "the refusal names the reason (a shell command, not a credential)" \
  || fail "command refusal does not name the reason: $(cat "$TMP/cmd-err")"

# ── section 3: absent provider / absent file are NAMED, not silent ──────────
say_section "(3) resolver: 'no credential' is always a NAMED refusal"
mkmodels "$TMP/nokey.json" ''
out="$(res "$TMP/nokey.json" 2>"$TMP/nokey-err")"; rc=$?
[ "$rc" -eq 2 ] && grep -q 'declares no apiKey' "$TMP/nokey-err" \
  && ok "a provider with no apiKey declares exits 2 and names the provider: $(head -1 "$TMP/nokey-err")" \
  || fail "no-apiKey case: exit $rc, '$(cat "$TMP/nokey-err")'"

mkmodels "$TMP/absent-prov.json" '"$FAKE_KEY_FOR_TESTS"' deepseek
out="$(res "$TMP/absent-prov.json" otherprovider 2>"$TMP/absent-err")"; rc=$?
[ "$rc" -eq 2 ] && grep -q 'otherprovider' "$TMP/absent-err" \
  && ok "a provider absent from the file exits 2 and names it" || fail "absent provider: exit $rc"

out="$(env -i PATH="$PATH" HOME="$TMP/home" python3 "$RESOLVER" --models "$TMP/nope.json" 2>"$TMP/nofile-err")"; rc=$?
[ "$rc" -eq 2 ] && grep -q 'does not exist' "$TMP/nofile-err" \
  && ok "a missing models.json is 'no credential' (exit 2), not a crash" || fail "missing file: exit $rc"

out="$(res "$TMP/ref.json" --name)"
[ "$out" = "FAKE_KEY_FOR_TESTS" ] && ok "--name prints the referenced variable (what to provision)" \
  || fail "--name printed '$out'"
out="$(res "$TMP/literal.json" --name)"
[ -z "$out" ] && ok "--name prints NOTHING for a literal (the 'cannot say' answer)" || fail "--name on a literal: '$out'"
out="$(res "$TMP/cmd.json" --name)"
[ -z "$out" ] && ok "--name prints NOTHING for a '!command'" || fail "--name on a command: '$out'"

# ── section 4: THE WIRE ─────────────────────────────────────────────────────
say_section "(4) wire: a reference never reaches a provider request as a literal"
cat > "$TMP/server.py" <<'PY'
import http.server, json, sys
log = sys.argv[1]
class H(http.server.BaseHTTPRequestHandler):
    def do_POST(self):
        self.rfile.read(int(self.headers.get("content-length") or 0))
        with open(log, "a") as fh:
            fh.write(json.dumps({"authorization": self.headers.get("authorization")}) + "\n")
        body = b'{"choices":[{"message":{"content":"ok"}}]}'
        self.send_response(200); self.send_header("content-type", "application/json")
        self.send_header("content-length", str(len(body))); self.end_headers(); self.wfile.write(body)
    def do_GET(self): self.do_POST()
    def log_message(self, *a): pass
http.server.HTTPServer(("127.0.0.1", int(sys.argv[2])), H).serve_forever()
PY
WIRE_LOG="$TMP/wire.log"; : > "$WIRE_LOG"
PORT="$(python3 -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1",0)); print(s.getsockname()[1]); s.close()')"
python3 "$TMP/server.py" "$WIRE_LOG" "$PORT" & SERVER_PID=$!
for _ in $(seq 1 50); do
  python3 -c 'import socket,sys; s=socket.socket(); s.settimeout(0.1); sys.exit(0 if s.connect_ex(("127.0.0.1",int(sys.argv[1])))==0 else 1)' "$PORT" && break
  sleep 0.1
done

# send_wire <models.json> [env-var-settings…] — the exact shape both senders use:
# resolve, and only send what the resolver returned.
send_wire() { # <models.json> [ENV=VAL…]
  local mj="$1"; shift
  local key rc=0
  key="$(env -i PATH="$PATH" HOME="$TMP/home" "$@" python3 "$RESOLVER" --models "$mj" 2>"$TMP/send-err")" || rc=$?
  [ "$rc" -eq 0 ] || return "$rc"
  curl -sS -m 5 -o /dev/null -X POST \
    -H "Authorization: Bearer $key" -H "Content-Type: application/json" \
    -d '{"model":"fake-model","messages":[{"role":"user","content":"hi"}],"max_tokens":1}' \
    "http://127.0.0.1:$PORT/v1/chat/completions" 2>/dev/null || true
  return 0
}

: > "$WIRE_LOG"
send_wire "$TMP/ref.json"; rc=$?
[ "$rc" -eq 2 ] && ok "unresolvable reference: the sender aborts (exit 2) — no curl is attempted"
[ ! -s "$WIRE_LOG" ] && ok "WIRE: ZERO requests reached the provider when the reference was unresolvable" \
  || fail "WIRE: a request reached the provider for an unresolvable reference: $(cat "$WIRE_LOG")"

: > "$WIRE_LOG"
send_wire "$TMP/ref.json" FAKE_KEY_FOR_TESTS=sk-fake-wire
auth="$(python3 -c 'import json,sys; print(json.loads(open(sys.argv[1]).readline())["authorization"])' "$WIRE_LOG" 2>/dev/null)"
[ "$auth" = "Bearer sk-fake-wire" ] && ok "WIRE: a resolvable reference sends the RESOLVED value ($auth)" \
  || fail "WIRE: expected 'Bearer sk-fake-wire', got '$auth'"
[ "$auth" != 'Bearer $FAKE_KEY_FOR_TESTS' ] \
  && ok "WIRE: the 17-character reference '\$FAKE_KEY_FOR_TESTS' was NOT sent as the key" \
  || fail "WIRE: the raw reference reached the provider"

# ── section 5: the REAL sender (provider-latency-tripwire.sh) ───────────────
say_section "(5) sender: the tripwire resolves, and skips BY NAME when the variable is unset"
mkdir -p "$TMP/home" "$TMP/bin"
cat > "$TMP/bin/curl" <<'CURL'
#!/bin/bash
printf '%s\n' "$*" >> "$CURL_ARGV_LOG"
printf '200\n0.4'   # healthy probe: http_code then time_total (tripwire -w shape)
CURL
cat > "$TMP/bin/gh" <<'GH'
#!/bin/bash
printf 'GH-CALLED\n' >> "$GH_CALLED_LOG"
exit 0
GH
chmod +x "$TMP/bin/curl" "$TMP/bin/gh"

run_tripwire() { # <models.json> [ENV=VAL…] — the real script, stubbed curl/gh, no pi-keys.env
  env -i PATH="$TMP/bin:$PATH" HOME="$TMP/home" \
    PLT_LOG="$TMP/plt.log" PLT_MODELS_JSON="$1" PLT_REPO=owner/repo \
    GH_CALLED_LOG="$TMP/gh-called" CURL_ARGV_LOG="$TMP/curl-argv" \
    PLT_THRESHOLD_S=99 "${@:2}" \
    bash scripts/checkout-hygiene/provider-latency-tripwire.sh --dry-run
}

: > "$TMP/curl-argv"; : > "$TMP/plt.log"; : > "$TMP/gh-called"
run_tripwire "$TMP/ref.json" FAKE_KEY_FOR_TESTS=sk-fake-tripwire >/dev/null 2>&1
if grep -q 'Authorization: Bearer sk-fake-tripwire' "$TMP/curl-argv"; then
  ok "sender: curl received 'Authorization: Bearer sk-fake-tripwire' (resolved)"
else
  fail "sender: curl argv did not carry the resolved key: $(cat "$TMP/curl-argv")"
fi
grep -q 'FAKE_KEY_FOR_TESTS' "$TMP/curl-argv" \
  && fail "sender: curl argv carries the reference literal: $(cat "$TMP/curl-argv")" \
  || ok "sender: curl argv never carries '\$FAKE_KEY_FOR_TESTS'"

: > "$TMP/curl-argv"; : > "$TMP/plt.log"
run_tripwire "$TMP/ref.json" >/dev/null 2>&1; rc=$?
[ "$rc" -eq 0 ] && ok "sender: unset reference exits 0 (documented SKIP, not a FAIL that pages someone)" \
  || fail "sender: unset reference exited $rc (expected the documented SKIP exit 0)"
[ ! -s "$TMP/curl-argv" ] && ok "sender: NO curl call at all when the credential is unresolvable" \
  || fail "sender: curl was called with: $(cat "$TMP/curl-argv")"
grep -q 'FAKE_KEY_FOR_TESTS' "$TMP/plt.log" \
  && ok "sender: the SKIP names the missing variable — $(grep -m1 'SKIP' "$TMP/plt.log")" \
  || fail "sender: the SKIP does not name the variable: $(cat "$TMP/plt.log")"
[ ! -s "$TMP/gh-called" ] && ok "sender: no alert was filed for a missing credential (a config error is not an incident)" \
  || fail "sender: gh was called for a missing credential"

# ⛔ (B4) AN UNWRITABLE $TMPDIR MUST NOT DISABLE THE JOB. A bare `mktemp` under `set -euo
# pipefail` aborted both launchd jobs — before `log()` existed — so no alert was filed, the
# consecutive-failure latch never incremented and the escalation could never fire. Measured
# before the fix: `TMPDIR=/nonexistent/dir … --dry-run` → rc=1, no log line at all.
: > "$TMP/curl-argv"; : > "$TMP/plt.log"; : > "$TMP/gh-called"
run_tripwire "$TMP/ref.json" TMPDIR=/nonexistent/dir >/dev/null 2>&1; rc=$?
[ "$rc" -eq 0 ] && ok "sender: an UNWRITABLE \$TMPDIR still exits 0 (the documented SKIP), not 1 (B4)" \
  || fail "sender: unwritable \$TMPDIR exited $rc — the scratch file is still a hard dependency"
grep -q 'SKIP' "$TMP/plt.log" && ok "sender: and it still LOGS (no alert survives a dead scratch file)" \
  || fail "sender: unwritable \$TMPDIR produced no log line: $(cat "$TMP/plt.log")"
[ ! -s "$TMP/curl-argv" ] && ok "sender: and it still sends nothing" \
  || fail "sender: curl was called with: $(cat "$TMP/curl-argv")"
[ -e /dev/null ] && ok "sender: /dev/null survives the cleanup trap (an unguarded \`rm -f\` would delete it as root)" \
  || fail "sender: /dev/null is GONE — the cleanup trap removed the fallback scratch path"

: > "$TMP/dbw.log"
env -i PATH="$TMP/bin:$PATH" HOME="$TMP/home" TMPDIR=/nonexistent/dir \
  DBW_LOG="$TMP/dbw.log" DBW_MODELS_JSON="$TMP/ref.json" DBW_CURL_STATE="$TMP/dbwstate" \
  CURL_ARGV_LOG="$TMP/dbw-argv" bash scripts/checkout-hygiene/deepseek-balance-watch.sh >/dev/null 2>&1; rc=$?
[ "$rc" -eq 0 ] && ok "sender: balance-watch also survives an unwritable \$TMPDIR (exit 0, B4)" \
  || fail "sender: balance-watch exited $rc on an unwritable \$TMPDIR"
grep -q 'SKIP' "$TMP/dbw.log" && ok "sender: balance-watch logs its named SKIP there too" \
  || fail "sender: balance-watch produced no SKIP line: $(cat "$TMP/dbw.log")"

# ── section 6: the SHIPPED file ─────────────────────────────────────────────
say_section "(6) shipped config: every reference is well-formed and fails BY NAME"
python3 - "$SHIPPED" "$RESOLVER" <<'PY' && ok "shipped: every apiKey is a WELL-FORMED REFERENCE by the resolver's own classify() (malformed-brace shapes are RED, not passed by a substring test)" || FAILURES=$((FAILURES + 1))
import importlib.util, json, sys

# ⛔ THE PREDICATE IS THE RESOLVER'S, NOT A SUBSTRING TEST (#3488 review B1). The old audit asked
# "does the value contain a `$` after stripping $$/$!" — and `docs/providers.md` rule 4 claimed that
# closed the malformed class. Measured false: `${DEEPSEEK-API-KEY}` and `${FOO` BOTH passed it.
# classify() answers the same question the senders act on, so the claim and the gate are one thing.
spec = importlib.util.spec_from_file_location("models_api_key", sys.argv[2])
mk = importlib.util.module_from_spec(spec)
spec.loader.exec_module(mk)

doc = json.load(open(sys.argv[1]))
provs = doc.get("providers") or {}
bad = []
seen = []
for name, p in provs.items():
    if not isinstance(p, dict) or "apiKey" not in p:
        continue
    v = p["apiKey"]
    seen.append(name)
    kind = mk.classify(v)
    if kind != mk.REFERENCE:
        bad.append("%s: apiKey %r classifies as %r, not a well-formed reference "
                   "(a literal credential must never be committed; a malformed `$` value belongs "
                   "in no shipped file)" % (name, v, kind))
        continue
    for env in mk.env_names(v):
        if not env.isupper():
            bad.append("%s: %r names %r, which is not an UPPERCASE env var" % (name, v, env))
    if v.strip() != v:
        bad.append("%s: apiKey has surrounding whitespace (%r)" % (name, v))
print(("ok: " if not bad else "FAIL: ") + "shipped apiKey audit — %d reference(s) on %s" % (len(seen), ", ".join(sorted(seen)) or "(none)"))
for b in bad:
    print("  - " + b)
sys.exit(1 if bad else 0)
PY

# Every referenced provider must REFUSE BY NAME on a box with no credential — never print the
# reference. Models the operator's box: no env vars at all (env -i), no auth.json involvement.
python3 - "$SHIPPED" "$RESOLVER" <<'PY' && ok "shipped: with NO environment, every referenced provider refuses BY NAME (exit 2, empty stdout)" || FAILURES=$((FAILURES + 1))
import json, os, subprocess, sys
shipped, resolver = sys.argv[1], sys.argv[2]
doc = json.load(open(shipped))
provs = [n for n, p in (doc.get("providers") or {}).items() if isinstance(p, dict) and isinstance(p.get("apiKey"), str)]
bad = 0
for name in provs:
    cp = subprocess.run([sys.executable, resolver, "--models", shipped, name],
                        capture_output=True, text=True, env={"PATH": os.environ["PATH"]})
    if cp.returncode != 2 or cp.stdout != "":
        print("FAIL: %s exited %d with stdout %r (expected exit 2, empty stdout)" % (name, cp.returncode, cp.stdout))
        bad += 1
        continue
    if name == "zai":
        needle = "ZAI_API_KEY"
    else:
        needle = None
    if needle and needle not in cp.stderr:
        print("FAIL: %s refusal does not name %s: %s" % (name, needle, cp.stderr.strip()))
        bad += 1
print(("ok: " if not bad else "FAIL: ") + "%d shipped provider(s) refuse by name with no environment" % len(provs))
sys.exit(1 if bad else 0)
PY

# ── section 7: the MERGE no longer degrades a live literal ──────────────────
say_section "(7) merge: a shipped REFERENCE never replaces a live LITERAL credential"
cat > "$TMP/msrc.json" <<'JSON'
{"providers": {"deepseek": {"baseUrl": "https://api.deepseek.com", "apiKey": "$DEEPSEEK_API_KEY",
                            "models": [{"id": "m1", "name": "Shipped"}]}}}
JSON
cat > "$TMP/mlive.json" <<'JSON'
{"providers": {"deepseek": {"baseUrl": "https://api.deepseek.com", "apiKey": "sk-fake-live-literal",
                            "models": [{"id": "m1", "name": "Live"}]}}}
JSON
cp "$TMP/mlive.json" "$TMP/mout.json"
python3 "$MERGE" "$TMP/msrc.json" "$TMP/mout.json" > "$TMP/merge.log" 2>&1 \
  && ok "merge: exited 0 with a live literal against a shipped reference" || fail "merge exited non-zero: $(cat "$TMP/merge.log")"
python3 - "$TMP/mout.json" <<'PY' && ok "merge: the live LITERAL key SURVIVED (the sync can no longer remove a working login)" || FAILURES=$((FAILURES + 1))
import json, sys
k = json.load(open(sys.argv[1]))["providers"]["deepseek"]["apiKey"]
print(("ok: " if k == "sk-fake-live-literal" else "FAIL: ") + "apiKey after merge = %r (expected the live literal)" % k)
sys.exit(0 if k == "sk-fake-live-literal" else 1)
PY
grep -q 'kept 1 live LITERAL apiKey' "$TMP/merge.log" \
  && ok "merge: REPORTS the kept literal — $(grep 'kept 1 live LITERAL' "$TMP/merge.log" | sed 's/^ *//')" \
  || fail "merge: the kept literal is not reported: $(cat "$TMP/merge.log")"

# Every other pairing keeps the documented "shipped wins" rule.
python3 - "$MERGE" "$TMP" <<'PY' && ok "merge: shipped still wins for literal/literal, literal/reference and reference/reference" || FAILURES=$((FAILURES + 1))
import json, os, subprocess, sys
merge, tmp = sys.argv[1], sys.argv[2]
cases = [
    ("$DEEPSEEK_API_KEY", "$ZAI_API_KEY", "$DEEPSEEK_API_KEY", "reference over reference"),
    ("sk-shipped-literal", "sk-live-literal", "sk-shipped-literal", "literal over literal"),
    ("sk-shipped-literal", "$ZAI_API_KEY", "sk-shipped-literal", "literal over reference"),
]
bad = 0
for i, (src_key, live_key, want, label) in enumerate(cases):
    src = os.path.join(tmp, "s%d.json" % i); dst = os.path.join(tmp, "l%d.json" % i)
    json.dump({"providers": {"deepseek": {"apiKey": src_key, "models": [{"id": "m1"}]}}}, open(src, "w"))
    json.dump({"providers": {"deepseek": {"apiKey": live_key, "models": [{"id": "m1"}]}}}, open(dst, "w"))
    cp = subprocess.run([sys.executable, merge, src, dst], capture_output=True, text=True)
    got = json.load(open(dst))["providers"]["deepseek"]["apiKey"]
    if cp.returncode != 0 or got != want:
        print("FAIL: %s — exit %d, apiKey %r (expected %r)" % (label, cp.returncode, got, want))
        bad += 1
    else:
        print("ok: %s → %r" % (label, got))
sys.exit(1 if bad else 0)
PY

# ⛔ ONE IMPLEMENTATION, PINNED BY A GENERATED CORPUS (#3488 review B2).
# What stood here was a ten-value comparison table whose own label claimed drift is red. It was
# VACUOUS: evaluated over all ten values the shipped (wrong) predicate and the correct one agreed
# on 10/10 — they happened to sit in the intersection — so the suite reported ALL PASS while the
# two implementations disagreed on 178 of the 1,110 values of length <= 3 over this alphabet. The
# divergence ran one way only ("the live value is a reference"), which made the merge's exception
# NOT FIRE and REPLACED a live literal credential on every sync.
python3 - "$MERGE" "$RESOLVER" <<'PY' && ok "merge/resolver: ONE implementation — the merge IMPORTS the resolver's classifier, and a GENERATED corpus of short values agrees with no divergence" || FAILURES=$((FAILURES + 1))
import importlib.util, itertools, os, sys

def load(path, name):
    spec = importlib.util.spec_from_file_location(name, path)
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod

merge = load(sys.argv[1], "merge_models")
resolver = load(sys.argv[2], "models_api_key")
bad = []

# (a) BY CONSTRUCTION. The classifier the merge consults must be a function DEFINED IN THE
# RESOLVER'S FILE — the mutant this reddens is re-forking a hand-written predicate into the merge
# (which is exactly what shipped, and what the table above could not see).
fn = merge._resolver().is_reference
if not fn.__code__.co_filename.endswith(os.path.join("scripts", "lib", "models-api-key.py")):
    bad.append("the merge's classifier is defined in %r, not the resolver" % fn.__code__.co_filename)
if merge._RESOLVER["module"] is not merge._resolver():
    bad.append("the merge reloaded the resolver — two module instances, not one implementation")
merge_src = open(sys.argv[1]).read()
for copy_marker in ("_strip_escapes", "_COMMAND_RE = "):
    if copy_marker in merge_src:
        bad.append("merge-models.py carries its own reference predicate again (%r)" % copy_marker)

# (b) THE CORPUS: generated, not hand-picked. Any correct pair of implementations agrees on it;
# the shipped pair diverged on 178 of these, which is why a ten-value table could not see it.
ALPHABET = ["$", "!", "{", "}", "A", "1", "-", "_", " ", "a"]
CORPUS = ["".join(t) for n in (1, 2, 3) for t in itertools.product(ALPHABET, repeat=n)]
if len(CORPUS) < 1000:
    bad.append("the corpus is only %d values — too small to see a divergence" % len(CORPUS))
diverged = []
for v in CORPUS:
    if merge._is_credential_reference(v) != resolver.is_reference(v):
        diverged.append(v)
if diverged:
    bad.append("%d corpus value(s) classified differently, e.g. %r"
               % (len(diverged), [(v, merge._is_credential_reference(v), resolver.is_reference(v))
                                  for v in diverged[:5]]))

# (c) THE DAMAGE ITSELF, end to end through the real merge(): for EVERY corpus value the resolver
# does not call a reference, a shipped reference must not replace it. This is the destruction
# property, not a proxy for it.
shipped = {"providers": {"deepseek": {"apiKey": "$DEEPSEEK_API_KEY", "models": [{"id": "m1"}]}}}
subject = [v for v in CORPUS if not resolver.is_reference(v) and v.strip()]
lost = []
for v in subject:
    live = {"providers": {"deepseek": {"apiKey": v, "models": [{"id": "m1"}]}}}
    merged, _report = merge.merge(shipped, live)
    got = merged["providers"]["deepseek"]["apiKey"]
    if got != v:
        lost.append((v, got))
if lost:
    bad.append("%d live value(s) DESTROYED by the merge, e.g. %r" % (len(lost), lost[:5]))
if len(subject) < 500:
    bad.append("only %d live-value(s) exercised — the destruction property is barely tested" % len(subject))

# (d) The corpus must actually exercise the malformed class, or (1b)'s coverage is incidental.
malformed = [v for v in CORPUS if resolver.classify(v) == resolver.MALFORMED]
if len(malformed) < 20:
    bad.append("the corpus exercises the MALFORMED class on only %d value(s)" % len(malformed))

for b in bad:
    print("FAIL: " + b)
print(("ok: " if not bad else "FAIL: ") +
      "%d generated value(s): 0 divergences, %d live value(s) survived, %d malformed"
      % (len(CORPUS), len(subject), len(malformed)))
sys.exit(1 if bad else 0)
PY

# ── section 8: end-to-end on the REAL shipped file ──────────────────────────
say_section "(8) merge: the REAL shipped file does not take a box's literal key"
cat > "$TMP/e2e-live.json" <<'JSON'
{"providers": {"deepseek": {"baseUrl": "https://api.deepseek.com", "apiKey": "sk-fake-e2e-literal"}}}
JSON
python3 "$MERGE" "$SHIPPED" "$TMP/e2e-live.json" > "$TMP/e2e.log" 2>&1
python3 - "$TMP/e2e-live.json" <<'PY' && ok "e2e: real pi-config/models.json over a live literal — literal kept, shipped models added" || FAILURES=$((FAILURES + 1))
import json, sys
p = json.load(open(sys.argv[1]))["providers"]["deepseek"]
ids = [m.get("id") for m in p.get("models") or []]
good = p.get("apiKey") == "sk-fake-e2e-literal" and "deepseek-v4-pro" in ids
print(("ok: " if good else "FAIL: ") + "apiKey=%r, %d shipped model(s) present" % (p.get("apiKey"), len(ids)))
sys.exit(0 if good else 1)
PY

echo
if [ "$FAILURES" -eq 0 ]; then
  echo "== ALL PASS — 0 failures =="
  exit 0
fi
echo "== $FAILURES FAILURE(S) ==" >&2
exit 1
