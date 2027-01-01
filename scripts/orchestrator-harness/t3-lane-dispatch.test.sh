#!/usr/bin/env bash
# t3-lane-dispatch.test.sh — regression suite for scripts/orchestrator-harness/t3-lane-dispatch.sh (#4952)
set -u

HERE="$(cd "$(dirname "$0")" && pwd -P)"
ROOT="$(cd "$HERE/../.." && pwd -P)"
SUT="$HERE/t3-lane-dispatch.sh"

PASS=0
FAIL=0

ck() { # <desc> <0=pass, nonzero=fail>
  local desc="$1" ok="$2"
  if [ "$ok" -eq 0 ]; then
    printf '  PASS  %s\n' "$desc"
    PASS=$((PASS + 1))
  else
    printf '  FAIL  %s\n' "$desc"
    FAIL=$((FAIL + 1))
  fi
}

jsonf() { # <key> <json>
  python3 - "$1" "$2" <<'PY'
import json, sys
key, raw = sys.argv[1], sys.argv[2]
try:
    d = json.loads(raw.strip()[raw.strip().find("{"):])
    v = d.get(key, "")
    if isinstance(v, bool):
        print("true" if v else "false")
    elif v is None:
        print("")
    else:
        print(str(v))
except Exception:
    print("")
PY
}

TMP="$(mktemp -d "${TMPDIR:-/tmp}/t3ld-test.XXXXXX")"
trap 'rm -rf "$TMP"' EXIT

echo "==> t3-lane-dispatch.test.sh ($HERE)"

# The default fixture declares only Pi. Exercise Codex explicitly in T26+.
unset T3_LANE_PROVIDER T3_LANE_MODEL PI_LANE_PROVIDER PI_LANE_MODEL MODEL
# Prepare isolated HOME / T3CODE_HOME / O / stub bin / project repo
H="$TMP/home"
O="$TMP/o"
BIN="$TMP/bin"
PROJ="$TMP/tortoise"
mkdir -p "$H/.t3/userdata" "$O/bg" "$BIN" "$PROJ"
printf '11111111-2222-3333-4444-555555555555\n' > "$H/.t3/userdata/environment-id"
cat > "$H/.t3/userdata/settings.json" <<'JSON'
{"providerInstances":{"pi":{"driver":"pi","enabled":true,"usageAccess":"allowed"}}}
JSON
git -C "$PROJ" init -q -b main

# Valid brief generated from real brief-gate.sh so we test the shipped contract.
GOOD_BRIEF="$TMP/good-brief.md"
{
  printf '# Test task\n\n'
  bash "$HERE/brief-gate.sh" --section worker
  printf '\nDo the read-only smoke test.\n'
} > "$GOOD_BRIEF"
BAD_BRIEF="$TMP/bad-brief.md"
printf 'Do the thing with no contract.\n' > "$BAD_BRIEF"

# Stub t3 CLI recording calls and stdin payload.
STUB_LOG="$TMP/t3-calls.jsonl"
: > "$STUB_LOG"
cat > "$BIN/tailscale" <<'PY'
#!/usr/bin/env python3
import json, os, sys
argv = sys.argv[1:]
mode = os.environ.get("TS_STUB_MODE", "stopped")
if argv[:2] == ["status", "--json"]:
    if mode == "serve" or mode == "wrong-port" or mode == "non-https":
        print(json.dumps({"BackendState": "Running", "Self": {"Online": True}}))
    elif mode == "offline":
        print(json.dumps({"BackendState": "Running", "Self": {"Online": False}}))
    else:
        print(json.dumps({"BackendState": "Stopped", "Self": {"Online": False}}))
    raise SystemExit(0)
if argv[:3] == ["serve", "status", "--json"]:
    if mode in ("serve", "offline"):
        print(json.dumps({
            "TCP": {"443": {"HTTPS": True}},
            "Web": {"pi-cell-2.tail31cb1d.ts.net:443": {"Handlers": {"/": {"Proxy": "http://127.0.0.1:3773"}}}},
        }))
    elif mode == "wrong-port":
        print(json.dumps({
            "TCP": {"443": {"HTTPS": True}},
            "Web": {"pi-cell-2.tail31cb1d.ts.net:443": {"Handlers": {"/": {"Proxy": "http://127.0.0.1:8080"}}}},
        }))
    elif mode == "non-https":
        print(json.dumps({
            "TCP": {"443": {"HTTPS": False}},
            "Web": {"pi-cell-2.tail31cb1d.ts.net:443": {"Handlers": {"/": {"Proxy": "http://127.0.0.1:3773"}}}},
        }))
    else:
        print("{}")
    raise SystemExit(0)
print("{}")
PY
chmod 755 "$BIN/tailscale"
cat > "$BIN/t3" <<'PY'
#!/usr/bin/env python3
import json, os, sys
argv = sys.argv[1:]
stdin_text = ""
if argv and argv[0] in ("thread",) and "-" in argv:
    stdin_text = sys.stdin.read()
with open(os.environ["T3_STUB_LOG"], "a", encoding="utf-8") as fh:
    fh.write(json.dumps({"argv": argv, "stdin": stdin_text}) + "\n")

if argv == ["--version"]:
    print("t3 v0.1.16")
    raise SystemExit(0)
if argv[:2] == ["status", "--json"]:
    if os.environ.get("T3_STUB_NULL_SERVICE", "0") == "1":
        print(json.dumps({"service": None, "lan": None}))
        raise SystemExit(0)
    svc = os.environ.get("T3_STUB_SERVICE", "1") == "1"
    lan = os.environ.get("T3_STUB_LAN", "0") == "1"
    print(json.dumps({"service": {"installed": svc}, "lan": {"enabled": lan}}))
    raise SystemExit(0)
if argv[:3] == ["connect", "status", "--json"]:
    reach = os.environ.get("T3_STUB_REACH", "1") == "1"
    print(json.dumps({"reachability": {"status": "reachable"} if reach else None}))
    raise SystemExit(0)
if argv[:2] == ["thread", "list"]:
    if os.environ.get("T3_STUB_PROJECT_OK", "1") != "1":
        sys.stderr.write("No T3 Code project matches\n")
        raise SystemExit(1)
    print("[]")
    raise SystemExit(0)
if argv[:2] == ["thread", "start"]:
    if os.environ.get("T3_STUB_NO_THREAD_ID", "0") == "1":
        print(json.dumps({}))
        raise SystemExit(0)
    if os.environ.get("T3_STUB_DONE"):
        print(json.dumps({"threadId": "mcp:abc-123", "runId": "run:abc-123:1",
                          "status": "completed", "reply": "Done. PR green."}))
        raise SystemExit(0)
    if os.environ.get("T3_STUB_WAIT_RC"):
        rc = int(os.environ["T3_STUB_WAIT_RC"])
        print(json.dumps({"threadId": "mcp:wait-1", "runId": "run:wait-1",
                          "status": "waiting" if rc == 2 else "failed", "reply": "need input"}))
        raise SystemExit(rc)
    print(json.dumps({"threadId": "mcp:abc-123", "runId": "run:abc-123:1"}))
    raise SystemExit(0)
if argv[:2] == ["thread", "show"]:
    tid = argv[2]
    st = os.environ.get("T3_STUB_STATUS", "running")
    wait = os.environ.get("T3_STUB_WAITING", "0") == "1"
    prc = "bad" if os.environ.get("T3_STUB_BAD_PENDING", "0") == "1" else (1 if wait else 0)
    print(json.dumps({
        "thread": {
            "threadId": tid,
            "status": st,
            "waitingForInput": wait,
            "pendingRequestCount": prc,
            "branch": "feat/4952-demo",
            "worktreePath": "/tmp/wt-4952",
            "link": "https://app.t3.codes/threads/11111111/mcp%3Aabc-123",
            "latestRunId": "run:abc-123:1",
        },
        "error": None,
    }))
    if os.environ.get("T3_STUB_TRAILING", "0") == "1":
        print("trailing diagnostic line")
    raise SystemExit(0)
