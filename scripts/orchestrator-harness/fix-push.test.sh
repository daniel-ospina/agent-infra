#!/bin/bash
# fix-push.test.sh — the fixer's push hands the record to the CARRY arm (#4176).
#
# THE DEFECT UNDER TEST. `fix-one.sh`'s brief told the fixer to `git push origin $BR` raw. A raw push
# moves the head and the attestation is bound to the head, so a base-only integration — whose reviewed
# DIFF is unchanged — killed the record every cycle, and the next beat re-cut the PR. Measured on
# tortoise#13879: thirteen candidate markers, none matching, because the diff hash had moved.
#
# WHAT IS ASSERTED, and it is all behaviour on a REAL repo with a REAL remote (a bare clone in $T, so
# nothing here touches GitHub):
#   A  a carry answer re-mints the RECORD'S OWN verdict at the RECORD'S reviewed head (never the live
#      head, never an invented verdict) and says so;
#   B  `fresh` (the reviewed content really changed) re-mints NOTHING and tells the fixer a fresh review
#      is owed — the direction that must never become a silent pass;
#   C  `head` (the record already covers it) re-mints nothing;
#   D  a FAILED push exits with git's own code and attempts nothing;
#   E  an AMBIGUOUS head (origin moved after the push) is refused rather than re-bound;
#   F  a non-clean-family record is never re-minted;
#   G  no recorder at all: the push stands, the carry step says so, and the exit code is 0 (a record
#      question must not fail the fixer's turn);
#   H  the fixer brief points at this command and no longer offers a raw push.
#
# Exit 0 = every assertion passed.
set -u
HERE=$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")" && pwd)
SUT="$HERE/fix-push.sh"
FIXONE="$HERE/fix-one.sh"
for f in "$SUT" "$FIXONE"; do [ -r "$f" ] || { echo "FATAL: missing $f" >&2; exit 2; }; done

T="$(mktemp -d "${TMPDIR:-/tmp}/fix-push-test.XXXXXX")"
trap 'rm -rf "$T"' EXIT
pass=0 fail=0
ok()  { printf '  ✅ %s\n' "$1"; pass=$((pass + 1)); }
bad() { printf '  ❌ %s\n' "$1"; fail=$((fail + 1)); }
ck()  { if [ "$1" = "$2" ]; then ok "$3"; else bad "$3 (want '$2', got '$1')"; fi; }

export HOME="$T/home"; mkdir -p "$HOME/.pi/agent/reviews"
GITC=(git -c user.email=test@example.invalid -c user.name=test -c init.defaultBranch=main)

# ── a real repo with a real (local) remote ────────────────────────────────────────────────────────
git init -q --bare "$T/origin.git"
mkdir -p "$T/wt"
( cd "$T/wt" && "${GITC[@]}" init -q . && echo base > f.txt && "${GITC[@]}" add f.txt \
  && "${GITC[@]}" commit -qm base && "${GITC[@]}" branch -M main \
  && git remote add origin "$T/origin.git" && git push -q origin main \
  && git branch -M fix/x && echo one >> f.txt && "${GITC[@]}" commit -qam one \
  && git push -q origin fix/x ) || { echo "FATAL: fixture repo setup failed" >&2; exit 2; }

# The recorder is the SUT's only decision source, so it is stubbed at its own CLI: `--check-carry`
# prints the token, the positional form records the re-mint call.
RECORDER_LOG="$T/recorder.log"
cat > "$T/record-review.sh" <<'SH'
#!/bin/bash
if [ "${1:-}" = "--check-carry" ]; then
  case "${CC_TOKEN:-carry}" in
    unreadable) printf '3:unreadable\n' >&2; exit 3;;
  esac
  printf '%s\n' "${CC_TOKEN:-carry}"
  exit "${CC_RC:-0}"
fi
printf '%s\n' "$*" >> "${RECORDER_LOG:?}"
exit "${RR_RC:-0}"
SH
chmod +x "$T/record-review.sh"

