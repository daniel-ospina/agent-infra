#!/bin/bash
# ============================================================
# test-state-doc.sh — the SHIPPED STATE DOCUMENT leg (#4319)
#
# THE DEFECT. `~/.pi/agent/state/LANE-BRIEF-PREAMBLE.md` is READ by the harness on every dispatch
# (`scripts/orchestrator-harness/mandate-preflight.sh` names it in the block `spawn-gate.sh` appends to
# every brief) and was INSTALLED BY NOTHING: no repo file of that name existed, `pi-bootstrap/setup.sh`
# states that its farm copies nothing into `$DEST/state/`, and `pi-bootstrap/cell-install.sh` had no leg
# for it. Measured 2026-12-04 across the five cmux cells: 4 had no preamble at all, so a rule added to it
# reached one box out of five, and the other four printed `MISSING … LANE-BRIEF-PREAMBLE.md` on every
# dispatch while the lane read nothing. A reader holds the expectation; nothing installed the datum.
#
# WHAT THIS SUITE PINS (each item is a failure mode, not a restatement of the code):
#
#   (a) THE VERDICTS, on the ARTIFACT — absent, altered, unreadable, symlinked, directory-occupied, and
#       `SOURCE-MISSING` (the CHECKOUT does not ship it) each get their OWN answer, because they have
#       different remedies (`ship` vs `re-install` vs `chmod` vs `move it aside` vs `re-clone`). Collapsing
#       them is how an operator is sent to the wrong fix — the lesson mandate-preflight.sh records for its
#       own collectors. THIS is the arm that reds on the pre-fix tree: there is no leg to ask.
#   (b) THE INSTALL REPAIRS AND SAYS SO — a box with no preamble ends up byte-identical to the shipped
#       copy, in a `state/` directory that did not exist; a DIFFERING pre-existing copy is REPLACED (the
#       repo copy is the source of truth) but preserved once as `.bak-bootstrap`, loudly, so a rule that
#       only ever lived on one box is not silently destroyed.
#   (c) REAL setup.sh, END TO END — the Mac path delivers the file to `$HOME/.pi/agent/state/` and its
#       read-back says `byte-identical`. A shipped source that is absent from the checkout FAILS the run
#       (an incomplete checkout must not report a successful install), and an IRREGULAR destination — a
#       DIRECTORY occupying the path — fails it too, rather than `mv` renaming into the directory and
#       exiting 0 over a path where nothing landed.
#   (d) REAL cell-install.sh `--verify`, END TO END — absent ⇒ a FAIL naming the path; present ⇒ the
#       `verified N shipped state document(s)` line and no FAIL; altered ⇒ a FAIL naming it as NOT the
#       shipped bytes. `--verify` writes nothing, so this is the half that can see drift a re-install
#       would have papered over.
#   (e) ONE DECLARATION — `state_doc_srcs_rel`, on ONE line in setup.sh, read here by an INDEPENDENT
#       parser, resolves to a file the checkout really ships. An empty, renamed or wrapped assignment
#       would otherwise install nothing and certify every box.
#
# ⛔ WHAT THIS SUITE DOES NOT DRIVE, stated rather than implied: setup.sh's leg is exercised only through
# a real end-to-end run (c). It cannot be exercised in isolation the way the library can, because the leg
# lives inline in a 1,600-line bootstrap that also converges launchd and the shell profile — so (c) runs
# the WHOLE bootstrap against a throwaway HOME, the same harness `test-farm-unfarm.sh` uses for the same
# reason, with `npm` and `launchctl` stubbed and real launchctl unreachable.
#
# Hermetic: the repo is READ ONLY except for a throwaway COPY made here ($COPY); HOME and CELL_HOME are
# temp dirs; nothing writes to the real `~/.pi/agent`.
#
# Usage:  bash pi-bootstrap/tests/test-state-doc.sh
# Exit:   0 = all assertions passed, 1 = at least one failure.
# ============================================================
set -uo pipefail

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
SETUP="$ROOT/pi-bootstrap/setup.sh"
LIB="$ROOT/pi-bootstrap/lib/state-doc.sh"
CELL_INSTALL="$ROOT/pi-bootstrap/cell-install.sh"