if argv[:2] == ["thread", "send"]:
    print(json.dumps({"sent": True, "threadId": argv[2], "messageLen": len(stdin_text)}))
    raise SystemExit(0)
sys.stderr.write("unexpected stub argv: %r\n" % (argv,))
raise SystemExit(9)
PY
chmod +x "$BIN/t3"

# Neutralise spawn-gate disk floor so tests grade logic, not host free space.
export DISK_MIN_FREE_MB=1 DISK_LANE_TREE_MB=0 DISK_LANE_SELF_MB=0 DISK_LANE_RESERVE_MB=0
export MEM_MIN_AVAIL_MB=1 MAX_LOAD=99999

# T1: --probe eligible
p_out="$(HOME="$H" T3CODE_HOME="$H/.t3" T3_STUB_LOG="$STUB_LOG" PATH="$BIN:$PATH" \
  bash "$SUT" --probe --json 2>/dev/null)"; p_rc=$?
ck "T1 probe eligible returns rc=0 and eligible=true (rc=$p_rc)" \
  "$([ "$p_rc" -eq 0 ] && [ "$(jsonf eligible "$p_out")" = "true" ] && [ "$(jsonf environment_id "$p_out")" = "11111111-2222-3333-4444-555555555555" ] && echo 0 || echo 1)"

# T2: --probe ineligible when T3 Connect unreachable & LAN off
p2_out="$(HOME="$H" T3CODE_HOME="$H/.t3" T3_STUB_LOG="$STUB_LOG" T3_STUB_REACH=0 PATH="$BIN:$PATH" \
  bash "$SUT" --probe --json 2>/dev/null)"; p2_rc=$?
ck "T2 probe ineligible returns rc=78 when unreachable (rc=$p2_rc)" \
  "$([ "$p2_rc" -eq 78 ] && [ "$(jsonf eligible "$p2_out")" = "false" ] && echo 0 || echo 1)"

# T3: --probe ineligible when provider=pi disabled in settings.json
H_NOPI="$TMP/home-nopi"
mkdir -p "$H_NOPI/.t3/userdata"
printf '{"providerInstances":{}}\n' > "$H_NOPI/.t3/userdata/settings.json"
p3_out="$(HOME="$H_NOPI" T3CODE_HOME="$H_NOPI/.t3" T3_STUB_LOG="$STUB_LOG" PATH="$BIN:$PATH" \
  bash "$SUT" --probe --provider pi --json 2>/dev/null)"; p3_rc=$?
ck "T3 probe ineligible when pi provider disabled (rc=$p3_rc)" \
  "$([ "$p3_rc" -eq 78 ] && [ "$(jsonf provider_enabled "$p3_out")" = "false" ] && echo 0 || echo 1)"

# T4: foreground brief-gate refuses bad brief with rc=80 before t3 thread start
: > "$STUB_LOG"
b_out="$(HOME="$H" T3CODE_HOME="$H/.t3" T3_STUB_LOG="$STUB_LOG" O="$O" PATH="$BIN:$PATH" \
  bash "$SUT" --name bad-lane --project "$PROJ" --brief "$BAD_BRIEF" --branch feat/bad --json 2>/dev/null)"; b_rc=$?
started_bad="$(grep -c '"start"' "$STUB_LOG" 2>/dev/null || true)"
ck "T4 bad brief refused rc=80 with zero thread start calls (rc=$b_rc starts=$started_bad)" \
  "$([ "$b_rc" -eq 80 ] && [ "$(jsonf refused "$b_out")" = "brief-refused" ] && [ "${started_bad:-0}" -eq 0 ] && echo 0 || echo 1)"

# T5: invalid branch/name rejected rc=2
v_out="$(HOME="$H" T3CODE_HOME="$H/.t3" T3_STUB_LOG="$STUB_LOG" O="$O" PATH="$BIN:$PATH" \
  bash "$SUT" --name ../escape --project "$PROJ" --brief "$GOOD_BRIEF" --branch feat/ok --json 2>/dev/null)"; v_rc=$?
v2_out="$(HOME="$H" T3CODE_HOME="$H/.t3" T3_STUB_LOG="$STUB_LOG" O="$O" PATH="$BIN:$PATH" \
  bash "$SUT" --name ok-lane --project "$PROJ" --brief "$GOOD_BRIEF" --branch "bad..ref" --json 2>/dev/null)"; v2_rc=$?
v3_out="$(HOME="$H" T3CODE_HOME="$H/.t3" T3_STUB_LOG="$STUB_LOG" O="$O" PATH="$BIN:$PATH" \
  bash "$SUT" --name nobr-lane --project "$PROJ" --brief "$GOOD_BRIEF" --json 2>/dev/null)"; v3_rc=$?
ck "T5 validation refuses traversal name, bad ref, and missing branch (rcs=$v_rc,$v2_rc,$v3_rc)" \
  "$([ "$v_rc" -eq 2 ] && [ "$v2_rc" -eq 2 ] && [ "$v3_rc" -eq 2 ] && echo 0 || echo 1)"

# T6: healthy launch normalizes deepseek / deepseek-flash -> pi / deepseek/deepseek-flash,
# prepends Option A quiet-mode preamble by default without mutating the brief, writes record + dispatch-log.tsv
: > "$STUB_LOG"
GOOD_BRIEF_BEFORE="$(python3 -c 'import hashlib,sys; print(hashlib.sha256(open(sys.argv[1],"rb").read()).hexdigest())' "$GOOD_BRIEF")"
l_out="$(HOME="$H" T3CODE_HOME="$H/.t3" T3_STUB_LOG="$STUB_LOG" O="$O" PATH="$BIN:$PATH" \
  bash "$SUT" --name good-lane --project "$PROJ" --brief "$GOOD_BRIEF" \
  --base origin/main --branch feat/4952-demo --provider deepseek --model deepseek-flash --json 2>/dev/null)"; l_rc=$?
GOOD_BRIEF_AFTER="$(python3 -c 'import hashlib,sys; print(hashlib.sha256(open(sys.argv[1],"rb").read()).hexdigest())' "$GOOD_BRIEF")"
norm_ok="$(python3 - "$STUB_LOG" "$GOOD_BRIEF" "$O/bg/good-lane.t3.json" <<'PY'
import json, sys
rows = [json.loads(line) for line in open(sys.argv[1]) if line.strip()]
starts = [r for r in rows if r["argv"][:2] == ["thread", "start"]]
assert len(starts) == 1, rows
argv = starts[0]["argv"]
assert argv[argv.index("--provider") + 1] == "pi", argv
assert argv[argv.index("--model") + 1] == "deepseek/deepseek-flash", argv
assert argv[argv.index("--worktree") + 1] == "origin/main", argv
assert argv[argv.index("--branch") + 1] == "feat/4952-demo", argv
assert argv[-1] == "-", argv
stdin = starts[0]["stdin"]
brief = open(sys.argv[2]).read()
assert stdin.startswith("<!-- t3-cloud-lane: quiet-until-question -->\n"), stdin[:120]
import re
assert re.search(r'action="snooze", snoozedUntil="\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}Z"', stdin), stdin[:400]
assert 't3_thread_organize(action="archive")' not in stdin, "must never instruct mid-turn archive"
for needle in ('NEVER call `action="archive"` mid-turn', "unsnooze", "pin", "mark_unread", "owner_question", 'action="settle"', 'action="remind"', 'html_preview', 'html_render', 'T3_NATIVE_ORGANIZER_REQUIRED', 'criteria_check', 'deduplication', 'why_human', 'Context:', 'Evidence:', 'tortoise_decision_id'):
    assert needle in stdin, f"missing {needle!r} in quiet preamble"