write_record() { # <verdict> <reviewed-head>
  python3 - "$HOME/.pi/agent/reviews/owner-repo-42.json" "$1" "$2" <<'PY'
import json, sys
json.dump({"verdict": sys.argv[2], "head_sha": sys.argv[3], "diff_sha256": "d" * 64},
          open(sys.argv[1], "w"))
PY
}
run_sut() { # env passthrough; args appended
  RECORDER="$T/record-review.sh" REPO=owner/repo RECORDER_LOG="$RECORDER_LOG" \
    bash "$SUT" 42 fix/x "$T/wt" "$@"
}
push_new_commit() { ( cd "$T/wt" && echo "$1" >> f.txt && "${GITC[@]}" commit -qam "$1" && git push -q origin fix/x ); }
REVIEWED="$(printf '1%.0s' {1..40})"

echo "── A. carry: the record's OWN verdict is re-minted at the RECORD'S reviewed head ──"
write_record clean "$REVIEWED"
: > "$RECORDER_LOG"
out="$(CC_TOKEN=carry run_sut)"; rc=$?
ck "$rc" 0 "A: a carried record exits 0 (the push succeeded)"
ck "$(cat "$RECORDER_LOG")" "42 $REVIEWED clean owner/repo" "A: the re-mint names the REVIEWED head and the record's own verdict — not the live head, not an invented one"
printf '%s\n' "$out" | grep -q 'CARRY-REBOUND' && ok "A: the outcome is stated as CARRY-REBOUND" \
  || bad "A: no CARRY-REBOUND line: $(printf '%s\n' "$out" | tail -2 | tr '\n' ' ')"

echo "── B. fresh content: NO re-mint, and the fixer is told a review is owed ──"
: > "$RECORDER_LOG"
out="$(CC_TOKEN=fresh run_sut)"; rc=$?
ck "$rc" 0 "B: a changed diff still exits 0 (the push happened)"
ck "$(cat "$RECORDER_LOG")" "" "B: nothing was re-minted — a changed diff cannot inherit the old verdict"
printf '%s\n' "$out" | grep -qi 'FRESH REVIEW' && ok "B: the fixer is told a fresh review is owed" \
  || bad "B: the fresh answer did not say a review is owed"

echo "── C. head: a record that already covers this head is left alone ──"
: > "$RECORDER_LOG"
out="$(CC_TOKEN=head run_sut)"; rc=$?
ck "$rc" 0 "C: exits 0"
ck "$(cat "$RECORDER_LOG")" "" "C: no re-mint is attempted"

echo "── D. a FAILED push: git's own code, and no carry attempt ──"
: > "$RECORDER_LOG"
( cd "$T/wt" && git remote set-url origin "$T/nonexistent.git" )
out="$(CC_TOKEN=carry run_sut 2>&1)"; rc=$?
[ "$rc" -ne 0 ] && ok "D: a failed push exits non-zero (git's code)" || bad "D: a failed push exited 0"
ck "$(cat "$RECORDER_LOG")" "" "D: no record step was attempted after a failed push"
printf '%s\n' "$out" | grep -q 'NO record step was attempted' && ok "D: it says nothing was attempted" \
  || bad "D: the failure does not say the record step was skipped"
( cd "$T/wt" && git remote set-url origin "$T/origin.git" )