TMP="$(mktemp -d "${TMPDIR:-/tmp}/state-doc-test.XXXXXX")"
trap 'rm -rf "$TMP"' EXIT
HOME_DIR="$TMP/home"
DEST_HOME="$HOME_DIR/.pi/agent"
CELL_HOME="$TMP/cell-home"
CELL_DEST="$CELL_HOME/.pi/agent"
COPY="$TMP/infra"
FAKEBIN="$TMP/bin"
LOG="$TMP/runs.log"
FAILURES=0

fail() { echo "FAIL: $*" >&2; FAILURES=$((FAILURES + 1)); }
ok()   { echo "ok: $*"; }
hdr()  { echo "== $*"; }
: > "$LOG"

mkdir -p "$HOME_DIR" "$FAKEBIN" "$CELL_HOME"
cat > "$FAKEBIN/npm" <<'EOF'
#!/bin/bash
# Stub: setup.sh / cell-install.sh run `npm install` per extension; keep this offline.
mkdir -p node_modules
echo x > node_modules/.package-lock.json
exit 0
EOF
cat > "$FAKEBIN/launchctl" <<'EOF'
#!/bin/bash
# #446: real launchctl must NEVER be reachable from a temp-HOME setup run. install-launchd refuses a
# non-real HOME before it calls launchctl, so a hit here is a failure, not a stall.
echo "UNEXPECTED launchctl call: $*" >> "${LAUNCHCTL_LOG:?}"
exit 99
EOF
chmod +x "$FAKEBIN/npm" "$FAKEBIN/launchctl"
export LAUNCHCTL_LOG="$TMP/launchctl.log"
: > "$LAUNCHCTL_LOG"
export PATH="$FAKEBIN:$PATH"

# --- a throwaway checkout, so the end-to-end runs never touch the real repo ----------
# setup.sh derives INFRA_ROOT from its own location and writes into $HOME; cell-install.sh reads
# scripts/, extensions/, skills/, templates/ and tools/ from the checkout it is pointed at.
mkdir -p "$COPY"
cp -R "$ROOT/pi-bootstrap" "$ROOT/scripts" "$ROOT/extensions" "$ROOT/skills" "$ROOT/templates" "$ROOT/tools" "$ROOT/mcp-servers" "$COPY/" 2>/dev/null
# ⛔ THE COPY MUST BE A CHECKOUT THE INSTALLER ACCEPTS, OR EVERY ARM SILENTLY TESTS THE REAL REPO.
# `cell-install.sh`'s `is_infra_checkout` requires all four of these, and when a partially-copied tree fails
# it FALLS THROUGH to `$AGENT_INFRA_PATH` — measured while writing this suite: a copy without
# `manifest.json` made every `--verify` arm read the REAL repo's declaration, so mutating the copy's
# declaration changed nothing and the arms passed against the wrong tree.
cp "$ROOT/manifest.json" "$COPY/"
SHIPPED_PREAMBLE="$COPY/templates/LANE-BRIEF-PREAMBLE.md"
# ⛔ THE DECLARED SET IS READ ONCE, ABOVE EVERY ARM THAT USES IT. The suite now verifies MORE THAN ONE state
# document (`templates/LANE-BRIEF-PREAMBLE.md` AND `templates/TORTOISE-GRAPH-BRIEF.md`, #4319's mechanism
# with a second row), so an arm that hardcodes "one document" or one filename stops testing the mechanism
# and starts testing the CURRENT list — it would stay green while the second row went uninstalled, which is
# the exact silence (#4319) this leg exists to remove. Row counts are DERIVED from the declaration here.
SETUP_ORIG="$(cat "$COPY/pi-bootstrap/setup.sh")"
restore_setup() { printf '%s\n' "$SETUP_ORIG" > "$COPY/pi-bootstrap/setup.sh"; }
DECLARED="$(python3 - "$ROOT/pi-bootstrap/setup.sh" <<'PYE'
import re
import sys

src = open(sys.argv[1]).read()
found = re.findall(r'^state_doc_srcs_rel="([^"]*)"', src, re.M | re.S)
if len(found) != 1:
    sys.exit(0)
print("\n".join(r.strip() for r in found[0].splitlines() if r.strip()))
PYE
)"
N_DECL="$(printf '%s\n' "$DECLARED" | grep -c '[^[:space:]]' || true)"

run_setup() {
  echo "---- setup.sh (HOME=$HOME_DIR) ----" >> "$LOG"
  HOME="$HOME_DIR" bash "$COPY/pi-bootstrap/setup.sh" >> "$LOG" 2>&1
}