assert "t3_completion.py" in stdin
assert stdin.endswith(brief), "original brief must follow preamble verbatim"
rec = json.load(open(sys.argv[3]))
assert rec.get("quietMode") is True, rec
print("OK")
PY
)"
mode_ok="$(python3 -c 'import os,stat,sys; print(oct(stat.S_IMODE(os.stat(sys.argv[1]).st_mode)))' "$O/bg/good-lane.t3.json" 2>/dev/null || printf '')"
ck "T6 launch normalizes deepseek->pi, prepends Option A preamble, keeps brief unchanged, writes 0600 record with quietMode=true (rc=$l_rc mode=$mode_ok)" \
  "$([ "$l_rc" -eq 0 ] && [ "$norm_ok" = "OK" ] && [ "$GOOD_BRIEF_BEFORE" = "$GOOD_BRIEF_AFTER" ] && \
     [ -f "$O/bg/good-lane.t3.json" ] && \
     [ "$mode_ok" = "0o600" ] && \
     [ "$(jsonf threadId "$l_out")" = "mcp:abc-123" ] && \
     [ "$(jsonf link "$l_out")" = "https://app.t3.codes/threads/11111111/mcp%3Aabc-123" ] && \
     grep -q 't3:mcp:abc-123' "$O/bg/dispatch-log.tsv" && echo 0 || echo 1)"

# T7: --status classifies running, needs_input, completed, failed
s_run="$(HOME="$H" T3CODE_HOME="$H/.t3" T3_STUB_LOG="$STUB_LOG" O="$O" PATH="$BIN:$PATH" \
  T3_STUB_STATUS=running T3_STUB_WAITING=0 bash "$SUT" --status good-lane --json 2>/dev/null)"
s_wait="$(HOME="$H" T3CODE_HOME="$H/.t3" T3_STUB_LOG="$STUB_LOG" O="$O" PATH="$BIN:$PATH" \
  T3_STUB_STATUS=running T3_STUB_WAITING=1 bash "$SUT" --status good-lane --json 2>/dev/null)"
s_done="$(HOME="$H" T3CODE_HOME="$H/.t3" T3_STUB_LOG="$STUB_LOG" O="$O" PATH="$BIN:$PATH" \
  T3_STUB_STATUS=completed T3_STUB_WAITING=0 bash "$SUT" --status good-lane --json 2>/dev/null)"
s_fail="$(HOME="$H" T3CODE_HOME="$H/.t3" T3_STUB_LOG="$STUB_LOG" O="$O" PATH="$BIN:$PATH" \
  T3_STUB_STATUS=failed T3_STUB_WAITING=0 bash "$SUT" --status good-lane --json 2>/dev/null)"
ck "T7 status classifies running/needs_input/completed/failed" \
  "$([ "$(jsonf status "$s_run")" = "running" ] && [ "$(jsonf status "$s_wait")" = "needs_input" ] && \
     [ "$(jsonf status "$s_done")" = "completed" ] && [ "$(jsonf status "$s_fail")" = "failed" ] && echo 0 || echo 1)"

s_idle="$(HOME="$H" T3CODE_HOME="$H/.t3" T3_STUB_LOG="$STUB_LOG" O="$O" PATH="$BIN:$PATH" \
  T3_STUB_STATUS=idle bash "$SUT" --status good-lane --json)"
ck "T7b idle is a terminal run with no objective evidence" \
  "$([ "$(jsonf status "$s_idle")" = completed ] && [ "$(jsonf objectiveStatus "$s_idle")" = unverified ] && echo 0 || echo 1)"

# T8: --send forwards message on stdin and --list lists recorded lanes
MSG="$TMP/reply.txt"; printf 'Proceed with option A\n' > "$MSG"
: > "$STUB_LOG"
snd_out="$(HOME="$H" T3CODE_HOME="$H/.t3" T3_STUB_LOG="$STUB_LOG" O="$O" PATH="$BIN:$PATH" \
  bash "$SUT" --send good-lane "$MSG" --json 2>/dev/null)"; snd_rc=$?
snd_stdin_ok="$(python3 - "$STUB_LOG" "$MSG" <<'PY'
import json, sys
rows = [json.loads(line) for line in open(sys.argv[1]) if line.strip()]
sends = [r for r in rows if r["argv"][:2] == ["thread", "send"]]
assert len(sends) == 1 and sends[0]["stdin"] == open(sys.argv[2]).read(), sends
print("OK")
PY
)"
lst_out="$(HOME="$H" T3CODE_HOME="$H/.t3" T3_STUB_LOG="$STUB_LOG" O="$O" PATH="$BIN:$PATH" \
  bash "$SUT" --list --json 2>/dev/null)"; lst_rc=$?
ck "T8 --send forwards file on stdin and --list returns good-lane (rc=$snd_rc,$lst_rc)" \
  "$([ "$snd_rc" -eq 0 ] && [ "$snd_stdin_ok" = "OK" ] && [ "$(jsonf sent "$snd_out")" = "true" ] && [ "$lst_rc" -eq 0 ] && \
     python3 -c 'import json,sys; d=json.loads(sys.argv[1]); assert len(d)==1 and d[0]["name"]=="good-lane"' "$lst_out" && echo 0 || echo 1)"

# T9: --fallback-headless delegates to nonblocking-dispatch.sh when cell ineligible
FB_O="$TMP/fb-o"; mkdir -p "$FB_O/bg"
cat > "$FB_O/nonblocking-dispatch.sh" <<'SH'
#!/usr/bin/env bash
printf 'FALLBACK_CALLED %s %s %s %s\n' "$1" "$2" "$3" "$5"
exit 0
SH
chmod +x "$FB_O/nonblocking-dispatch.sh"
ln -s "$HERE/brief-gate.sh" "$FB_O/brief-gate.sh"
fb_out="$(HOME="$H" T3CODE_HOME="$H/.t3" T3_STUB_LOG="$STUB_LOG" T3_STUB_REACH=0 O="$FB_O" PATH="$BIN:$PATH" \
  bash "$SUT" --name fb-lane --project "$PROJ" --brief "$GOOD_BRIEF" --branch feat/fb \
  --fallback-headless "$PROJ" 2>"$TMP/fb.err")"; fb_rc=$?
ck "T9 --fallback-headless delegates when T3 ineligible (rc=$fb_rc out=$fb_out)" \
  "$([ "$fb_rc" -eq 0 ] && grep -q 'FALLBACK_CALLED fb-lane' <<<"$fb_out" && grep -q 'fallback=headless' "$TMP/fb.err" && echo 0 || echo 1)"

unverified="$(HOME="$H" T3CODE_HOME="$H/.t3" T3_STUB_LOG="$STUB_LOG" O="$O" PATH="$BIN:$PATH" \
  T3_STUB_DONE=1 bash "$SUT" --name done-lane --project "$PROJ" --brief "$GOOD_BRIEF" \
  --branch feat/done --wait --json)"; u_rc=$?
ck "T9b --wait withholds an unsupported success, including in the record" \
  "$([ "$u_rc" != 0 ] && [ "$(jsonf objectiveStatus "$unverified")" = unverified ] && \
     ! grep -q 'PR green' "$O/bg/done-lane.t3.json" && echo 0 || echo 1)"

# T10: --wait propagates exit code 2 (needs input)
w_out="$(HOME="$H" T3CODE_HOME="$H/.t3" T3_STUB_LOG="$STUB_LOG" O="$O" PATH="$BIN:$PATH" \
  T3_STUB_WAIT_RC=2 bash "$SUT" --name wait-lane --project "$PROJ" --brief "$GOOD_BRIEF" \
  --branch feat/wait --wait --json 2>/dev/null)"; w_rc=$?
ck "T10 --wait propagates exit 2 and still records lane (rc=$w_rc)" \
  "$([ "$w_rc" -eq 2 ] && [ "$(jsonf threadId "$w_out")" = "mcp:wait-1" ] && [ -f "$O/bg/wait-lane.t3.json" ] && echo 0 || echo 1)"

# T11: unregistered project refused rc=78 with t3 project add hint
up_out="$(HOME="$H" T3CODE_HOME="$H/.t3" T3_STUB_LOG="$STUB_LOG" O="$O" PATH="$BIN:$PATH" \
  T3_STUB_PROJECT_OK=0 bash "$SUT" --name up-lane --project "$PROJ" --brief "$GOOD_BRIEF" \
  --branch feat/up --json 2>/dev/null)"; up_rc=$?
