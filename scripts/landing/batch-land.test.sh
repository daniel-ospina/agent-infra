#!/usr/bin/env bash
# batch-land.test.sh — the GROUP driver (#4176): what it plans, what it refuses, what it drives.
#
# WHAT THIS SUITE IS FOR, AND WHAT IT IS NOT
# ------------------------------------------
# #4176's acceptance is not "the code exists" — it is that the batch path is what runs BY DEFAULT and
# that a batch which cannot be verified lands NOTHING. So every arm here drives the SHIPPED
# `scripts/landing/batch-land.py` (copied, never rewritten) against a stub landability read and a stub
# rail, and asserts the decisions and the ORDER, not the prose.
#
# ⛔ THE FARM LAYOUT IS THE SUBJECT OF HALF OF IT. `#4176`'s first item is that the machinery exists in
# the repo but was NOT deployed: `scripts/landing/` was absent from `~/.pi/agent/scripts/`, and `rail-bg.sh`
# resolved its rail only at `$LAND_DIR/scripts/atomic-land.sh` — true in a checkout, false on a FLAT
# farm (`$DEST/scripts/atomic-land.sh`), where there is also no git root, so its `LAND_DIR` default fell
# back to the caller's `pwd`. The sandbox this suite builds IS that flat layout (`scripts/landing/…`
# beside `scripts/atomic-land.sh`), so "the deployed copy resolves" is a driven fact here, not a claim.
#
# Hermetic: no network, no gh, no real rail. Exit 0 = every assertion passed.
set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")" && pwd)"
REPO_ROOT="$(cd "$HERE/../.." && pwd)"
DRIVER_SRC="$HERE/batch-land.py"
RAILBG_SRC="$HERE/rail-bg.sh"
for f in "$DRIVER_SRC" "$RAILBG_SRC" "$REPO_ROOT/pi-bootstrap/setup.sh"; do
  [ -r "$f" ] || { echo "FATAL: missing $f" >&2; exit 2; }
done

T="$(mktemp -d "${TMPDIR:-/tmp}/batch-land-test.XXXXXX")"
cleanup() { for p in "${SLEEP_PID:-}" "${FENCED_PID:-}" "${UNFENCED_PID:-}"; do [ -n "$p" ] && kill -9 "$p" 2>/dev/null; done; rm -rf "$T"; }
trap cleanup EXIT
pass=0 fail=0
ok()  { printf '  ✅ %s\n' "$1"; pass=$((pass+1)); }
bad() { printf '  ❌ %s\n' "$1"; fail=$((fail+1)); }
ck()  { if [ "$1" = "$2" ]; then ok "$3"; else bad "$3 (want '$2', got '$1')"; fi; }

# ── the FLAT-FARM sandbox: scripts/landing/ beside scripts/atomic-land.sh, no .git anywhere ─────────
FARM="$T/farm"
mkdir -p "$FARM/scripts/landing" "$FARM/scripts/lib" "$FARM/out"
cp "$DRIVER_SRC" "$FARM/scripts/landing/batch-land.py"
: > "$FARM/scripts/atomic-land.sh"
: > "$FARM/scripts/lib/diff-normalize.py"

# The landability read, stubbed at the same seam `bulk.py` uses: `bulk.plan(targets, repo_dir, repo,
# normalizer, jobs)`. The FIXTURE is a JSON list of landability rows, exactly the dicts `check()` returns
# (plus the `error` key for the unreadable case), so the driver's own partitioning is what is under test.
cat > "$FARM/scripts/landing/bulk.py" <<'PY'
import json, os
def plan(targets, repo_dir, repo, normalizer, jobs=8):
    # NDJSON: the suite appends one fixture row per line so its cases can be composed.
    rows = {}
    with open(os.environ["BATCH_FIXTURE"], encoding="utf-8") as fh:
        for line in fh:
            if line.strip():
                r = json.loads(line)
                rows[str(r["pr"])] = r
    out = []
    for pr in targets:
        r = dict(rows[str(pr)])
        r.pop("rail", None)   # the rail's scripted answer is the STUB's business, not the plan's
        out.append(r)
    return out
PY
cat > "$FARM/scripts/landing/landability.py" <<'PY'
import os
class Failure(Exception):
    pass
def resolve_repo(explicit, repo_dir):
    return explicit or "owner/repo"
def resolve_normalizer(repo_dir):
    return os.path.join(repo_dir, "scripts", "lib", "diff-normalize.py")
PY

# The rail, stubbed at the seam the driver uses (`bash rail-bg.sh start|wait`). It prints rail-run's row
# shape and the two transcribed lines, and exits with the code the fixture names, so the driver's
# classification is exercised against the CONTRACT rather than against a mock of itself.
cat > "$FARM/scripts/landing/rail-bg.sh" <<'SH'
#!/bin/bash
printf 'RAILBG %s\n' "$*" >> "${BATCH_RAILBG_LOG:?}"
case "${1:-}" in
  start) exit 0 ;;
  wait)
    pr="$2"
    python3 - "$pr" <<'PY'
import json, os, sys
pr = sys.argv[1]
rows = [json.loads(l) for l in open(os.environ["BATCH_FIXTURE"], encoding="utf-8") if l.strip()]
row = next((r for r in rows if str(r["pr"]) == pr), {})
rail = row.get("rail") or {}
sys.stdout.write(rail.get("row", "landed pr=%s run=x repo=owner/repo pid=none rail_pid=none rc=0 pr_state=OPEN merged=2026-12-02T00:00:00Z started=- log_bytes=1 log_age_s=1\n" % pr))
sys.stdout.write("CONFIRMED merged=%s\n" % rail.get("confirmed", "true"))
sys.stdout.write("RECOMMEND: %s %s\n" % (pr, rail.get("recommend", "LANDED")))
sys.exit(int(rail.get("rc", 0)))
PY
    exit $? ;;