# ===========================================================================
hdr "(e) the declaration: ONE assignment in setup.sh, an INDEPENDENT reader, a file the checkout ships"
# Deliberately NOT the leg's own reader: an assignment only the leg can parse is a private format, and the
# cross-check is the point. ⛔ THE READER MUST ACCEPT WHAT THE SHELL ACCEPTS — a quoted value may span
# lines (bash reads it that way, and so does `read_state_doc_set`), so a line-oriented `sed` here would red
# a legitimate two-entry declaration with a message blaming the wrong cause (measured: python returned both
# rows, sed returned nothing). One assignment is required, because two would make the shell and the cell
# reader disagree about which list is real. `$DECLARED` was read that way at the top of the suite.
if [ -z "$DECLARED" ]; then
  fail "(e) pi-bootstrap/setup.sh does not declare state_doc_srcs_rel=\"…\" EXACTLY ONCE — nothing declares the preamble, so no installer owes it (or two do, and the shell and the cell reader would install different lists)"
fi
# ⛔ BOTH MANDATED FILES, BY NAME. The row loop below proves the mechanism carries EVERY row; this pair is
# the part that is a REQUIREMENT rather than a consequence — `mandate-preflight.sh` names exactly these two
# on every dispatch, so a declaration that lost one of them installs a clean, verified, WRONG set.
for _required in templates/LANE-BRIEF-PREAMBLE.md templates/TORTOISE-GRAPH-BRIEF.md; do
  if ! grep -qx "$_required" <<<"$DECLARED"; then
    fail "(e) the declaration does not name $_required (got: $(tr '\n' ' ' <<<"$DECLARED")) — mandate-preflight names it on every dispatch, so a box would keep reporting it MISSING while this suite stayed green"
  fi
done
if [ -n "$DECLARED" ]; then
  while IFS= read -r _row; do
    [ -n "$_row" ] || continue
    if [ ! -f "$ROOT/$_row" ]; then
      fail "(e) the declaration names $_row but this checkout does not ship it — the box would install nothing and every reader would report MISSING"
    elif [ ! -s "$ROOT/$_row" ]; then
      fail "(e) $_row is EMPTY — an empty document is indistinguishable from no document to a lane that reads it"
    fi
  done <<<"$DECLARED"
  ok "(e) one declaration (a multi-line value is allowed, as the shell allows it), and the checkout really ships every one of its $N_DECL row(s)"
fi

if [ ! -f "$LIB" ]; then
  fail "(a) $LIB does not exist — nothing installs OR verifies the preamble (this is the #4319 defect itself)"
  echo ""
  echo "FAILED: $FAILURES problem(s)"
  exit 1
fi

# shellcheck source=/dev/null
. "$LIB"

# ===========================================================================
hdr "(a) the verdicts: each state gets its own answer, because each has its own remedy"
UNIT="$TMP/unit"
mkdir -p "$UNIT"
printf 'shipped bytes\nsecond line\n' > "$UNIT/src.md"
ABSENT="$UNIT/dest.md"

out="$(state_doc_verify "$UNIT/src.md" "$ABSENT")"; rc=$?
if [ "$rc" -ne 1 ] || [ "${out%% *}" != "MISSING" ]; then
  fail "(a) an ABSENT file did not answer MISSING/rc=1 (rc=$rc out=\"$out\")"
elif [ -n "$(state_doc_problem "$out" || true)" ]; then
  ok "(a) absent ⇒ MISSING, with the remedy 're-run the installer': $(state_doc_problem "$out" || true)"
else
  fail "(a) MISSING rendered no reason — a verdict with no remedy is a verdict an operator cannot act on"
fi

printf 'shipped bytes\nsecond line\nTAMPERED\n' > "$UNIT/dest.md"
out="$(state_doc_verify "$UNIT/src.md" "$UNIT/dest.md")"; rc=$?
if [ "$rc" -ne 3 ] || [ "${out%% *}" != "DIFFERS" ]; then
  fail "(a) an ALTERED file did not answer DIFFERS/rc=3 (rc=$rc out=\"$out\")"
elif grep -q 'NOT the shipped bytes' <<<"$(state_doc_problem "$out" || true)"; then
  ok "(a) altered ⇒ DIFFERS, and its remedy is re-install (never the MISSING remedy 'ship the file')"