ck "T11 unregistered project refused rc=78 with remediation (rc=$up_rc)" \
  "$([ "$up_rc" -eq 78 ] && grep -q 't3 project add' <<<"$up_out" && echo 0 || echo 1)"

# T12: load ceiling refuses with AGENT_LOAD_REFUSED (75)
ld_out="$(HOME="$H" T3CODE_HOME="$H/.t3" T3_STUB_LOG="$STUB_LOG" O="$O" PATH="$BIN:$PATH" \
  MAX_LOAD=0 bash "$SUT" --name ld-lane --project "$PROJ" --brief "$GOOD_BRIEF" \
  --branch feat/ld --json 2>/dev/null)"; ld_rc=$?
ck "T12 MAX_LOAD=0 refuses rc=75 load-ceiling (rc=$ld_rc)" \
  "$([ "$ld_rc" -eq 75 ] && [ "$(jsonf refused "$ld_out")" = "load-ceiling" ] && echo 0 || echo 1)"

# T13: null JSON keys in probe, non-numeric pendingRequestCount + trailing text in status, bad threadId
p_null="$(HOME="$H" T3CODE_HOME="$H/.t3" T3_STUB_LOG="$STUB_LOG" T3_STUB_NULL_SERVICE=1 PATH="$BIN:$PATH" \
  bash "$SUT" --probe --json 2>/dev/null)"; p_null_rc=$?
s_tr="$(HOME="$H" T3CODE_HOME="$H/.t3" T3_STUB_LOG="$STUB_LOG" O="$O" PATH="$BIN:$PATH" \
  T3_STUB_BAD_PENDING=1 T3_STUB_TRAILING=1 bash "$SUT" --status good-lane --json 2>/dev/null)"; s_tr_rc=$?
printf '{"threadId":"--help","name":"bad-tid"}\n' > "$O/bg/bad-tid.t3.json"
t_bad="$(HOME="$H" T3CODE_HOME="$H/.t3" T3_STUB_LOG="$STUB_LOG" O="$O" PATH="$BIN:$PATH" \
  bash "$SUT" --status bad-tid --json 2>/dev/null)"; t_bad_rc=$?
rm -f "$O/bg/bad-tid.t3.json"
ck "T13 probe handles null service/lan, status handles bad pendingRequestCount+trailing text, bad threadId refused (rcs=$p_null_rc,$s_tr_rc,$t_bad_rc)" \
  "$([ "$p_null_rc" -eq 78 ] && [ "$(jsonf eligible "$p_null")" = "false" ] && \
     [ "$s_tr_rc" -eq 0 ] && [ "$(jsonf status "$s_tr")" = "running" ] && \
     [ "$t_bad_rc" -eq 2 ] && [ "$(jsonf refused "$t_bad")" = "usage" ] && echo 0 || echo 1)"

# T14: --probe leaves zero leaked t3ld.* temp dirs in TMPDIR
PTMP="$TMP/probe-tmpdir"; mkdir -p "$PTMP"
HOME="$H" T3CODE_HOME="$H/.t3" TMPDIR="$PTMP" T3_STUB_LOG="$STUB_LOG" PATH="$BIN:$PATH" \
  bash "$SUT" --probe --json >/dev/null 2>&1
leaked_dirs="$(find "$PTMP" -maxdepth 1 -name 't3ld.*' | wc -l | tr -d ' ')"
ck "T14 --probe cleans up its local temp dir with zero leaks (leaked=$leaked_dirs)" \
  "$([ "${leaked_dirs:-1}" -eq 0 ] && echo 0 || echo 1)"

# T15: active Tailscale Serve HTTPS proxying matching loopback port makes --probe eligible
printf '{"port":3773}\n' > "$H/.t3/userdata/server-runtime.json"
ts_ok="$(HOME="$H" T3CODE_HOME="$H/.t3" T3_STUB_LOG="$STUB_LOG" T3_STUB_REACH=0 T3_STUB_LAN=0 TS_STUB_MODE=serve PATH="$BIN:$PATH" \
  bash "$SUT" --probe --json 2>/dev/null)"; ts_ok_rc=$?
ck "T15 active Tailscale Serve HTTPS on matching loopback port returns rc=0 eligible=true (rc=$ts_ok_rc)" \
  "$([ "$ts_ok_rc" -eq 0 ] && \
     [ "$(jsonf eligible "$ts_ok")" = "true" ] && \
     [ "$(jsonf connect_reachable "$ts_ok")" = "false" ] && \
     [ "$(jsonf lan_enabled "$ts_ok")" = "false" ] && \
     [ "$(jsonf tailscale_serve_reachable "$ts_ok")" = "true" ] && \
     [ "$(jsonf tailscale_serve_url "$ts_ok")" = "https://pi-cell-2.tail31cb1d.ts.net" ] && echo 0 || echo 1)"

# T16: Tailscale Serve probe fails closed on offline, wrong-port, non-https, and missing server-runtime.json
ts_off="$(HOME="$H" T3CODE_HOME="$H/.t3" T3_STUB_LOG="$STUB_LOG" T3_STUB_REACH=0 T3_STUB_LAN=0 TS_STUB_MODE=offline PATH="$BIN:$PATH" \
  bash "$SUT" --probe --json 2>/dev/null)"; ts_off_rc=$?
ts_wp="$(HOME="$H" T3CODE_HOME="$H/.t3" T3_STUB_LOG="$STUB_LOG" T3_STUB_REACH=0 T3_STUB_LAN=0 TS_STUB_MODE=wrong-port PATH="$BIN:$PATH" \
  bash "$SUT" --probe --json 2>/dev/null)"; ts_wp_rc=$?
ts_nh="$(HOME="$H" T3CODE_HOME="$H/.t3" T3_STUB_LOG="$STUB_LOG" T3_STUB_REACH=0 T3_STUB_LAN=0 TS_STUB_MODE=non-https PATH="$BIN:$PATH" \
  bash "$SUT" --probe --json 2>/dev/null)"; ts_nh_rc=$?
rm -f "$H/.t3/userdata/server-runtime.json"
ts_nr="$(HOME="$H" T3CODE_HOME="$H/.t3" T3_STUB_LOG="$STUB_LOG" T3_STUB_REACH=0 T3_STUB_LAN=0 TS_STUB_MODE=serve PATH="$BIN:$PATH" \
  bash "$SUT" --probe --json 2>/dev/null)"; ts_nr_rc=$?
ck "T16 Tailscale Serve fails closed on offline/wrong-port/non-https/missing-runtime (rcs=$ts_off_rc,$ts_wp_rc,$ts_nh_rc,$ts_nr_rc)" \
  "$([ "$ts_off_rc" -eq 78 ] && [ "$(jsonf eligible "$ts_off")" = "false" ] && [ "$(jsonf tailscale_serve_reachable "$ts_off")" = "false" ] && \
     [ "$ts_wp_rc" -eq 78 ] && [ "$(jsonf eligible "$ts_wp")" = "false" ] && [ "$(jsonf tailscale_serve_reachable "$ts_wp")" = "false" ] && \
     [ "$ts_nh_rc" -eq 78 ] && [ "$(jsonf eligible "$ts_nh")" = "false" ] && [ "$(jsonf tailscale_serve_reachable "$ts_nh")" = "false" ] && \
     [ "$ts_nr_rc" -eq 78 ] && [ "$(jsonf eligible "$ts_nr")" = "false" ] && [ "$(jsonf tailscale_serve_reachable "$ts_nr")" = "false" ] && echo 0 || echo 1)"

# T17: --visible omits the Option A preamble and records quietMode=false
: > "$STUB_LOG"
vis_out="$(HOME="$H" T3CODE_HOME="$H/.t3" T3_STUB_LOG="$STUB_LOG" O="$O" PATH="$BIN:$PATH" \
  bash "$SUT" --name vis-lane --project "$PROJ" --brief "$GOOD_BRIEF" \
  --base origin/main --branch feat/vis --visible --json 2>/dev/null)"; vis_rc=$?
