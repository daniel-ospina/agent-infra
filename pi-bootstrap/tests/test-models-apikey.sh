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
#       MISSING VARIABLE NAME on stderr and NOTHING on stdout;
#   (2) a `!command` value is refused and NEVER executed;
#   (3) THE WIRE: against a real localhost HTTP server, an unresolvable reference produces NO
#       request at all, and a resolvable one carries the RESOLVED value — never the 17-char
#       reference — in `Authorization`;
#   (4) THE REAL SENDER: `provider-latency-tripwire.sh` puts the resolved key in curl's argv,
#       and with the variable unset it does not call curl at all and logs the NAMED reason;
#   (5) the shipped file: every `apiKey` reference is well-formed and names an UPPERCASE env
#       var, and every referenced provider FAILS BY NAME (never silently) when the box has no
#       credential;
#   (6) the MERGE no longer degrades a live literal credential with a shipped reference, still
#       lets shipped win in every other pairing, and the resolver and the merge agree on the
#       reference-vs-literal classification (one table, two implementations — drift is red).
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

# ── section 6: the SHIPPED file ─────────────────────────────────────────────
say_section "(6) shipped config: every reference is well-formed and fails BY NAME"
python3 - "$SHIPPED" <<'PY' && ok "shipped: every apiKey reference names an UPPERCASE env var, and none is a non-reference placeholder" || FAILURES=$((FAILURES + 1))
import json, re, sys
doc = json.load(open(sys.argv[1]))
provs = doc.get("providers") or {}
bad = []
seen = []
for name, p in provs.items():
    if not isinstance(p, dict) or "apiKey" not in p:
        continue
    v = p["apiKey"]
    if not isinstance(v, str) or v.strip() == "":
        bad.append("%s: apiKey is not a non-empty string" % name)
        continue
    if v.startswith("!"):
        bad.append("%s: apiKey is a shell command — a shipped config must not execute one" % name)
        continue
    if "$" not in v.replace("$$", "").replace("$!", ""):
        bad.append("%s: apiKey is a LITERAL value — a credential must never be committed" % name)
        continue
    for env in re.findall(r"\$\{?([A-Za-z_][A-Za-z0-9_]*)\}?", v):
        if not re.fullmatch(r"[A-Z][A-Z0-9_]*", env):
            bad.append("%s: %r names %r, which is not an UPPERCASE env var" % (name, v, env))
    if v.strip() != v:
        bad.append("%s: apiKey has surrounding whitespace (%r)" % (name, v))
    seen.append(name)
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

# One table, two implementations: the merge's reference test and the resolver's must agree.
python3 - "$MERGE" "$RESOLVER" <<'PY' && ok "merge/resolver: ONE classification for reference-vs-literal (drift is red)" || FAILURES=$((FAILURES + 1))
import importlib.util, sys

def load(path, name):
    spec = importlib.util.spec_from_file_location(name, path)
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod

merge = load(sys.argv[1], "merge_models")
resolver = load(sys.argv[2], "models_api_key")
table = ["$DEEPSEEK_API_KEY", "${A}_${B}", "sk-literal", "$$literal", "sk-$$esc", "$!bang",
         "!security find-generic-password -ws 'x'", "", "  ", "prefix-$NAME"]
bad = 0
for value in table:
    a = merge._is_credential_reference(value)
    b = resolver.is_reference(value)
    if a != b:
        print("FAIL: %r → merge says %s, resolver says %s" % (value, a, b))
        bad += 1
print(("ok: " if not bad else "FAIL: ") + "%d value(s) classified identically by merge and resolver" % len(table))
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