else
  fail "(a) DIFFERS rendered the MISSING remedy — the two states collapsed into one answer"
fi

cp "$UNIT/src.md" "$UNIT/dest.md"; chmod 000 "$UNIT/dest.md"
if [ -r "$UNIT/dest.md" ]; then
  ok "(a) unreadable: SKIPPED — this user can read a 000 file (root); the branch is covered by code review, not measured here"
else
  out="$(state_doc_verify "$UNIT/src.md" "$UNIT/dest.md")"; rc=$?
  if [ "$rc" -ne 5 ] || [ "${out%% *}" != "UNREADABLE" ]; then
    fail "(a) an UNREADABLE file did not answer UNREADABLE/rc=5 (rc=$rc out=\"$out\") — reporting it ABSENT prescribes the wrong remedy"
  else
    ok "(a) unreadable ⇒ UNREADABLE (chmod, not ship)"
  fi
fi
chmod 644 "$UNIT/dest.md"

rm -f "$UNIT/dest.md"; ln -s "$UNIT/nowhere" "$UNIT/dest.md"
out="$(state_doc_verify "$UNIT/src.md" "$UNIT/dest.md")"; rc=$?
if [ "$rc" -ne 4 ] || [ "${out%% *}" != "IRREGULAR" ]; then
  fail "(a) a SYMLINK (dangling) did not answer IRREGULAR/rc=4 (rc=$rc out=\"$out\") — a symlink does not carry the bytes and dangles when its checkout is reaped"
else
  ok "(a) a symlink ⇒ IRREGULAR (it does not carry the bytes)"
fi
rm -f "$UNIT/dest.md"; mkdir -p "$UNIT/dest.md"
out="$(state_doc_verify "$UNIT/src.md" "$UNIT/dest.md")"; rc=$?
if [ "$rc" -ne 4 ] || [ "${out%% *}" != "IRREGULAR" ]; then
  fail "(a) a DIRECTORY at the destination did not answer IRREGULAR/rc=4 (rc=$rc out=\"$out\")"
else
  ok "(a) a directory ⇒ IRREGULAR (move it aside)"
fi
rmdir "$UNIT/dest.md"

out="$(state_doc_verify "$UNIT/no-such-source.md" "$UNIT/dest.md")"; rc=$?
if [ "$rc" -ne 2 ] || [ "${out%% *}" != "SOURCE-MISSING" ]; then
  fail "(a) an absent SOURCE (incomplete checkout) did not answer SOURCE-MISSING/rc=2 (rc=$rc out=\"$out\") — it would report the BOX as missing a file the checkout never had"
elif ! grep -q 'incomplete checkout' <<<"$(state_doc_problem "$out" || true)"; then
  fail "(a) SOURCE-MISSING did not say 'incomplete checkout' — the remedy is re-clone, not ship"
else
  ok "(a) absent source ⇒ SOURCE-MISSING, and it does NOT blame the box"
fi

out="$(state_doc_verify "$UNIT/src.md" "$UNIT/src.md")"; rc=$?
if [ "$rc" -ne 0 ] || [ "${out%% *}" != "OK" ]; then
  fail "(a) a byte-identical file did not answer OK/rc=0 (rc=$rc out=\"$out\")"
else
  ok "(a) byte-identical ⇒ OK"
fi

# ===========================================================================
hdr "(a2) what a declared ROW is: one definition, shared with the cell's reader"
# An indented / wrapped multi-line declaration is legitimate (a quoted bash value may span lines), so both
# readers must trim a row the same way. This is the Mac/cell agreement the whole declaration design rests on,
# and it is cheap to drive HERE rather than by a full bootstrap run per shape.
if [ "$(state_doc_trim '  templates/x.md 	')" != "templates/x.md" ]; then
  fail "(a2) state_doc_trim does not strip surrounding whitespace — an indented row would make setup.sh look for a path with spaces, report 'incomplete checkout — re-clone', and abort while a cell installs it cleanly"
elif [ -n "$(state_doc_trim '   ')" ]; then
  fail "(a2) a whitespace-only row survives state_doc_trim — it would be counted as a declared document setup.sh cannot find"
else
  ok "(a2) rows are trimmed by ONE shared definition, so an indented/wrapped declaration means the same thing on a Mac and on a cell"
fi