vis_ok="$(python3 - "$STUB_LOG" "$GOOD_BRIEF" "$O/bg/vis-lane.t3.json" <<'PY'
import json, sys
rows = [json.loads(line) for line in open(sys.argv[1]) if line.strip()]
starts = [r for r in rows if r["argv"][:2] == ["thread", "start"]]
assert len(starts) == 1, rows
assert starts[0]["stdin"].endswith(open(sys.argv[2]).read())
assert "t3_completion.py" in starts[0]["stdin"] and "quiet-until-question" not in starts[0]["stdin"]
rec = json.load(open(sys.argv[3]))
assert rec.get("quietMode") is False, rec
print("OK")
PY
)"
ck "T17 --visible omits Option A preamble and records quietMode=false (rc=$vis_rc)" \
  "$([ "$vis_rc" -eq 0 ] && [ "$vis_ok" = "OK" ] && [ "$(jsonf quietMode "$vis_out")" = "false" ] && echo 0 || echo 1)"

# T18: T3_LANE_QUIET_MODE=0 omits the Option A preamble and records quietMode=false
: > "$STUB_LOG"
q0_out="$(HOME="$H" T3CODE_HOME="$H/.t3" T3_STUB_LOG="$STUB_LOG" T3_LANE_QUIET_MODE=0 O="$O" PATH="$BIN:$PATH" \
  bash "$SUT" --name q0-lane --project "$PROJ" --brief "$GOOD_BRIEF" \
  --base origin/main --branch feat/q0 --json 2>/dev/null)"; q0_rc=$?
q0_ok="$(python3 - "$STUB_LOG" "$GOOD_BRIEF" "$O/bg/q0-lane.t3.json" <<'PY'
import json, sys
rows = [json.loads(line) for line in open(sys.argv[1]) if line.strip()]
starts = [r for r in rows if r["argv"][:2] == ["thread", "start"]]
assert len(starts) == 1, rows
assert starts[0]["stdin"].endswith(open(sys.argv[2]).read())
assert "t3_completion.py" in starts[0]["stdin"] and "quiet-until-question" not in starts[0]["stdin"]
rec = json.load(open(sys.argv[3]))
assert rec.get("quietMode") is False, rec
print("OK")
PY
)"
ck "T18 T3_LANE_QUIET_MODE=0 omits Option A preamble and records quietMode=false (rc=$q0_rc)" \
  "$([ "$q0_rc" -eq 0 ] && [ "$q0_ok" = "OK" ] && [ "$(jsonf quietMode "$q0_out")" = "false" ] && echo 0 || echo 1)"

# T19: invalid T3_LANE_QUIET_MODE refuses with rc=2 (usage)
qb_out="$(HOME="$H" T3CODE_HOME="$H/.t3" T3_STUB_LOG="$STUB_LOG" T3_LANE_QUIET_MODE=bogus O="$O" PATH="$BIN:$PATH" \
  bash "$SUT" --name qb-lane --project "$PROJ" --brief "$GOOD_BRIEF" \
  --base origin/main --branch feat/qb --json 2>/dev/null)"; qb_rc=$?
ck "T19 invalid T3_LANE_QUIET_MODE=bogus refuses rc=2 usage (rc=$qb_rc)" \
  "$([ "$qb_rc" -eq 2 ] && [ "$(jsonf refused "$qb_out")" = "usage" ] && echo 0 || echo 1)"

# T20: brief-gate still refuses a deficient brief with exit 80 when QUIET_MODE=1
: > "$STUB_LOG"
qbad_out="$(HOME="$H" T3CODE_HOME="$H/.t3" T3_STUB_LOG="$STUB_LOG" T3_LANE_QUIET_MODE=1 O="$O" PATH="$BIN:$PATH" \
  bash "$SUT" --name qbad-lane --project "$PROJ" --brief "$BAD_BRIEF" --branch feat/qbad --json 2>/dev/null)"; qbad_rc=$?
qbad_starts="$(grep -c '"start"' "$STUB_LOG" 2>/dev/null || true)"
ck "T20 deficient brief still refused rc=80 under T3_LANE_QUIET_MODE=1 (rc=$qbad_rc starts=$qbad_starts)" \
  "$([ "$qbad_rc" -eq 80 ] && [ "$(jsonf refused "$qbad_out")" = "brief-refused" ] && [ "${qbad_starts:-0}" -eq 0 ] && echo 0 || echo 1)"

# ── T21-T23: --claim-key (agent-infra#4995) ──────────────────────────────────────────
CLAIM_PROJ="$TMP/claim-proj"
CLAIM_ORIGIN="$TMP/claim-origin.git"
git init -q --bare "$CLAIM_ORIGIN"
git init -q -b main "$CLAIM_PROJ"
git -C "$CLAIM_PROJ" remote add origin "$CLAIM_ORIGIN"
: > "$STUB_LOG"
cl_out="$(HOME="$H" T3CODE_HOME="$H/.t3" T3_STUB_LOG="$STUB_LOG" O="$O" PATH="$BIN:$PATH" \
  bash "$SUT" --name claim-lane --project "$CLAIM_PROJ" --brief "$GOOD_BRIEF" \
  --base origin/main --branch feat/claim --claim-key issue-5001 --json 2>/dev/null)"; cl_rc=$?
cl_ref="$(git -C "$CLAIM_PROJ" ls-remote origin refs/claims/issue-5001 2>/dev/null | awk '{print $1}')"
cl_prompt_ok="$(python3 - "$STUB_LOG" "$cl_ref" <<'PY'
import json, sys
rows = [json.loads(line) for line in open(sys.argv[1]) if line.strip()]
starts = [r for r in rows if r["argv"][:2] == ["thread", "start"]]
assert len(starts) == 1, rows
stdin = starts[0]["stdin"]
assert "T3 claim protocol" in stdin, stdin[:500]
assert "issue-5001" in stdin and 'owner_id="lane-claim-lane"' in stdin, stdin[:800]
assert ":t3:lane-claim-lane" in stdin, stdin[:800]
assert sys.argv[2] and sys.argv[2] in stdin, "claim commit must be in the prompt"
print("OK")
PY
)"
ck "T21 --claim-key acquires refs/claims/issue-5001 as a t3: owner and puts renew/release protocol in the prompt (rc=$cl_rc)" \
  "$([ "$cl_rc" -eq 0 ] && [ -n "$cl_ref" ] && [ "$cl_prompt_ok" = "OK" ] && echo 0 || echo 1)"
# T22: a second lane on the same claim key is refused cleanly before any thread start.
: > "$STUB_LOG"
cl2_out="$(HOME="$H" T3CODE_HOME="$H/.t3" T3_STUB_LOG="$STUB_LOG" O="$O" PATH="$BIN:$PATH" \
  bash "$SUT" --name claim-lane-2 --project "$CLAIM_PROJ" --brief "$GOOD_BRIEF" \
  --base origin/main --branch feat/claim2 --claim-key issue-5001 --json 2>/dev/null)"; cl2_rc=$?
cl2_starts="$(grep -c '"start"' "$STUB_LOG" 2>/dev/null || true)"
ck "T22 --claim-key contention refuses rc=1 claim-contention with zero thread start (rc=$cl2_rc starts=$cl2_starts)" \
  "$([ "$cl2_rc" -eq 1 ] && [ "$(jsonf refused "$cl2_out")" = "claim-contention" ] && [ "${cl2_starts:-0}" -eq 0 ] && echo 0 || echo 1)"
# T23: a launch failure (no threadId) releases the fenced claim via the EXIT trap.
: > "$STUB_LOG"
cl3_out="$(HOME="$H" T3CODE_HOME="$H/.t3" T3_STUB_LOG="$STUB_LOG" T3_STUB_NO_THREAD_ID=1 \
  O="$O" PATH="$BIN:$PATH" \
  bash "$SUT" --name claim-fail-lane --project "$CLAIM_PROJ" --brief "$GOOD_BRIEF" \
  --base origin/main --branch feat/claimfail --claim-key issue-5002 --json 2>/dev/null)"; cl3_rc=$?