esac
exit 0
SH
chmod +x "$FARM/scripts/landing/rail-bg.sh"

fixture_row() { # pr verdict binding diff findings [rail-json]
  python3 - "$@" <<'PY'
import json, sys
pr, verdict, binding, diff, findings = sys.argv[1:6]
row = {"pr": pr, "verdict": verdict, "binding": binding,
       "head": "a" * 40, "live_diff": diff, "record": None,
       "merge_state": "CLEAN", "mergeable": "MERGEABLE", "state": "OPEN"}
if findings != "-":
    row["record"] = {"verdict": "clean", "head_sha": "b" * 40,
                     "diff_sha256": "c" * 64, "findings": int(findings)}
if len(sys.argv) > 6:
    row["rail"] = json.loads(sys.argv[6])
print(json.dumps(row))
PY
}

run_driver() { # (fixture rows already written) ; trailing args appended
  BATCH_FIXTURE="$T/fixture.json" BATCH_RAILBG_LOG="$T/railbg.log" \
    python3 "$FARM/scripts/landing/batch-land.py" --repo-dir "$FARM" "$@"
}
# auto-rail's own input form: pr<TAB>head<TAB>per-PR verdict file. The head is the one this driver
# must later be able to refuse an ambiguity against, and the path is what auto-rail's cooldown reads.
write_group() { # <pr...>
  : > "$T/group.tsv"
  local pr
  for pr in "$@"; do
    printf '%s\t%s\t%s\n' "$pr" "$(printf 'a%.0s' {1..40})" "$FARM/out/auto-owner-repo-$pr.out" >> "$T/group.tsv"
  done
}