# ===========================================================================
hdr "(b) install: repairs an absent file, replaces a stale one, and never destroys it silently"
INST="$TMP/inst"
mkdir -p "$INST"
# The destination directory does NOT exist — the real state of a fresh cell (measured 2026-12-04).
out="$(state_doc_install "$UNIT/src.md" "$INST/state/doc.md")"; rc=$?
if [ "$rc" -ne 0 ]; then
  fail "(b) install into a fresh box failed (rc=$rc out=\"$out\")"
elif [ ! -f "$INST/state/doc.md" ]; then
  fail "(b) install reported success and left no file at $INST/state/doc.md — the #1931 class"
elif ! cmp -s "$UNIT/src.md" "$INST/state/doc.md"; then
  fail "(b) the installed bytes are not the shipped bytes"
elif ! grep -q '^OK ' <<<"$out"; then
  fail "(b) the install did not END in a read-back verdict (out=\"$out\") — the copy's exit code is not the verdict"
else
  ok "(b) install on a box with no state/ creates it and lands the shipped bytes, verified by read-back"
fi

# A hand-edited (or stale) copy: the REPO is the source of truth, so it is replaced — but the local rule
# must survive somewhere, or the first install deletes the only record of it.
printf 'a rule that only ever lived on this box\n' > "$INST/state/doc.md"
out="$(state_doc_install "$UNIT/src.md" "$INST/state/doc.md")"; rc=$?
if [ "$rc" -ne 0 ]; then
  fail "(b) install over a DIFFERING copy failed (rc=$rc out=\"$out\")"
elif ! cmp -s "$UNIT/src.md" "$INST/state/doc.md"; then
  fail "(b) the differing copy was NOT replaced by the shipped bytes — the source of truth does not reach the box"
elif [ ! -f "$INST/state/doc.md.bak-bootstrap" ]; then
  fail "(b) the differing copy was replaced WITHOUT being preserved — a rule that only lived there is destroyed"
elif ! grep -q 'a rule that only ever lived on this box' "$INST/state/doc.md.bak-bootstrap"; then
  fail "(b) the .bak-bootstrap does not hold the bytes that were replaced"
elif ! grep -q 'NOTE' <<<"$out"; then
  fail "(b) the replacement was silent (no NOTE in the output) — the operator learns of it only by finding the .bak"
else
  ok "(b) a differing copy is replaced by the shipped bytes AND preserved as .bak-bootstrap, loudly"
fi

# ⛔ THE SECOND INSTALL IS THE ARM THAT PINS "WRITTEN ONCE". Without it, deleting the `[ -e
# "$dest.bak-bootstrap" ]` guard restores the defect where a SECOND install destroys the hand-authored copy
# the first one preserved — and the suite stays green.
printf 'an edit made AFTER the first install\n' > "$INST/state/doc.md"
out="$(state_doc_install "$UNIT/src.md" "$INST/state/doc.md")"; rc=$?
if [ "$rc" -ne 0 ]; then
  fail "(b) the SECOND install over a re-differed copy failed (rc=$rc out=\"$out\")"
elif ! cmp -s "$UNIT/src.md" "$INST/state/doc.md"; then
  fail "(b) the second install did not land the shipped bytes"
elif ! grep -q 'a rule that only ever lived on this box' "$INST/state/doc.md.bak-bootstrap"; then
  fail "(b) the second install REPLACED the .bak-bootstrap — the hand-authored copy the first install promised to keep is gone (the defect the backup-once rule exists for)"
elif ! grep -q 'REPLACED' <<<"$out"; then
  fail "(b) the second install did not say the current copy is REPLACED (a NOTE reading 'preserved' while discarding it is worse than no note)"
else
  ok "(b) a second install keeps the FIRST backup and says plainly that this copy is replaced"
fi

printf 'an occupant\n' > "$INST/blocker"
rm -f "$INST/state/doc2.md"; mkdir -p "$INST/state/doc2.md"
out="$(state_doc_install "$INST/blocker" "$INST/state/doc2.md")"; rc=$?
if [ "$rc" -eq 0 ]; then
  fail "(b) install reported success with a DIRECTORY at the destination — \`mv -f file dir\` moves INTO it and exits 0, so this is a false PASS over a path where nothing landed"
else
  ok "(b) a directory at the destination is refused instead of silently 'succeeding'"
fi