cl3_left="$(git -C "$CLAIM_PROJ" ls-remote origin refs/claims/issue-5002 2>/dev/null | wc -l | tr -d ' ')"
ck "T23 --claim-key releases the claim fenced when thread start returns no threadId (rc=$cl3_rc left=$cl3_left)" \
  "$([ "$cl3_rc" -eq 1 ] && [ "$(jsonf refused "$cl3_out")" = "t3-launch-failed" ] && [ "${cl3_left:-1}" -eq 0 ] && echo 0 || echo 1)"

# T24: invalid --claim-key refuses rc=2 usage
: > "$STUB_LOG"
ck_bad="$(HOME="$H" T3CODE_HOME="$H/.t3" T3_STUB_LOG="$STUB_LOG" O="$O" PATH="$BIN:$PATH" \
  bash "$SUT" --name bad-claim --project "$CLAIM_PROJ" --brief "$GOOD_BRIEF" \
  --branch feat/badclaim --claim-key 'issue-x' --json 2>/dev/null)"; ckbad_rc=$?
ck "T24 invalid --claim-key refuses rc=2 usage (rc=$ckbad_rc)" \
  "$([ "$ckbad_rc" -eq 2 ] && [ "$(jsonf refused "$ck_bad")" = "usage" ] && echo 0 || echo 1)"

# T25: --claim-key cannot silently degrade to the headless fallback (no claim protocol there).
fb_claim="$(HOME="$H" T3CODE_HOME="$H/.t3" T3_STUB_LOG="$STUB_LOG" T3_STUB_REACH=0 O="$FB_O" PATH="$BIN:$PATH" \
  bash "$SUT" --name fb-claim --project "$PROJ" --brief "$GOOD_BRIEF" --branch feat/fbclaim \
  --claim-key issue-5003 --fallback-headless "$PROJ" --json 2>/dev/null)"; fb_claim_rc=$?
ck "T25 --claim-key + --fallback-headless is refused rc=2 usage (rc=$fb_claim_rc)" \
  "$([ "$fb_claim_rc" -eq 2 ] && [ "$(jsonf refused "$fb_claim")" = "usage" ] && echo 0 || echo 1)"

# ── T26-T29: codex auth probe & T3_LANE_PROVIDER / T3_LANE_MODEL defaults (#5009) ──────────
unset CODEX_RATE_LIMIT_LATCH_PATH CELL_HOME
cat > "$BIN/codex" <<'PY'
#!/usr/bin/env python3
import json, os, sys
if sys.argv[1:] == ["app-server", "--stdio"] and "CX_PCT" in os.environ:
    input()
    print('{"id":1,"result":{}}', flush=True)
    input()
    input()
    window = {"usedPercent": int(os.environ["CX_PCT"]), "resetsAt": 4102444800}
    print(json.dumps({"id": 2, "result": {"rateLimits": {"secondary": window, "planType": "pro"}}}))
    raise SystemExit(0)
if sys.argv[1:] == ["login", "status"]:
    mode = os.environ.get("CODEX_STUB_AUTH", "logged_out")
    if mode == "stored_key":
        print("API key configured - fixture", file=sys.stderr)
        raise SystemExit(0)
    if mode == "logged_in":
        print("Logged in using ChatGPT")
        raise SystemExit(0)
    sys.stderr.write("Not logged in\n")
    raise SystemExit(1)
sys.stderr.write("unexpected codex stub argv: %r\n" % (sys.argv[1:],))
raise SystemExit(9)
PY
chmod +x "$BIN/codex"

H_CODEX="$TMP/home-codex"
mkdir -p "$H_CODEX/.t3/userdata"
printf '11111111-2222-3333-4444-555555555555\n' > "$H_CODEX/.t3/userdata/environment-id"
cat > "$H_CODEX/.t3/userdata/settings.json" <<'JSON'
{"providerInstances":{"codex":{"driver":"codex","enabled":true,"usageAccess":"allowed"},"pi":{"driver":"pi","enabled":true,"usageAccess":"allowed"}}}
JSON

# T26: logged-out codex refuses probe with rc=78, eligible=false, provider_auth_ok=false
c_out="$(env -u CODEX_API_KEY HOME="$H_CODEX" T3CODE_HOME="$H_CODEX/.t3" T3_STUB_LOG="$STUB_LOG" \
  T3_LANE_CODEX_BIN="$BIN/codex" CODEX_STUB_AUTH=logged_out PATH="$BIN:$PATH" \
  bash "$SUT" --probe --provider codex --json 2>/dev/null)"; c_rc=$?
ck "T26 probe refuses logged-out codex (rc=$c_rc)" \
  "$([ "$c_rc" -eq 78 ] && [ "$(jsonf eligible "$c_out")" = "false" ] && \
     [ "$(jsonf provider_auth_ok "$c_out")" = "false" ] && \
     grep -q 'codex login' <<<"$(jsonf reason "$c_out")" && echo 0 || echo 1)"

# T27: logged-in codex passes probe with rc=0, eligible=true, provider_auth_ok=true
c2_out="$(env -u CODEX_API_KEY HOME="$H_CODEX" T3CODE_HOME="$H_CODEX/.t3" T3_STUB_LOG="$STUB_LOG" \
  T3_LANE_CODEX_BIN="$BIN/codex" CODEX_STUB_AUTH=logged_in PATH="$BIN:$PATH" \
  bash "$SUT" --probe --provider codex --json 2>/dev/null)"; c2_rc=$?
ck "T27 probe admits logged-in codex (rc=$c2_rc)" \
  "$([ "$c2_rc" -eq 0 ] && [ "$(jsonf eligible "$c2_out")" = "true" ] && \
     [ "$(jsonf provider_auth_ok "$c2_out")" = "true" ] && echo 0 || echo 1)"

quota_probe() {
  env -u CODEX_API_KEY HOME="$H_CODEX" T3CODE_HOME="$H_CODEX/.t3" T3_STUB_LOG="$STUB_LOG" \
    T3_LANE_CODEX_BIN="$BIN/codex" CODEX_STUB_AUTH=logged_in PATH="$BIN:$PATH" "$@" \
    bash "${quota_launcher:-$SUT}" --probe --provider codex --json
}
limited="$(quota_probe CX_PCT=100)"; limited_rc=$?
ck "T27a authenticated but exhausted" \
  "$([ "$limited_rc" -eq 78 ] && [ "$(jsonf eligible "$limited")" = false ] &&
     [ "$(jsonf provider_auth_ok "$limited")" = true ] && [ "$(jsonf provider_quota_ok "$limited")" = false ] &&
     [ "$(jsonf codex_used_pct "$limited")" = 100 ] && [ "$(jsonf codex_plan_type "$limited")" = pro ] &&
     [ "$(jsonf codex_resets_at "$limited")" = 4102444800 ] && grep -q codex-rate-limited <<<"$limited" && echo 0 || echo 1)"
unknown="$(quota_probe)"; unknown_rc=$?
ck "T27b stub failure after exhaustion is unknown and fails open" \
  "$([ "$unknown_rc" -eq 0 ] && grep -Eq '"provider_quota_ok": *null' <<<"$unknown" && echo 0 || echo 1)"
healthy="$(quota_probe CX_PCT=25)"; healthy_rc=$?
ck "T27c healthy OAuth recovers" \
  "$([ "$healthy_rc" -eq 0 ] && [ "$(jsonf provider_quota_ok "$healthy")" = true ] &&
     [ "$(jsonf codex_used_pct "$healthy")" = 25 ] && echo 0 || echo 1)"
keyed="$(quota_probe CX_PCT=100 CODEX_API_KEY=test)"; keyed_rc=$?
ck "T27d keyed probe skips OAuth quota" \
  "$([ "$keyed_rc" -eq 0 ] && grep -Eq '"provider_quota_ok": *null' <<<"$keyed" && echo 0 || echo 1)"
