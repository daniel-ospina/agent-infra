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
cleanup() { [ -n "${SLEEP_PID:-}" ] && kill -9 "$SLEEP_PID" 2>/dev/null; rm -rf "$T"; }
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
printf '%s\n' "$out" | grep -q '^BATCH-PLAN repo=owner/repo n=4 land=3 refused=1 unverifiable=0 head-mismatch=0$' \
  && ok "A: ONE bulk read classified the whole group (land=3 refused=1)" \
  || bad "A: the plan line is wrong/missing: $(printf '%s\n' "$out" | grep -m1 BATCH-PLAN)"
printf '%s\n' "$out" | grep -q '^BATCH-ROW pr=504 action=REFUSED reason=BLOCKED(checks-failed)' \
  && ok "A: the red PR is named with the rail's own reason (not silently dropped)" \
  || bad "A: the red PR's REFUSED row is missing or unnamed"
printf '%s\n' "$out" | grep -q '^BATCH-ROW pr=502 action=LAND verdict=CARRY binding=CARRY head=aaaaaaaaaaaa diff=d2 .*findings=3 record_verdict=clean' \
  && ok "A: a CARRY row lands, and its own head/diff/verdict/findings are in the audit row" \
  || bad "A: the CARRY audit row lost a field: $(printf '%s\n' "$out" | grep -m1 'pr=502 action=LAND')"
order="$(awk '/^RAILBG start /{print $3}' "$T/railbg.log" | tr '\n' ' ')"
ck "$order" "501 502 503 " "A: the rails are driven in the group's order, ONE at a time"
ck "$(grep -c '^RAILBG wait' "$T/railbg.log")" 3 "A: exactly three rail waits — no extra dispatch, no retry"
grep -q '^RAILBG wait 501 3600$' "$T/railbg.log" && ok "A: every wait carries the per-PR wall bound" \
  || bad "A: the wait did not carry --rail-max: $(grep -m1 '^RAILBG wait' "$T/railbg.log")"
printf '%s\n' "$out" | grep -q '^BATCH-SUMMARY landed=3 not-landed=0 refused-in-plan=1 of=3 planned$' \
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
printf '%s\n' "$out" | grep -q 'BATCH-REFUSED pr=505 reason=unverifiable' \
  && ok "B: the unreadable PR is NAMED with the read failure" \
  || bad "B: the unverifiable row is not named"
printf '%s\n' "$out" | grep -q 'nothing dispatched' \
  && ok "B: the refusal says the group was not dispatched" \
  || bad "B: the refusal does not say nothing was dispatched"
ck "$(wc -l < "$T/railbg.log" | tr -d ' ')" 0 "B: the rail was invoked ZERO times — the batch is refused as a unit, not per row"

# ── C. AN AMBIGUOUS HEAD refuses the batch too ────────────────────────────────────────────────────
echo "── C. a head that moved under the plan refuses the batch ──"
: > "$T/railbg.log"
out="$(run_driver 501 502 --expect-head "501=$(printf 'b%.0s' {1..40}),502=$(printf 'a%.0s' {1..40})" 2>&1)"; rc=$?
ck "$rc" 3 "C: a head mismatch exits 3"
printf '%s\n' "$out" | grep -q 'reason=head-mismatch planned=bbbbbbbbbbbb live=aaaaaaaaaaaa' \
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
printf '%s\n' "$out" | grep -q '^BATCH-RESULT pr=502 .*state=refused rc=20 merged=false' \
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
printf '%s\n' "$out" | grep -q '^BATCH-RESULT pr=501 .*merged=false' \
  && ok "E: the row prints the recorded merged= value it actually read" || bad "E: the unconfirmed landing was smoothed over"

# ── F. THE BOUND IS ENFORCED: a rail still running at --rail-max is TERM'd, and rail-run says killed
echo "── F. a rail still running at the bound is TERM'd (the #4001 bound, carried into the batch) ──"
sleep 300 &
SLEEP_PID=$!
python3 - "$T/fixture.json" "$SLEEP_PID" <<'PY'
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
out="$(run_driver --prs-file "$T/group.tsv" --rail-max 1 --out-dir "$FARM/out")"; rc=$?
sleep 1
kill -0 "$SLEEP_PID" 2>/dev/null && bad "F: the recorded rail pid was NOT killed at the bound" || ok "F: the recorded rail pid was TERM'd at the bound"
ck "$rc" 1 "F: a bounded rail is not reported as landed"
printf '%s\n' "$out" | grep -q '^BATCH-BOUND pr=501 .*rail_pid=' && ok "F: the bound is announced with the pid it acted on" \
  || bad "F: no BATCH-BOUND line"
ls "$FARM/out" | grep -q '^batch-bound-kills-owner-repo-501-' && ok "F: the kill is recorded in the head-keyed ledger" \
  || bad "F: the kill ledger was not written (the retry loop would be unbounded)"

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

echo "───────────────────────────────────────────────────────────────────"
if [ "$fail" -eq 0 ]; then echo "✅ batch-land suite: all $pass assertions passed"; else echo "❌ batch-land suite: $fail failure(s), $pass passed"; fi
exit $([ "$fail" -eq 0 ] && echo 0 || echo 1)