# ===========================================================================
hdr "(c) real setup.sh: the Mac path delivers the file, and fails loudly over what it cannot deliver"
run_setup; rc=$?
PREAMBLE_DEST="$DEST_HOME/state/LANE-BRIEF-PREAMBLE.md"
if [ "$rc" -ne 0 ]; then
  fail "(c) setup.sh failed (rc=$rc) — see $LOG"
elif [ ! -f "$PREAMBLE_DEST" ]; then
  fail "(c) setup.sh reported success and left NO preamble at $PREAMBLE_DEST — the harness would read nothing on every dispatch (#4319)"
elif ! cmp -s "$SHIPPED_PREAMBLE" "$PREAMBLE_DEST"; then
  fail "(c) the installed preamble is not byte-identical to the shipped one"
elif ! grep -q "state documents: $N_DECL installed and read back byte-identical" "$LOG"; then
  fail "(c) setup.sh installed the documents but did not say it READ THEM BACK ($N_DECL declared) — the verification is not observable (see $LOG)"
else
  # EVERY declared row, not just the preamble: the mandated pair is verified by name above, and this loop is
  # what proves the LEG carries all of them (a second row that the loop never reached would leave the graph
  # brief absent on a box whose install printed a green read-back verdict over the other file).
  _c_ok=1
  while IFS= read -r _row; do
    [ -n "$_row" ] || continue
    _dest="$DEST_HOME/state/$(basename "$_row")"
    if [ ! -f "$_dest" ]; then
      fail "(c) setup.sh reported success and left NO $(basename "$_row") at $_dest — the harness would read nothing on every dispatch (#4319)"
      _c_ok=0
    elif ! cmp -s "$COPY/$_row" "$_dest"; then
      fail "(c) the installed $(basename "$_row") is not byte-identical to the shipped one"
      _c_ok=0
    fi
  done <<<"$DECLARED"
  if [ "$_c_ok" -eq 1 ]; then
    ok "(c) setup.sh: every declared state document installed at \$HOME/.pi/agent/state/, byte-identical, read back ($N_DECL of $N_DECL)"
  fi
fi

# The source is what the checkout SHIPS. Remove it from the throwaway checkout: an incomplete checkout must
# FAIL the run, not install a partial layer and certify it.
ALTERED_HOME="$TMP/home2"
mkdir -p "$ALTERED_HOME"
mv "$SHIPPED_PREAMBLE" "$TMP/held-preamble.md"
HOME="$ALTERED_HOME" bash "$COPY/pi-bootstrap/setup.sh" >> "$LOG" 2>&1; rc=$?
mv "$TMP/held-preamble.md" "$SHIPPED_PREAMBLE"
if [ "$rc" -eq 0 ]; then
  fail "(c) setup.sh ACCEPTED a checkout whose declared preamble is ABSENT — an incomplete checkout certified as a successful install"
elif ! grep -q 'incomplete checkout' "$LOG"; then
  fail "(c) the missing-source run failed but did not say 'incomplete checkout' (the remedy is re-clone, not ship)"
else
  ok "(c) setup.sh refuses a checkout that no longer ships the declared preamble, naming the real remedy"
fi

# ⛔ ONE NEGATIVE ARM, NOT TWO, AND THE REASON IS THE SUITE'S COST: a full setup.sh run against a fresh HOME
# is ~1.5 min here (extensions + 300 skills), so a third arm would spend more CI time than the behaviour it
# adds. The IRREGULAR destination — a DIRECTORY occupying the path, where `mv -f file dir` renames INTO it
# and exits 0 over nothing — is pinned in (b) against the library these two arms both end in, and the arm
# above already pins the WIRING claim (setup.sh exits non-zero and names the real remedy when the leg's
# verdict is a failure). A second shape of the same wiring is a second facet, not a second behaviour.

# (c2) THE FLOOR. An EMPTY declaration is the obvious "turn it off for now" edit, and without a floor the
# loop runs zero times, nothing fails, and setup.sh prints a read-back verdict over zero files and exits 0 —
# the #4319 silence itself, facing the other way. Driven with its OWN log so the arm cannot be satisfied by
# an earlier run's text.
python3 - "$COPY/pi-bootstrap/setup.sh" <<'PYC2'
import re, sys
p = sys.argv[1]
s = open(p).read()
s = re.sub(r'^state_doc_srcs_rel="[^"]*"', 'state_doc_srcs_rel=""', s, count=1, flags=re.M | re.S)
open(p, "w").write(s)
PYC2
C2_LOG="$TMP/c2.log"
HOME="$ALTERED_HOME" bash "$COPY/pi-bootstrap/setup.sh" > "$C2_LOG" 2>&1; rc=$?
# ⛔ RESTORE THE WHOLE DECLARATION, NOT ONE ROW. Writing a single-row value back (what this did while the
# leg carried one document) would silently drop every other declared document for all the arms BELOW —
# they would then test a declaration this suite itself had rewritten, which is how a two-row declaration
# could still be "verified" while one row was never installed anywhere.
restore_setup
if [ "$rc" -eq 0 ]; then
  fail "(c2) setup.sh ACCEPTED an EMPTY state_doc_srcs_rel and reported success — a certification over zero delivered documents"