stored="$(quota_probe CX_PCT=100 CODEX_STUB_AUTH=stored_key)"; stored_rc=$?
ck "T27 stored API key skips OAuth quota" \
  "$([ "$stored_rc" -eq 0 ] && grep -Eq '"provider_quota_ok": *null' <<<"$stored" && echo 0 || echo 1)"
mkdir -p "$H_CODEX/.pi/agent/scripts/fleet"
quota_launcher="$H_CODEX/.pi/agent/scripts/t3-lane-dispatch.sh"
cp "$SUT" "$quota_launcher"
missing="$(quota_probe CX_PCT=100)"; missing_rc=$?
ck "T27e missing farm helper leaves eligibility unchanged" \
  "$([ "$missing_rc" -eq 0 ] && grep -Eq '"provider_quota_ok": *null' <<<"$missing" && echo 0 || echo 1)"
cp "$ROOT/tools/fleet/codex_rate_limit.py" "$H_CODEX/.pi/agent/scripts/fleet/"
farmed="$(quota_probe CX_PCT=100)"; farmed_rc=$?
ck "T27f farm-only helper detects exhaustion" \
  "$([ "$farmed_rc" -eq 78 ] && [ "$(jsonf provider_quota_ok "$farmed")" = false ] && echo 0 || echo 1)"
mkdir -p "$TMP/login"
split="$(quota_probe CELL_HOME="$H_CODEX" HOME="$TMP/login" CX_PCT=100)"; split_rc=$?
ck "T27g split-home helper detects exhaustion (rc=$split_rc)" \
  "$([ "$split_rc" -eq 78 ] && [ "$(jsonf eligible "$split")" = false ] &&
     [ "$(jsonf provider_quota_ok "$split")" = false ] &&
     [ -s "$TMP/login/.pi/agent/state/codex-rate-limit-latch.json" ] && echo 0 || echo 1)"
unset quota_launcher

# T28: missing codex binary refuses probe with rc=78, eligible=false, provider_auth_ok=false
c3_out="$(env -u CODEX_API_KEY HOME="$H_CODEX" T3CODE_HOME="$H_CODEX/.t3" T3_STUB_LOG="$STUB_LOG" \
  T3_LANE_CODEX_BIN="$TMP/no-such-codex" PATH="$BIN:$PATH" \
  bash "$SUT" --probe --provider codex --json 2>/dev/null)"; c3_rc=$?
ck "T28 probe refuses missing codex binary (rc=$c3_rc)" \
  "$([ "$c3_rc" -eq 78 ] && [ "$(jsonf eligible "$c3_out")" = "false" ] && \
     [ "$(jsonf provider_auth_ok "$c3_out")" = "false" ] && echo 0 || echo 1)"

# T28b: CODEX_API_KEY does not bypass the missing-binary check
c3b_out="$(env CODEX_API_KEY=sk-test HOME="$H_CODEX" T3CODE_HOME="$H_CODEX/.t3" T3_STUB_LOG="$STUB_LOG" \
  T3_LANE_CODEX_BIN="$TMP/no-such-codex" PATH="$BIN:$PATH" \
  bash "$SUT" --probe --provider codex --json 2>/dev/null)"; c3b_rc=$?
ck "T28b probe refuses missing codex binary even with CODEX_API_KEY (rc=$c3b_rc)" \
  "$([ "$c3b_rc" -eq 78 ] && [ "$(jsonf eligible "$c3b_out")" = "false" ] && \
     [ "$(jsonf provider_auth_ok "$c3b_out")" = "false" ] && echo 0 || echo 1)"

# T28c: CODEX_API_KEY substitutes for codex login status when the binary is present
c3c_out="$(env CODEX_API_KEY=sk-test HOME="$H_CODEX" T3CODE_HOME="$H_CODEX/.t3" T3_STUB_LOG="$STUB_LOG" \
  T3_LANE_CODEX_BIN="$BIN/codex" CODEX_STUB_AUTH=logged_out PATH="$BIN:$PATH" \
  bash "$SUT" --probe --provider codex --json 2>/dev/null)"; c3c_rc=$?
ck "T28c probe admits codex with CODEX_API_KEY even when login status fails (rc=$c3c_rc)" \
  "$([ "$c3c_rc" -eq 0 ] && [ "$(jsonf eligible "$c3c_out")" = "true" ] && \
     [ "$(jsonf provider_auth_ok "$c3c_out")" = "true" ] && echo 0 || echo 1)"

# T29: T3_LANE_PROVIDER=codex defaults model to gpt-6.2-sol and honors explicit T3_LANE_MODEL;
# explicit --provider pi does not inherit codex's T3_LANE_MODEL.
: > "$STUB_LOG"
env -u CODEX_API_KEY HOME="$H_CODEX" T3CODE_HOME="$H_CODEX/.t3" T3_STUB_LOG="$STUB_LOG" O="$O" \
  T3_LANE_CODEX_BIN="$BIN/codex" CODEX_STUB_AUTH=logged_in T3_LANE_PROVIDER=codex PATH="$BIN:$PATH" \
  bash "$SUT" --name cx-def --project "$PROJ" --brief "$GOOD_BRIEF" \
  --base origin/main --branch feat/cx-def --json >/dev/null 2>&1; cx1_rc=$?
env -u CODEX_API_KEY HOME="$H_CODEX" T3CODE_HOME="$H_CODEX/.t3" T3_STUB_LOG="$STUB_LOG" O="$O" \
  T3_LANE_CODEX_BIN="$BIN/codex" CODEX_STUB_AUTH=logged_in T3_LANE_PROVIDER=codex T3_LANE_MODEL=gpt-6.3-astra PATH="$BIN:$PATH" \
  bash "$SUT" --name cx-mod --project "$PROJ" --brief "$GOOD_BRIEF" \
  --base origin/main --branch feat/cx-mod --json >/dev/null 2>&1; cx2_rc=$?
env -u CODEX_API_KEY HOME="$H_CODEX" T3CODE_HOME="$H_CODEX/.t3" T3_STUB_LOG="$STUB_LOG" O="$O" \
  T3_LANE_CODEX_BIN="$BIN/codex" CODEX_STUB_AUTH=logged_in T3_LANE_PROVIDER=codex T3_LANE_MODEL=gpt-6.3-astra PATH="$BIN:$PATH" \
  bash "$SUT" --name pi-ovr --project "$PROJ" --brief "$GOOD_BRIEF" \
  --base origin/main --branch feat/pi-ovr --provider pi --json >/dev/null 2>&1; cx3_rc=$?
# Explicit --provider deepseek is the pi alias, so it still matches T3_LANE_PROVIDER=pi.
env -u CODEX_API_KEY -u MODEL -u PI_LANE_PROVIDER -u PI_LANE_MODEL HOME="$H_CODEX" T3CODE_HOME="$H_CODEX/.t3" T3_STUB_LOG="$STUB_LOG" O="$O" \
  T3_LANE_CODEX_BIN="$BIN/codex" CODEX_STUB_AUTH=logged_in T3_LANE_PROVIDER=pi T3_LANE_MODEL=deepseek/deepseek-v3 PATH="$BIN:$PATH" \
  bash "$SUT" --name ds-alias --project "$PROJ" --brief "$GOOD_BRIEF" \
  --base origin/main --branch feat/ds-alias --provider deepseek --json >/dev/null 2>&1; cx4_rc=$?
# T3_LANE_MODEL with no T3_LANE_PROVIDER applies even when --provider is explicit.
env -u CODEX_API_KEY -u T3_LANE_PROVIDER -u MODEL -u PI_LANE_PROVIDER -u PI_LANE_MODEL HOME="$H_CODEX" T3CODE_HOME="$H_CODEX/.t3" T3_STUB_LOG="$STUB_LOG" O="$O" \
  T3_LANE_CODEX_BIN="$BIN/codex" CODEX_STUB_AUTH=logged_in T3_LANE_MODEL=gpt-6.3-astra PATH="$BIN:$PATH" \
  bash "$SUT" --name cx-unset --project "$PROJ" --brief "$GOOD_BRIEF" \
  --base origin/main --branch feat/cx-unset --provider codex --json >/dev/null 2>&1; cx5_rc=$?