echo "── E. an AMBIGUOUS head (origin moved) is refused, not re-bound ──"
# The race is made deterministic with a `git` shim (the SUT shells out to `git` by NAME): `push` reports
# success while `rev-parse HEAD` and `ls-remote` disagree — exactly the state a second push produces.
# ⛔ THE SHIM HAS NO PASSTHROUGH, DELIBERATELY. It used to end in `exec /usr/bin/git "$@"`, which reads as
# ordinary shell and is what a fixture WRITES — but it also makes this suite unrunnable: the fleet's
# working-tree-discard guard classifies a script's git operations statically, and a git VERB that is not a
# literal (`git "$@"`) is by its own rule UNVERIFIABLE, so it fails closed and refuses to execute the whole
# suite (#709). That refusal is correct about what it can see, and the fixture is what should change: the
# SUT issues exactly four git calls (`rev-parse --show-toplevel`, `push`, `rev-parse HEAD`, `ls-remote`),
# so the shim answers each ONE, statically, and delegates nothing. A stub whose behaviour is fully enumerated
# is also a stronger fixture: a call nobody expected now fails loudly instead of silently reaching real git.
mkdir -p "$T/shim"
cat > "$T/shim/git" <<'SH'
#!/bin/bash
case "$*" in
  *" rev-parse HEAD")        printf '%s\n' "${SHIM_LOCAL:?}"; exit 0;;
  *" ls-remote "*)            printf '%s\trefs/heads/fix/x\n' "${SHIM_REMOTE:?}"; exit 0;;
  *" push "*)                 printf 'Everything up-to-date\n'; exit "${SHIM_PUSH_RC:-0}";;
  *" rev-parse --show-toplevel") printf '%s\n' "${SHIM_TOPLEVEL:-$PWD}"; exit 0;;
  *) printf 'fix-push shim: UNEXPECTED git call: %s\n' "$*" >&2; exit 97;;
esac
SH
chmod +x "$T/shim/git"
H1="$(printf 'a%.0s' {1..40})"; H2="$(printf 'b%.0s' {1..40})"
: > "$RECORDER_LOG"
out="$(PATH="$T/shim:$PATH" SHIM_LOCAL="$H1" SHIM_REMOTE="$H2" CC_TOKEN=carry run_sut)"; rc=$?
ck "$rc" 0 "E: exits 0 (the push itself reported success)"
ck "$(cat "$RECORDER_LOG")" "" "E: nothing was re-bound to a revision nobody wrote"
printf '%s\n' "$out" | grep -q 'AMBIGUOUS' && ok "E: the ambiguity is named" || bad "E: no AMBIGUOUS line"

echo "── F. a non-clean-family record is never re-minted ──"
write_record not-clean "$REVIEWED"
: > "$RECORDER_LOG"
out="$(PATH="$T/shim:$PATH" SHIM_LOCAL="$H1" SHIM_REMOTE="$H1" CC_TOKEN=carry run_sut)"; rc=$?
ck "$rc" 0 "F: exits 0"
ck "$(cat "$RECORDER_LOG")" "" "F: only a clean-family verdict may be carried — nothing was re-minted"
printf '%s\n' "$out" | grep -q 'cannot re-mint' && ok "F: the refusal names the reason" \
  || bad "F: the non-clean refusal is silent"

echo "── G. no recorder: the push stands, exit 0, and the gap is stated ──"
write_record clean "$REVIEWED"
out="$(RECORDER="$T/does-not-exist.sh" REPO=owner/repo bash "$SUT" 42 fix/x "$T/wt")"; rc=$?
ck "$rc" 0 "G: an unavailable recorder does not fail the fixer's turn"
printf '%s\n' "$out" | grep -q 'no usable record-review.sh' && ok "G: the missing recorder is stated" \
  || bad "G: the missing recorder is silent"

echo "── H. the fixer brief routes the push through this command ──"
grep -qF 'fix-push.sh' "$FIXONE" && ok "H: fix-one.sh's brief names fix-push.sh" \
  || bad "H: the brief does not mention fix-push.sh (#4176 item 3)"
grep -qF 'push: `git -C "$WT" push origin $BR`' "$FIXONE" \
  && bad "H: the brief STILL tells the fixer to push raw (the record-killer)" \
  || ok "H: the brief no longer tells the fixer to push raw"
grep -qF 'Do NOT merge. Do NOT amend already-pushed commits' "$FIXONE" \
  && ok "H: the brief's push discipline (worktree, no amend) survived the edit" \
  || bad "H: the brief lost its push discipline"

echo "───────────────────────────────────────────────────────────────────"
if [ "$fail" -eq 0 ]; then echo "✅ fix-push suite: all $pass assertions passed"
else echo "❌ fix-push suite: $fail failure(s), $pass passed"; fi
exit $([ "$fail" -eq 0 ] && echo 0 || echo 1)