elif ! grep -q 'state_doc_srcs_rel declares NO state document' "$C2_LOG"; then
  fail "(c2) the empty-declaration run failed but did not name the declaration as the cause (see $C2_LOG)"
elif grep -q 'state documents: 0 installed' "$C2_LOG"; then
  fail "(c2) the empty-declaration run still printed a read-back verdict over zero documents"
else
  ok "(c2) an empty declaration is refused by setup.sh's floor, naming the declaration (no verdict over zero files)"
fi

# ===========================================================================
hdr "(d) real cell-install.sh --verify: the cell path sees drift an install would have papered over"
mkdir -p "$CELL_DEST/state"
out="$(env -u HARNESS -u AGENT_INFRA_PATH CELL_HOME="$CELL_HOME" INFRA_ROOT="$COPY" bash "$CELL_INSTALL" --verify 2>&1)"
# ⛔ THE VERDICT IS THE `FAIL:` PREFIX, NOT THE PROCESS rc. This fixture is a bare cell home, so `--verify`
# exits 1 for ~180 other missing artefacts whether or not the preamble was seen — an arm asserting
# `rc != 0` here is satisfied by those FAILs and stays green even if `verify_state_docs` downgraded its
# `fail` to `log_line` (measured by a reviewer). The discriminating property is that the state-document line
# is EMITTED AS A FAILURE, which is what makes `--verify`'s own count include it.
if ! grep -q "FAIL: state document: .*LANE-BRIEF-PREAMBLE.md is ABSENT" <<<"$out"; then
  fail "(d) --verify on a cell with no preamble did not report it as a FAILURE (the #4319 signal)"
elif grep -q 'verified 1 shipped state document' <<<"$out"; then
  fail "(d) --verify printed the success line while the preamble was ABSENT — a green line beside a missing mandate"
else
  ok "(d) --verify refuses a cell with no preamble, naming the path"
fi

cp "$SHIPPED_PREAMBLE" "$CELL_DEST/state/LANE-BRIEF-PREAMBLE.md"
# Every declared row, for the same reason arm (c) loops: `--verify` prints ONE aggregate line, so placing
# only the preamble would leave the graph brief ABSENT and the success line correctly suppressed — the arm
# would fail for a fixture reason rather than a product one, and the next reader would "fix" it by
# re-hardcoding a single document.
while IFS= read -r _row; do
  [ -n "$_row" ] || continue
  cp "$COPY/$_row" "$CELL_DEST/state/$(basename "$_row")"
done <<<"$DECLARED"
out="$(env -u HARNESS -u AGENT_INFRA_PATH CELL_HOME="$CELL_HOME" INFRA_ROOT="$COPY" bash "$CELL_INSTALL" --verify 2>&1)"
if ! grep -q "verified $N_DECL shipped state document(s) byte-identical" <<<"$out"; then
  fail "(d) --verify did not certify $N_DECL byte-identical state document(s) (see the output above)"
elif grep -q 'LANE-BRIEF-PREAMBLE' <<<"$out"; then
  fail "(d) --verify mentioned the preamble in a FAIL while it matched the checkout"
else
  ok "(d) --verify certifies every declared state document byte-identical ($N_DECL) and says nothing else about it"
fi

printf 'hand-edited\n' >> "$CELL_DEST/state/LANE-BRIEF-PREAMBLE.md"
out="$(env -u HARNESS -u AGENT_INFRA_PATH CELL_HOME="$CELL_HOME" INFRA_ROOT="$COPY" bash "$CELL_INSTALL" --verify 2>&1)"
if ! grep -q 'FAIL: state document: .*LANE-BRIEF-PREAMBLE.md is NOT the shipped bytes' <<<"$out"; then
  fail "(d) --verify did not report a hand-edited preamble as a FAILURE naming NOT the shipped bytes (see the output above)"