# ── A. THREE GREEN + ONE RED: the shipped operator command, and what it prints ─────────────────────
echo "── A. three landable PRs + one red: one read, one ordered round ──"
{
  fixture_row 501 AT AT d1 -  '{"rc":0,"recommend":"LANDED","confirmed":"true"}'
  fixture_row 502 CARRY CARRY d2 3
  fixture_row 503 AT AT d3 -  '{"rc":0,"recommend":"LANDED","confirmed":"true"}'
  fixture_row 504 'BLOCKED(checks-failed)' NEEDS-REVIEW d4 -
} > "$T/fixture.json"
: > "$T/railbg.log"
rm -f "$FARM/out"/*
write_group 501 502 503 504
out="$(run_driver --prs-file "$T/group.tsv")"; rc=$?
ck "$rc" 0 "A: an all-landable LAND set exits 0 even though one row was refused in the plan"
grep -q '^BATCH-PLAN repo=owner/repo n=4 land=3 refused=1 unverifiable=0 head-mismatch=0$' <<<"$out" \
  && ok "A: ONE bulk read classified the whole group (land=3 refused=1)" \
  || bad "A: the plan line is wrong/missing: $(printf '%s\n' "$out" | grep -m1 BATCH-PLAN)"
grep -q '^BATCH-ROW pr=504 action=REFUSED reason=BLOCKED(checks-failed)' <<<"$out" \
  && ok "A: the red PR is named with the rail's own reason (not silently dropped)" \
  || bad "A: the red PR's REFUSED row is missing or unnamed"
grep -q '^BATCH-ROW pr=502 action=LAND verdict=CARRY binding=CARRY head=aaaaaaaaaaaa diff=d2 .*findings=3 record_verdict=clean' <<<"$out" \
  && ok "A: a CARRY row lands, and its own head/diff/verdict/findings are in the audit row" \
  || bad "A: the CARRY audit row lost a field: $(printf '%s\n' "$out" | grep -m1 'pr=502 action=LAND')"
order="$(awk '/^RAILBG start /{print $3}' "$T/railbg.log" | tr '\n' ' ')"
ck "$order" "501 502 503 " "A: the rails are driven in the group's order, ONE at a time"
ck "$(grep -c '^RAILBG wait' "$T/railbg.log")" 3 "A: exactly three rail waits — no extra dispatch, no retry"
grep -q '^RAILBG wait 501 3600$' "$T/railbg.log" && ok "A: every wait carries the per-PR wall bound" \
  || bad "A: the wait did not carry --rail-max: $(grep -m1 '^RAILBG wait' "$T/railbg.log")"
grep -q '^BATCH-SUMMARY landed=3 not-landed=0 refused-in-plan=1 of=3 planned$' <<<"$out" \
  && ok "A: the summary counts the plan's refusals apart from the drive's failures" \
  || bad "A: the summary is wrong: $(printf '%s\n' "$out" | grep -m1 BATCH-SUMMARY)"
for pr in 501 502 503; do
  f="$FARM/out/auto-owner-repo-$pr.out"
  [ -s "$f" ] || { bad "A: no per-PR verdict file for $pr (auto-rail's cooldown reads it)"; continue; }
  grep -q "^BATCH-RAIL pr=$pr" "$f" && grep -q 'state=landed' "$f" || bad "A: $pr's verdict file does not carry the rail's state"
done
[ "$(ls "$FARM/out" | grep -vc '^auto-owner-repo-50[123]\.out$')" -eq 0 ] && ok "A: a verdict file was written for every landed PR and no other" \
  || bad "A: unexpected files in the out dir: $(ls "$FARM/out" | tr '\n' ' ')"

# ── B. FAIL CLOSED: one unreadable row refuses the WHOLE batch ─────────────────────────────────────
echo "── B. an unreadable row refuses the batch, and NOTHING is dispatched ──"
printf '%s\n' '{"pr": "505", "verdict": "BLOCKED(unreadable)", "error": "gh: could not read the PR"}' >> "$T/fixture.json"
: > "$T/railbg.log"
out="$(run_driver 501 502 503 504 505 2>&1)"; rc=$?
ck "$rc" 3 "B: an unverifiable row exits 3 (refused), not 0/1"
grep -q 'BATCH-REFUSED pr=505 reason=unverifiable' <<<"$out" \
  && ok "B: the unreadable PR is NAMED with the read failure" \
  || bad "B: the unverifiable row is not named"
grep -q 'nothing dispatched' <<<"$out" \
  && ok "B: the refusal says the group was not dispatched" \
  || bad "B: the refusal does not say nothing was dispatched"
ck "$(wc -l < "$T/railbg.log" | tr -d ' ')" 0 "B: the rail was invoked ZERO times — the batch is refused as a unit, not per row"

# ── C. AN AMBIGUOUS HEAD refuses the batch too ────────────────────────────────────────────────────
echo "── C. a head that moved under the plan refuses the batch ──"
: > "$T/railbg.log"
out="$(run_driver 501 502 --expect-head "501=$(printf 'b%.0s' {1..40}),502=$(printf 'a%.0s' {1..40})" 2>&1)"; rc=$?
ck "$rc" 3 "C: a head mismatch exits 3"
grep -q 'reason=head-mismatch planned=bbbbbbbbbbbb live=aaaaaaaaaaaa' <<<"$out" \
  && ok "C: the mismatch names both heads" || bad "C: the mismatch row is missing/wrong"
ck "$(wc -l < "$T/railbg.log" | tr -d ' ')" 0 "C: nothing was dispatched on a plan the caller cannot vouch for"

# ── D. A REFUSED RAIL does not stop the group, and is not counted as landed ───────────────────────
echo "── D. a refusal mid-group is reported, and the rest of the group still runs ──"
python3 - "$T/fixture.json" <<'PY'
import json, sys
rows = [json.loads(l) for l in open(sys.argv[1], encoding="utf-8") if l.strip()]
for r in rows:
    if r["pr"] == "502":
        r["rail"] = {"rc": 20, "recommend": "REFUSED", "confirmed": "false",
                     "row": "refused pr=502 run=x repo=owner/repo pid=none rail_pid=none rc=20 pr_state=OPEN merged=- started=- log_bytes=1 log_age_s=1\nadmin-merge: \u2717 BLOCK \u2014 CONFLICTING base\n"}
open(sys.argv[1], "w", encoding="utf-8").write("".join(json.dumps(r) + "\n" for r in rows))
PY
: > "$T/railbg.log"
rm -f "$FARM/out"/*
write_group 501 502 503
out="$(run_driver --prs-file "$T/group.tsv")"; rc=$?
ck "$rc" 1 "D: a non-landed LAND row exits 1"
grep -q '^BATCH-RESULT pr=502 .*state=refused rc=20 merged=false' <<<"$out" \
  && ok "D: the refusal is reported with rail-run's state and rc" || bad "D: the refusal row is wrong"
ck "$(grep -c '^RAILBG wait' "$T/railbg.log")" 3 "D: the two other PRs were still driven (a refusal is not a group abort)"
grep -q '^CONFLICTED$' "$FARM/out/auto-owner-repo-502.out" \
  && ok "D: the rail's CONFLICTED token survives into the per-PR file (the long cooldown still applies)" \
  || bad "D: the per-PR file lost the head-only token auto-rail's cooldown greps for"

# ── E. A 'landed' whose recorded read says otherwise is NOT a landing ─────────────────────────────
echo "── E. rail-run says landed but merged=false is not counted as a landing ──"
python3 - "$T/fixture.json" <<'PY'
import json, sys
rows = [json.loads(l) for l in open(sys.argv[1], encoding="utf-8") if l.strip()]
for r in rows:
    if r["pr"] == "501":
        r["rail"] = {"rc": 0, "recommend": "LANDED", "confirmed": "false",
                     "row": "landed pr=501 run=x repo=owner/repo pid=none rail_pid=none rc=0 pr_state=CLOSED merged=- started=- log_bytes=1 log_age_s=1\n"}
open(sys.argv[1], "w", encoding="utf-8").write("".join(json.dumps(r) + "\n" for r in rows))
PY
rm -f "$FARM/out"/*
write_group 501
out="$(run_driver --prs-file "$T/group.tsv")"; rc=$?
ck "$rc" 1 "E: an unconfirmed landing exits 1"
grep -q '^BATCH-RESULT pr=501 .*merged=false' <<<"$out" \
  && ok "E: the row prints the recorded merged= value it actually read" || bad "E: the unconfirmed landing was smoothed over"

# ── F. THE BOUND IS ENFORCED **AND IDENTITY-FENCED**: a rail still running at --rail-max is TERM'd
# ONLY when the recorded pid's argv still names `atomic-land.sh` WITH this row's PR as a standalone token;
# an unfenced pid is never signalled and never counted against --max-kills.
echo "── F. a rail still running at the bound is TERM'd, but only behind an argv identity fence ──"
# ⛔ THE FIXTURE IS THE **RAIL'S** ARGV, NOT THE RECORDER'S (#4176 review round 2, P1). `rail_pid` is the
# pid of rail-run's recorder SUBSHELL, and that subshell `exec`s the rail:
#   ( trap - HUP TERM INT; exec bash <the rail path> <its args> ) &   ->   railpid=$!  (rail-run.sh:1232-4)
# so `ps -p <pid> -o args=` reads `bash <…>/atomic-land.sh <PR> …`. A fixture spawned as
# `bash rail-run.sh __exec …` proved the fence against the argv the process had BEFORE the exec — the
# fence then matched nothing in production and every bound answered NOT-KILLED (which is why the rail had
# no wall bound at all: the batch path launches rail-run.sh directly, never through lane-bound.sh).
# MUTANT this fixture reddens: fencing on `rail-run.sh __exec` again — F1 then fails to kill, exactly as
# production did.
mkdir -p "$T/fake"
cat > "$T/fake/atomic-land.sh" <<'SH'
#!/bin/bash
sleep 300 & child=$!
trap 'kill "$child" 2>/dev/null; exit 143' TERM
wait "$child"
SH
chmod +x "$T/fake/atomic-land.sh"

# F1 — FENCED: the argv is the rail's own, so TERM is delivered and the kill IS counted.
( exec bash "$T/fake/atomic-land.sh" 501 ) &
FENCED_PID=$!
sleep 0.3
mkdir -p "$FARM/out1"
python3 - "$T/fixture.json" "$FENCED_PID" <<'PY'
import json, sys
rows = [json.loads(l) for l in open(sys.argv[1], encoding="utf-8") if l.strip()]
for r in rows:
    if r["pr"] == "501":
        r["rail"] = {"rc": 10, "recommend": "PENDING", "confirmed": "false",
                     "row": "running pr=501 run=x repo=owner/repo pid=1 rail_pid=%s rc=none pr_state=OPEN merged=- started=- log_bytes=1 log_age_s=1\n" % sys.argv[2]}
open(sys.argv[1], "w", encoding="utf-8").write("".join(json.dumps(r) + "\n" for r in rows))
PY
rm -f "$FARM/out"/*
write_group 501
out="$(run_driver --prs-file "$T/group.tsv" --rail-max 1 --out-dir "$FARM/out1" --max-kills 2)"; rc=$?
sleep 1
kill -0 "$FENCED_PID" 2>/dev/null && bad "F: the argv-fenced rail pid was NOT killed at the bound" \
  || ok "F: the argv-fenced rail pid was TERM'd at the bound (mutant: never signal at all → this reddens)"
ck "$rc" 1 "F: a bounded rail is not reported as landed"
grep -q "^BATCH-BOUND pr=501 .*rail_pid=$FENCED_PID fenced=\[" <<<"$out" \
  && ok "F: the bound names the pid AND the matched argv it killed on" \
  || bad "F: no fenced BATCH-BOUND line: $(printf '%s\n' "$out" | grep -m1 BATCH-BOUND)"
compgen -G "$FARM/out1/batch-bound-kills-owner-repo-501-*" >/dev/null \
  && ok "F: the kill is recorded in the head-keyed ledger" \
  || bad "F: the kill ledger was not written (the retry loop would be unbounded)"
grep -q "atomic-land.sh 501" "$FARM/out1"/batch-bound-kills-owner-repo-501-* \
  && ok "F: the ledger line carries the RAIL argv it fenced on (atomic-land.sh + this row's PR)" \
  || bad "F: the ledger line does not record what was killed"

# F·1b — the PR TOKEN IS PART OF THE FENCE. A live process that names atomic-land.sh but a DIFFERENT PR is
# another row's rail: signalling it would kill an unrelated landing. MUTANT it reddens: dropping the
# standalone-PR clause (fence on `atomic-land.sh` alone) — the victim then dies and the ledger is written.
( exec bash "$T/fake/atomic-land.sh" 502 ) &
WRONGPR_PID=$!
sleep 0.3
mkdir -p "$FARM/out1b"
python3 - "$T/fixture.json" "$WRONGPR_PID" <<'PY'
import json, sys
rows = [json.loads(l) for l in open(sys.argv[1], encoding="utf-8") if l.strip()]
for r in rows:
    if r["pr"] == "501":
        r["rail"] = {"rc": 10, "recommend": "PENDING", "confirmed": "false",
                     "row": "running pr=501 run=x repo=owner/repo pid=1 rail_pid=%s rc=none pr_state=OPEN merged=- started=- log_bytes=1 log_age_s=1\n" % sys.argv[2]}
open(sys.argv[1], "w", encoding="utf-8").write("".join(json.dumps(r) + "\n" for r in rows))
PY
rm -f "$FARM/out"/*
write_group 501
out="$(run_driver --prs-file "$T/group.tsv" --rail-max 1 --out-dir "$FARM/out1b" --max-kills 2)"; rc=$?
sleep 1
kill -0 "$WRONGPR_PID" 2>/dev/null \
  && ok "F·1b: a pid naming atomic-land.sh for a DIFFERENT PR SURVIVES (the PR is a standalone-token clause)" \
  || bad "F·1b: another PR's rail was killed — the fence does not check WHICH row's rail this is"
[ -z "$(ls "$FARM/out1b" 2>/dev/null | grep '^batch-bound-kills-')" ] \
  && ok "F·1b: no ledger entry for the wrong-PR pid (a head that never wedged is not capped)" \
  || bad "F·1b: a kill was recorded against a pid that was not proven to be this row's rail"
kill -9 "$WRONGPR_PID" 2>/dev/null; wait "$WRONGPR_PID" 2>/dev/null || true

# F2 — UNFENCED (the P1 this arm exists for): the recorded pid is a LIVE process whose argv does NOT
# name the rail. Pre-fix this process was TERM'd and the kill was counted against the head, so a
# reused pid would be killed AND a head that never wedged could be capped. Mutant: `os.kill(int(pid))`
# with no fence → the victim dies (first assertion) and the ledger is written (second).
sleep 300 &
UNFENCED_PID=$!
mkdir -p "$FARM/out2"
python3 - "$T/fixture.json" "$UNFENCED_PID" <<'PY'
import json, sys
rows = [json.loads(l) for l in open(sys.argv[1], encoding="utf-8") if l.strip()]
for r in rows:
    if r["pr"] == "501":
        r["rail"] = {"rc": 10, "recommend": "PENDING", "confirmed": "false",
                     "row": "running pr=501 run=x repo=owner/repo pid=1 rail_pid=%s rc=none pr_state=OPEN merged=- started=- log_bytes=1 log_age_s=1\n" % sys.argv[2]}
open(sys.argv[1], "w", encoding="utf-8").write("".join(json.dumps(r) + "\n" for r in rows))
PY
rm -f "$FARM/out"/*
write_group 501
out="$(run_driver --prs-file "$T/group.tsv" --rail-max 1 --out-dir "$FARM/out2" --max-kills 2)"; rc=$?
sleep 1
kill -0 "$UNFENCED_PID" 2>/dev/null \
  && ok "F: an UNFENCED live pid SURVIVES the bound — the fence refuses to signal a stranger" \
  || bad "F: the recorded pid was killed without proving it is the rail (no identity fence)"
[ -z "$(ls "$FARM/out2" 2>/dev/null | grep '^batch-bound-kills-')" ] \
  && ok "F: no kill ledger was written, so --max-kills is not armed against a head that never wedged" \
  || bad "F: a kill was recorded for a pid that was never proven to be the rail"
grep -q "NOT-KILLED pid=$UNFENCED_PID reason=no-identity-fence" <<<"$out" \
  && ok "F: the abstention is announced as NOT-KILLED … reason=no-identity-fence" \
  || bad "F: the refused kill is silent: $(printf '%s\n' "$out" | grep -m1 BATCH-BOUND)"
ck "$rc" 1 "F: an unfenced bound is still not a landing (and no verdict was invented for the row)"
# reap quietly: a bare `kill -9` on a background job prints a "Killed" job notice into the suite output
kill -9 "$UNFENCED_PID" 2>/dev/null; wait "$UNFENCED_PID" 2>/dev/null || true
UNFENCED_PID=""

# F3 — THE LEDGER APPEND IS GUARDED (P2). It used to be a bare `open(..., 'a')` while `write_out`
# catches `OSError`, so a `PermissionError` on --out-dir killed the driver BETWEEN rows: the remaining
# LAND rows were never dispatched, no BATCH-SUMMARY was printed, and --max-kills could never arm.
# MUTANT: the unguarded `with open(led, 'a')` → the driver dies, so the second PR is never waited on
# and there is no summary/ledger line (all three asserts below redden).
echo "── F3. an unwritable kill ledger is a LOUD line, never a dead driver mid-group ──"
( exec bash "$T/fake/atomic-land.sh" 501 ) &
FENCED2_PID=$!
sleep 0.3
RO="$T/blocked-ledger"
mkdir -p "$RO"
# ⛔ RETARGETED (review cycle 14, P2): a DIRECTORY at the ledger path is now REFUSED at COUNT time (F3b),
# so it can no longer reach the append this arm exists to cover. The ledger is therefore a real, READABLE
# file that cannot be APPENDED to (mode 0444, non-root): the read succeeds (0 rows, so the row IS driven),
# and the append raises PermissionError. The write-probe underneath is the NON-VACUITY check — under a
# root runner 0444 is still writable, the append would succeed, and this arm would pass proving nothing.
LEDC="$RO/batch-bound-kills-owner-repo-501-aaaaaaaaaaaa"
: > "$LEDC"; chmod 0444 "$LEDC"
if : >> "$LEDC" 2>/dev/null; then
  bad "F3: the fixture ledger is APPENDABLE (a root runner?), so the append guard cannot be exercised — refusing to report a vacuous pass"
fi
python3 - "$T/fixture.json" "$FENCED2_PID" <<'PY'
import json, sys
rows = [json.loads(l) for l in open(sys.argv[1], encoding="utf-8") if l.strip()]
for r in rows:
    if r["pr"] == "501":
        r["rail"] = {"rc": 10, "recommend": "PENDING", "confirmed": "false",
                     "row": "running pr=501 run=x repo=owner/repo pid=1 rail_pid=%s rc=none pr_state=OPEN merged=- started=- log_bytes=1 log_age_s=1\n" % sys.argv[2]}
    elif r["pr"] == "503":
        r["rail"] = {"rc": 0, "recommend": "LANDED", "confirmed": "true"}
open(sys.argv[1], "w", encoding="utf-8").write("".join(json.dumps(r) + "\n" for r in rows))
PY
: > "$T/railbg.log"
write_group 501 503
out="$(run_driver --prs-file "$T/group.tsv" --rail-max 1 --out-dir "$RO" 2>&1)"; rc=$?
grep -q 'BATCH-LEDGER-FAILED' <<<"$out" \
  && ok "F3: the unwritable ledger is announced loudly (BATCH-LEDGER-FAILED), not raised" \
  || bad "F3: the unwritable ledger was silent or fatal: $(printf '%s\n' "$out" | tail -1)"
grep -q '^RAILBG wait 503' "$T/railbg.log" \
  && ok "F3: the group CONTINUED — the second LAND row was still dispatched after the ledger failed" \
  || bad "F3: the second LAND row was never dispatched: $(grep -c '^RAILBG wait' "$T/railbg.log") wait(s)"
grep -q '^BATCH-SUMMARY ' <<<"$out" \
  && ok "F3: the run still reached BATCH-SUMMARY (the driver did not die mid-group)" \
  || bad "F3: no BATCH-SUMMARY — the driver aborted on the ledger write"
chmod 0644 "$LEDC" 2>/dev/null || true
rm -f "$LEDC" 2>/dev/null || true

# ── F3b. AN UNREADABLE KILL LEDGER IS UNCERTAINTY, NOT "ZERO KILLS" (review cycle 14, P2) ─────────────
# `kill_count` caught every `OSError` and answered 0, which made "no ledger yet" (correctly 0) and
# "ledger present but unreadable" (UNCERTAINTY) the same answer — so `--max-kills` silently could not
# arm and a head that deterministically wedges at its rail bound was re-driven every pass for ever (the
# #4001 shape the knob exists to stop). It contradicted this file's own rule two functions up
# (`rail_pid_identity`: a failed read is UNCERTAINTY, never evidence of death).
# MUTANT: restore `except OSError: return 0` → the refusal line is absent, the rail for 501 IS started,
# and all three assertions below redden.
echo "── F3b. an unreadable kill ledger refuses the row — it does not report room under the cap ──"
RO2="$T/blocked-ledger-read"
mkdir -p "$RO2"
# A DIRECTORY at the ledger's exact path: `open()` raises IsADirectoryError while every other read and
# write into --out-dir still works, which isolates the COUNT (F3 above isolates the APPEND).
mkdir -p "$RO2/batch-bound-kills-owner-repo-501-aaaaaaaaaaaa"
: > "$T/railbg.log"
write_group 501 503
out="$(run_driver --prs-file "$T/group.tsv" --rail-max 1 --out-dir "$RO2" --max-kills 2 2>&1)"; rc=$?
grep -q 'verdict=ledger-unreadable' <<<"$out" \
  && ok "F3b: the row is REFUSED naming the unreadable ledger, not skipped as if it had 0 kills" \
  || bad "F3b: an unreadable ledger was read as '0 kills' — --max-kills silently cannot arm"
grep -q '^RAILBG start 501' "$T/railbg.log" \
  && bad "F3b: the rail for 501 was STARTED anyway — an uncountable bound was treated as room left" \
  || ok "F3b: no rail was started for the row whose kill bound cannot be counted"
grep -q '^RAILBG wait 503' "$T/railbg.log" \
  && ok "F3b: the group CONTINUED to the next row (one unmeasurable row does not stop the batch)" \
  || bad "F3b: the group stopped at the unmeasurable row"
rmdir "$RO2/batch-bound-kills-owner-repo-501-aaaaaaaaaaaa" 2>/dev/null || true

# ── F3c. A DANGLING-SYMLINK LEDGER IS UNCERTAINTY TOO — AND THAT IS THE BRANCH THIS FIX ADDS ────────
# F3b covers a DIRECTORY at the path (`IsADirectoryError`, a different exception). The two lines this
# arm exists for separate `FileNotFoundError` into "nothing is there" (0, a measurement) and "the path
# is a dangling symlink" (unresolvable, raise) — and without an arm, DELETING those two lines left the
# whole suite green (measured in review: 63/63 with the branch removed), so the fix's whole thesis was
# asserted nowhere. The target must be inside a NON-EXISTENT directory: `record_kill` opens with `"a"`,
# which would create a file (and follow the link happily) if the target could be created.
# MUTANT: delete `if os.path.lexists(path): raise` → the row is dispatched, the rail for 501 starts,
# and all three assertions below redden.
echo "── F3c. a ledger path that is a DANGLING SYMLINK refuses the row — it is not 'no kills yet' ──"
RO3="$T/dangling-ledger-read"
mkdir -p "$RO3"
ln -s "$RO3/does-not-exist/x" "$RO3/batch-bound-kills-owner-repo-501-aaaaaaaaaaaa" 2>/dev/null \
  && ok "F3c: the ledger path is a DANGLING SYMLINK (the shape this fix separates)" \
  || bad "F3c: could not create the dangling symlink — the arm would be vacuous"
{ [ -L "$RO3/batch-bound-kills-owner-repo-501-aaaaaaaaaaaa" ]; } \
  && ok "F3c: …and it really is a symlink, not a directory (so it is not F3b again)" \
  || bad "F3c: the fixture is not a symlink"
: > "$T/railbg.log"
write_group 501 503
out="$(run_driver --prs-file "$T/group.tsv" --rail-max 1 --out-dir "$RO3" --max-kills 2 2>&1)"; rc=$?
grep -q 'verdict=ledger-unreadable' <<<"$out" \
  && ok "F3c: an UNRESOLVABLE ledger is REFUSED, not read as '0 kills'" \
  || bad "F3c: a dangling-symlink ledger was read as '0 kills' — the branch this fix adds is missing"
grep -q '^RAILBG start 501' "$T/railbg.log" \
  && bad "F3c: the rail for 501 was STARTED on a bound that cannot be counted" \
  || ok "F3c: no rail was started for the row whose kill bound cannot be counted"
grep -q '^RAILBG wait 503' "$T/railbg.log" \
  && ok "F3c: the group CONTINUED past the unresolvable row" \
  || bad "F3c: the group stopped at the unresolvable row"
rm -f "$RO3/batch-bound-kills-owner-repo-501-aaaaaaaaaaaa" 2>/dev/null || true

# ── F3d. THE SAME, ONE LEVEL UP: a DANGLING `--out-dir` (review of this commit, P3) ──────────────────
# `os.path.lexists` answers about the LAST component, so a dangling ANCESTOR still reached `return 0`
# and reported "room under the cap" while `record_kill` on the same path reports BATCH-LEDGER-FAILED.
# MUTANT: drop the `lexists(parent) and not isdir(parent)` line → 501 is dispatched and the rail starts.
echo "── F3d. a DANGLING --out-dir refuses the row — the writer and the counter must not disagree ──"
RO4="$T/dangling-out-dir"
mkdir -p "$RO4"
ln -s "$RO4/does-not-exist" "$RO4/out" 2>/dev/null
: > "$T/railbg.log"
write_group 501 503
out="$(run_driver --prs-file "$T/group.tsv" --rail-max 1 --out-dir "$RO4/out" --max-kills 2 2>&1)"; rc=$?
grep -q '^RAILBG start 501' "$T/railbg.log" \
  && bad "F3d: the rail for 501 was STARTED under an unresolvable --out-dir" \
  || ok "F3d: no rail was started when --out-dir itself is unresolvable"
rm -f "$RO4/out" 2>/dev/null || true

# F3e: the CONTROL that keeps F3d honest — an --out-dir that simply does NOT EXIST YET is legitimate
# (`record_kill` makedirs it), so a fresh output directory must measure 0 and NOT be refused. Without
# this arm, "raise whenever the parent is missing" would pass F3d and break the first write on every
# new output dir.
echo "── F3e. CONTROL: a --out-dir that does not exist YET is not 'unresolvable' ──"
: > "$T/railbg.log"
write_group 503
out="$(run_driver --prs-file "$T/group.tsv" --rail-max 1 --out-dir "$T/fresh-out-dir" --max-kills 2 2>&1)"; rc=$?
grep -q '^RAILBG start 503' "$T/railbg.log" \
  && ok "F3e: a fresh (absent) --out-dir is NOT refused — absent is a measurement, not uncertainty" \
  || bad "F3e: an absent --out-dir was refused — the fix over-blocked the ordinary first write"

# ── F4. A KILL THAT WAS NEVER DELIVERED EARNS NO KILL CREDIT (review cycle 3, P2) ──────────────────
# `record_kill(...)` ran UNCONDITIONALLY after `try: os.kill(...) except OSError`, so `ESRCH` (the pid was
# reaped between the identity fence and the signal) or `EPERM` still counted against the head —
# contradicting this file's own rule that "a head that never wedged must not be skipped on the next pass by
# a cap it never earned". Two such entries make the head unlandable (`state=skipped verdict=bound-kills`)
# until a new head lands.
# MUTANT this arm reddens: moving `record_kill` back outside the success path — the ledger is then written
# for a signal that raised, and the two assertions on the file count flip.
# The fence is made to PASS for a pid that cannot be signalled by putting a stub `ps` on PATH: that is
# exactly "fenced, then reaped before the signal", without racing a real process. Nothing else in the
# driver calls `ps` (the one call site is `rail_pid_identity`), so the stub is scoped to this arm.
echo "── F4. a kill that raised ESRCH is NOT counted against the head ──"
mkdir -p "$T/fakeps"
printf '#!/bin/sh\nprintf "%%s\\n" "bash /nonexistent/scripts/atomic-land.sh 501"\n' > "$T/fakeps/ps"
chmod +x "$T/fakeps/ps"
sleep 0.02 & REAPED_PID=$!
wait "$REAPED_PID" 2>/dev/null || true
kill -0 "$REAPED_PID" 2>/dev/null \
  && bad "F4: the fixture pid $REAPED_PID is still alive, so the kill would not raise ESRCH and this arm proves nothing" \
  || ok "F4: the fixture pid $REAPED_PID is GONE (its pid still fences — via the stub \`ps\` — but cannot be signalled)"
mkdir -p "$FARM/out4"
python3 - "$T/fixture.json" "$REAPED_PID" <<'PY'
import json, sys
rows = [json.loads(l) for l in open(sys.argv[1], encoding="utf-8") if l.strip()]
for r in rows:
    if r["pr"] == "501":
        r["rail"] = {"rc": 10, "recommend": "PENDING", "confirmed": "false",
                     "row": "running pr=501 run=x repo=owner/repo pid=1 rail_pid=%s rc=none pr_state=OPEN merged=- started=- log_bytes=1 log_age_s=1\n" % sys.argv[2]}
open(sys.argv[1], "w", encoding="utf-8").write("".join(json.dumps(r) + "\n" for r in rows))
PY
: > "$T/railbg.log"
write_group 501
out="$(PATH="$T/fakeps:$PATH" run_driver --prs-file "$T/group.tsv" --rail-max 1 --out-dir "$FARM/out4" --max-kills 2 2>&1)"; rc=$?
grep -q 'could not TERM rail_pid=' <<<"$out" \
  && ok "F4: the undelivered signal is reported (the OSError is not swallowed into a claim of a kill)" \
  || bad "F4: the failed signal is silent: $(printf '%s\n' "$out" | grep -m1 BATCH-BOUND)"
grep -q "NOT-KILLED pid=$REAPED_PID reason=kill-failed (nothing recorded)" <<<"$out" \
  && ok "F4: …and it says NOT-KILLED … reason=kill-failed (nothing recorded)" \
  || bad "F4: the failed signal does not say that nothing was recorded"
[ -z "$(ls "$FARM/out4" 2>/dev/null | grep '^batch-bound-kills-')" ] \
  && ok "F4: NO ledger row was written, so --max-kills cannot arm against a head whose rail was never signalled" \
  || bad "F4: a kill was recorded for a signal that RAISED — two of these make an unwedged head unlandable (MUTANT: record_kill outside the success path)"
ck "$(grep -c '^RAILBG wait' "$T/railbg.log")" 2 \
  "F4: the wait/re-read still ran (the ROW's own state decides the verdict, not the driver)"
ck "$rc" 1 "F4: an un-killed bound is still not a landing"

# ── G. THE FARM DECLARATION, and the flat-layout rail resolution ──────────────────────────────────
echo "── G. the deployed set declares the machinery, and rail-bg resolves a FLAT farm ──"
FLEET="$(sed -n 's/^fleet_srcs=(\(.*\))$/\1/p' "$REPO_ROOT/pi-bootstrap/setup.sh")"
[ -n "$FLEET" ] || bad "G: could not read fleet_srcs from setup.sh"
for n in landing/bulk.py landing/landability.py landing/rail-bg.sh landing/batch-land.py rail-run.sh atomic-land.sh; do
  case " $FLEET " in *" $n "*) ok "G: fleet_srcs delivers $n";; *) bad "G: fleet_srcs does NOT deliver $n (#4176 item 1)";; esac
done
# Drive the SHIPPED ladder on the flat sandbox: the first existing candidate must be the flat rail.
ladder="$(sed -n '/^rail_candidates()/,/^}/p' "$RAILBG_SRC")"
[ -n "$ladder" ] || bad "G: rail-bg.sh no longer has a rail_candidates() ladder"
res=""
if [ -n "$ladder" ]; then
  printf '%s\n' "$ladder" > "$T/ladder.sh"
  res="$(SELF_DIR="$FARM/scripts/landing" LAND_DIR="$FARM/scripts" bash -c '
    . "$1"
    while IFS= read -r c; do [ -f "$c" ] && { ( cd "$(dirname "$c")" && printf "%s/%s" "$(pwd)" "$(basename "$c")" ); break; }; done < <(rail_candidates)' _ "$T/ladder.sh" 2>/dev/null)"
fi
ck "$res" "$FARM/scripts/atomic-land.sh" "G: on a flat farm the ladder resolves \$DEST/scripts/atomic-land.sh (the pre-fix default did not)"

# ── H. THE FILE'S OWN HEAD COLUMN IS THE PLAN'S HEAD MAP (the P2 this arm exists for) ──────────
# `read_input` returns (pr, head, out) and `main()` used to dispatch on `pr` alone, so NOTHING compared
# the group's planned heads to the live ones in production (auto-rail never passes --expect-head) while
# the docstring and README both promised the guard. Mutant: `expect = parse_expect(...)` without the
# file's heads → the mismatch is not seen, the row is dispatched, rc is not 3 and the rail log is not
# empty, so all four assertions below redden together.
echo "── H. a group file whose head is not the live head refuses the batch ──"
: > "$T/railbg.log"
rm -f "$FARM/out"/*
rprintf_head="$(printf 'b%.0s' {1..40})"   # the fixture's live head is 'aaaa…'
: > "$T/group.tsv"
printf '501\t%s\t%s\n' "$rprintf_head" "$FARM/out/auto-owner-repo-501.out" >> "$T/group.tsv"
out="$(run_driver --prs-file "$T/group.tsv" 2>&1)"; rc=$?
ck "$rc" 3 "H: a row whose FILE head is not the live head exits 3 (refused before dispatch)"
grep -q 'BATCH-REFUSED pr=501 reason=head-mismatch planned=bbbbbbbbbbbb live=aaaaaaaaaaaa' <<<"$out" \
  && ok "H: the refusal names both heads, so the caller can see which revision moved" \
  || bad "H: the file-head mismatch is not reported: $(printf '%s\n' "$out" | grep -m1 BATCH-REFUSED)"
grep -q 'nothing dispatched' <<<"$out" \
  && ok "H: the group-scoped refusal says nothing was dispatched" \
  || bad "H: the refusal does not say nothing was dispatched"
ck "$([[ $(wc -l < "$T/railbg.log" | tr -d ' ') == 0 ]] && echo 0 || echo X)" 0 \
  "H: the file's planned head IS the head map — the rail was never invoked for it"
# and the pin still wins over the file when both are given (the caller's statement is the specific one)
: > "$T/railbg.log"
out="$(env BATCH_FIXTURE="$T/fixture.json" BATCH_RAILBG_LOG="$T/railbg.log" \
  python3 "$FARM/scripts/landing/batch-land.py" --repo-dir "$FARM" --prs-file "$T/group.tsv" \
  --expect-head "501=$(printf 'a%.0s' {1..40})" --dry-run 2>&1)"; rc=$?
ck "$rc" 0 "H: --expect-head is merged OVER the file's head (a caller pin wins, so the row plans)"
grep -q '^BATCH-PLAN .*head-mismatch=0$' <<<"$out" \
  && ok "H: …and the plan reflects the merged map" || bad "H: the merged expect map did not take effect"

# ── H·2. THE DRY-RUN EXIT IS NOT THE LANDING EXIT (agent-infra#4176 review cycle 5, P2) ──────────────
# `main()` returns 0 on `--dry-run` BEFORE the `if not land: return 1` arm, so the SAME plan that exits 1
# (no row landable) exits 0 under `--dry-run` — because nothing was dispatched. The docstring and the README
# both described the non-dry-run contract only, and the two documents were then free to disagree with the
# code in opposite directions (measured: land=0 → rc 1 live, rc 0 dry). This pins the pair, so neither the
# code nor either document can drift alone. MUTANT: move the `--dry-run` return below the `if not land`
# arm (or drop it) → the first assertion reddens; make the live path return 0 with no LAND row → the second
# reddens; delete the README's dry-run paragraph → the third reddens.
echo "── H·2. --dry-run exits 0 on a plan with nothing landable, and the live run exits 1 ──"
: > "$T/railbg.log"
rm -f "$FARM/out"/*
{
  fixture_row 501 'BLOCKED(checks-failed)' NEEDS-REVIEW d1 -   # planned, verified, NOT landable
} > "$T/fixture.json"
write_group 501
out="$(run_driver --prs-file "$T/group.tsv" --dry-run)"; rc=$?
ck "$rc" 0 "H·2: a --dry-run whose plan has NO landable row still exits 0 (the plan printed; nothing dispatched)"
grep -q '^BATCH-DRY-RUN ' <<<"$out" \
  && ok "H·2: …and it says DRY-RUN, so 0 cannot be misread as a landing" \
  || bad "H·2: the dry-run arm did not print BATCH-DRY-RUN"
ck "$(wc -l < "$T/railbg.log" | tr -d ' ')" 0 "H·2: …and the rail was never invoked (nothing was dispatched, which is why 0 is honest there)"
out="$(run_driver --prs-file "$T/group.tsv")"; rc=$?
ck "$rc" 1 "H·2: the SAME plan without --dry-run exits 1 (no row was landable) — the pair is the contract"
grep -q -- '--dry-run` OVERRIDES THAT CONTRACT' "$HERE/README.md" \
  && ok "H·2: the README states the dry-run override beside the exit codes" \
  || bad "H·2: the README no longer states the dry-run override beside the exit codes"

echo "───────────────────────────────────────────────────────────────────"
if [ "$fail" -eq 0 ]; then echo "✅ batch-land suite: all $pass assertions passed"; else echo "❌ batch-land suite: $fail failure(s), $pass passed"; fi
exit $([ "$fail" -eq 0 ] && echo 0 || echo 1)