cx_ok="$(python3 - "$STUB_LOG" <<'PY'
import json, sys
rows = [json.loads(line) for line in open(sys.argv[1]) if line.strip()]
starts = [r["argv"] for r in rows if r["argv"][:2] == ["thread", "start"]]
assert len(starts) == 5, starts
def pm(argv):
    return argv[argv.index("--provider") + 1], argv[argv.index("--model") + 1]
assert pm(starts[0]) == ("codex", "gpt-6.2-sol"), pm(starts[0])
assert pm(starts[1]) == ("codex", "gpt-6.3-astra"), pm(starts[1])
assert pm(starts[2]) == ("pi", "deepseek/deepseek-flash"), pm(starts[2])
assert pm(starts[3]) == ("pi", "deepseek/deepseek-v3"), pm(starts[3])
assert pm(starts[4]) == ("codex", "gpt-6.3-astra"), pm(starts[4])
print("OK")
PY
)"
ck "T29 T3_LANE_PROVIDER/T3_LANE_MODEL defaults codex to gpt-6.2-sol, honors alias/unset-owner model and avoids cross-provider leak (rcs=$cx1_rc,$cx2_rc,$cx3_rc,$cx4_rc,$cx5_rc)" \
  "$([ "$cx1_rc" -eq 0 ] && [ "$cx2_rc" -eq 0 ] && [ "$cx3_rc" -eq 0 ] && [ "$cx4_rc" -eq 0 ] && [ "$cx5_rc" -eq 0 ] && [ "$cx_ok" = "OK" ] && echo 0 || echo 1)"

# T30: keys.env defaults (T3_LANE_PROVIDER/T3_LANE_MODEL) load when ambient env is unset;
# ambient env and explicit CLI flags win; symlinked keys.env is ignored.
KF_DIR="$TMP/t30-keys"; mkdir -p "$KF_DIR"
cat > "$KF_DIR/keys.env" <<'EOF_T30'
export T3_LANE_PROVIDER=codex
export T3_LANE_MODEL=gpt-6.2-sol
export PI_LANE_MODEL=deepseek-flash
export HOME=/nonexistent-should-not-leak
EOF_T30
ln -s "$KF_DIR/keys.env" "$KF_DIR/keys-link.env"
t30a_out="$(env -u CODEX_API_KEY -u T3_LANE_PROVIDER -u T3_LANE_MODEL -u PI_LANE_PROVIDER -u PI_LANE_MODEL \
  HOME="$H_CODEX" T3CODE_HOME="$H_CODEX/.t3" T3_STUB_LOG="$STUB_LOG" T3_LANE_ENV_FILE="$KF_DIR/keys.env" \
  T3_LANE_CODEX_BIN="$BIN/codex" CODEX_STUB_AUTH=logged_in PATH="$BIN:$PATH" \
  bash "$SUT" --probe --json 2>/dev/null)"; t30a_rc=$?
ck "T30a probe loads T3_LANE_PROVIDER=codex from regular keys.env without leaking HOME (rc=$t30a_rc)" \
  "$([ "$t30a_rc" -eq 0 ] && [ "$(jsonf eligible "$t30a_out")" = "true" ] && [ "$(jsonf provider "$t30a_out")" = "codex" ] && [ "$(jsonf provider_auth_ok "$t30a_out")" = "true" ] && echo 0 || echo 1)"
: > "$STUB_LOG"
env -u CODEX_API_KEY -u T3_LANE_PROVIDER -u T3_LANE_MODEL -u PI_LANE_PROVIDER -u PI_LANE_MODEL \
  HOME="$H_CODEX" T3CODE_HOME="$H_CODEX/.t3" T3_STUB_LOG="$STUB_LOG" O="$O" T3_LANE_ENV_FILE="$KF_DIR/keys.env" \
  T3_LANE_CODEX_BIN="$BIN/codex" CODEX_STUB_AUTH=logged_in PATH="$BIN:$PATH" \
  bash "$SUT" --name t30-env --project "$PROJ" --brief "$GOOD_BRIEF" \
  --base origin/main --branch feat/t30-env --json >/dev/null 2>&1; t30b_rc=$?
env -u CODEX_API_KEY -u T3_LANE_PROVIDER -u T3_LANE_MODEL -u PI_LANE_PROVIDER -u PI_LANE_MODEL \
  HOME="$H_CODEX" T3CODE_HOME="$H_CODEX/.t3" T3_STUB_LOG="$STUB_LOG" O="$O" T3_LANE_ENV_FILE="$KF_DIR/keys.env" \
  T3_LANE_CODEX_BIN="$BIN/codex" CODEX_STUB_AUTH=logged_in PATH="$BIN:$PATH" \
  bash "$SUT" --name t30-flag --project "$PROJ" --brief "$GOOD_BRIEF" \
  --base origin/main --branch feat/t30-flag --provider pi --model deepseek/deepseek-v3 --json >/dev/null 2>&1; t30c_rc=$?
env -u CODEX_API_KEY -u T3_LANE_PROVIDER -u T3_LANE_MODEL -u PI_LANE_PROVIDER -u PI_LANE_MODEL \
  HOME="$H_CODEX" T3CODE_HOME="$H_CODEX/.t3" T3_STUB_LOG="$STUB_LOG" O="$O" T3_LANE_ENV_FILE="$KF_DIR/keys.env" \
  T3_LANE_PROVIDER=pi T3_LANE_MODEL=deepseek/deepseek-flash T3_LANE_CODEX_BIN="$BIN/codex" CODEX_STUB_AUTH=logged_in PATH="$BIN:$PATH" \
  bash "$SUT" --name t30-amb --project "$PROJ" --brief "$GOOD_BRIEF" \
  --base origin/main --branch feat/t30-amb --json >/dev/null 2>&1; t30d_rc=$?
t30_ok="$(python3 - "$STUB_LOG" <<'PY'
import json, sys
rows = [json.loads(line) for line in open(sys.argv[1]) if line.strip()]
starts = [r["argv"] for r in rows if r["argv"][:2] == ["thread", "start"]]
assert len(starts) == 3, starts
def pm(argv):
    return argv[argv.index("--provider") + 1], argv[argv.index("--model") + 1]
assert pm(starts[0]) == ("codex", "gpt-6.2-sol"), pm(starts[0])
assert pm(starts[1]) == ("pi", "deepseek/deepseek-v3"), pm(starts[1])
assert pm(starts[2]) == ("pi", "deepseek/deepseek-flash"), pm(starts[2])
print("OK")
PY
)"
ck "T30b launch inherits keys.env codex/gpt-6.2-sol while flags and ambient env win (rcs=$t30b_rc,$t30c_rc,$t30d_rc)" \
  "$([ "$t30b_rc" -eq 0 ] && [ "$t30c_rc" -eq 0 ] && [ "$t30d_rc" -eq 0 ] && [ "$t30_ok" = "OK" ] && echo 0 || echo 1)"
t30e_out="$(env -u CODEX_API_KEY -u T3_LANE_PROVIDER -u T3_LANE_MODEL -u PI_LANE_PROVIDER -u PI_LANE_MODEL \
  HOME="$H_CODEX" T3CODE_HOME="$H_CODEX/.t3" T3_STUB_LOG="$STUB_LOG" T3_LANE_ENV_FILE="$KF_DIR/keys-link.env" \
  T3_LANE_CODEX_BIN="$BIN/codex" CODEX_STUB_AUTH=logged_in PATH="$BIN:$PATH" \
  bash "$SUT" --probe --json 2>/dev/null)"; t30e_rc=$?
ck "T30c symlinked T3_LANE_ENV_FILE is ignored and does not switch probe to codex (rc=$t30e_rc)" \
  "$( { [ "$t30e_rc" -eq 0 ] || [ "$t30e_rc" -eq 78 ]; } && [ "$(jsonf provider "$t30e_out")" = "pi" ] && echo 0 || echo 1)"

echo
echo "── results: $PASS passed, $FAIL failed ──"
[ "$FAIL" -eq 0 ] || exit 1
exit 0