else
  ok "(d) --verify reports a hand-edited preamble as DIFFERS (as a FAILURE), not as absent"
fi

# ===========================================================================
hdr "(f) the declaration's own failure modes, through the REAL cell reader"
# The reader's stated safety property is "it DIES rather than returning empty". That is only a property if
# something drives it: without these arms, deleting the FATAL from `read_state_doc_set` would make every
# cell install a silent no-op with the whole suite still green.
SETUP_COPY="$COPY/pi-bootstrap/setup.sh"
DECL_ORIG="$(cat "$SETUP_COPY")"
restore_decl() { printf '%s\n' "$DECL_ORIG" > "$SETUP_COPY"; }
# (f1) an EMPTY declaration: the Mac path refuses it too (setup.sh's floor), and the cell reader must.
python3 - "$SETUP_COPY" <<'PYF1'
import re, sys
p = sys.argv[1]
s = open(p).read()
s = re.sub(r'^state_doc_srcs_rel="[^"]*"', 'state_doc_srcs_rel=""', s, count=1, flags=re.M | re.S)
open(p, "w").write(s)
PYF1
# VRC is captured for the FAILURE MESSAGE only: on this bare fixture `--verify` exits 1 for ~180 other
# missing artefacts, so the rc cannot discriminate the property under test — the refusal TEXT can.
VRC=0; out="$(env -u HARNESS -u AGENT_INFRA_PATH CELL_HOME="$CELL_HOME" INFRA_ROOT="$COPY" bash "$CELL_INSTALL" --verify 2>&1)" || VRC=$?
if ! grep -q 'state_doc_srcs_rel parsed as EMPTY\|declares NO state document' <<<"$out"; then
  fail "(f) an EMPTY state_doc_srcs_rel did not stop the cell path (rc=$VRC) — the leg would install nothing and certify the cell"
else
  ok "(f) an empty declaration is refused by the cell reader, not silently read as 'nothing to install'"
fi
# (f2) TWO assignments: bash executes the LAST, a first-match reader takes the first — the Mac and the cell
# would install different lists and each would verify clean against its own.
restore_decl
printf 'state_doc_srcs_rel="templates/AGENTS.base.md"\n' >> "$SETUP_COPY"
VRC=0; out="$(env -u HARNESS -u AGENT_INFRA_PATH CELL_HOME="$CELL_HOME" INFRA_ROOT="$COPY" bash "$CELL_INSTALL" --verify 2>&1)" || VRC=$?
if ! grep -q 'declares .state_doc_srcs_rel=. 2 times' <<<"$out"; then
  fail "(f) a DUPLICATED state_doc_srcs_rel did not stop the cell path (rc=$VRC) — the shell and the cell reader would install different lists"
else
  ok "(f) a duplicated declaration is refused, so the Mac and the cell cannot install different lists"
fi
# (f3) two rows sharing a basename: the destination is derived, so they collapse onto one path and BOTH
# would count as installed while a single file exists.
restore_decl
python3 - "$SETUP_COPY" <<'PYF3'
import re
import sys
p = sys.argv[1]
s = open(p).read()
s = re.sub(r'^state_doc_srcs_rel="[^"]*"',
           'state_doc_srcs_rel="templates/LANE-BRIEF-PREAMBLE.md\\ntemplates/../templates/LANE-BRIEF-PREAMBLE.md"',
           s, count=1, flags=re.M | re.S)
open(p, "w").write(s)
PYF3
VRC=0; out="$(env -u HARNESS -u AGENT_INFRA_PATH CELL_HOME="$CELL_HOME" INFRA_ROOT="$COPY" bash "$CELL_INSTALL" --verify 2>&1)" || VRC=$?
if ! grep -q 'share the destination basename' <<<"$out"; then
  fail "(f) two declared rows sharing a basename were accepted (rc=$VRC) — one file would be reported as two installed documents"
else
  ok "(f) two rows sharing a destination basename are refused before anything is written"
fi
restore_decl

# ===========================================================================
echo ""
if [ "$FAILURES" -gt 0 ]; then
  echo "FAILED: $FAILURES problem(s)"
  exit 1
fi
echo "PASSED: the shipped state document is DECLARED, INSTALLED on both paths, and VERIFIED by read-back"
