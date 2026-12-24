#!/usr/bin/env bash
# mac-self-pin.test.sh — regression contract for agent-infra#4865.
#
# The untracked Mac self-pin synced `$O` from origin/main and wrote HARNESS-PIN without refreshing
# `$O/.harness-provenance`, so check-deployed-drift reported every advanced file as UNCOMMITTED EDIT,
# and an installed launchd plist kept a hardcoded commit SHA. This suite drives the SHIPPED
# `mac-self-pin.sh` against a hermetic fixture repo/sandbox HOME and asserts:
#   * the sync writes .harness-provenance for the target commit, and drift is clean (rc 0);
#   * an existing legacy .agent-infra-stamp.json is refreshed; an absent one is not created;
#   * HARNESS-PIN and $O/HARNESS-PIN advance only AFTER a verified deploy (a refused deploy leaves
#     the records at the previous commit);
#   * a stale launchd plist naming a hash-pinned tree is rewritten to the stable resolver, and the
#     pinned resolver resolves to the pinned entrypoint;
#   * a second run is idempotent.
# Hermetic: no network (fetch disabled), no real HOME/launchd/O, no `$O` outside its temp dir.
set -u
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$HERE/../.." && pwd)"
SELF="$HERE/mac-self-pin.sh"
REPO_SLUG="$HERE/repo-slug.sh"
PLIST_HELPER="$HERE/plist-program.sh"
DEPLOY="$HERE/deploy-harness.sh"
PROV="$HERE/harness-provenance.sh"
DRIFT="$HERE/check-deployed-drift.sh"
PIN_EXEC="$HERE/orch-pin-exec.sh"
SUPERVISOR="$ROOT/scripts/cloud-cell-supervisor.sh"
SHARDS="$ROOT/scripts/run-bash-shards.sh"
for f in "$SELF" "$REPO_SLUG" "$PLIST_HELPER" "$DEPLOY" "$PROV" "$DRIFT" "$PIN_EXEC" "$SUPERVISOR" "$SHARDS"; do
  [ -s "$f" ] || { echo "❌ missing $f — this suite grades the shipped files, so it cannot run"; exit 2; }
done
for c in git sha256sum shasum; do
  if [ "$c" = sha256sum ] || [ "$c" = shasum ]; then continue; fi
  command -v "$c" >/dev/null 2>&1 || { echo "❌ $c not found — cannot build the fixture repo"; exit 2; }
done
command -v sha256sum >/dev/null 2>&1 || command -v shasum >/dev/null 2>&1 || { echo "❌ no sha256 tool"; exit 2; }

PASS=0; FAIL=0
ck() { if [ "$2" -eq 0 ]; then printf '  ✅ %s\n' "$1"; PASS=$((PASS+1)); else printf '  ❌ %s\n' "$1"; FAIL=$((FAIL+1)); fi; }
qF() { grep -qF -- "$1" <<<"${2:-}"; }
echo "==> mac-self-pin self-test ($HERE)"

T="$(mktemp -d "${TMPDIR:-/tmp}/mac-self-pin.XXXXXX")"; trap 'rm -rf "$T"' EXIT
G="git -c user.email=t@t -c user.name=t -c commit.gpgsign=false"

R="$T/repo"; H="$R/scripts/orchestrator-harness"; mkdir -p "$H/gh-rest" "$H/gh-limit" "$R/scripts"
cp "$DEPLOY" "$PROV" "$SELF" "$PIN_EXEC" "$REPO_SLUG" "$PLIST_HELPER" "$H/"
cp "$SUPERVISOR" "$R/scripts/"
printf '#!/usr/bin/env bash\necho loop\n' > "$H/orch-loop.sh"
printf '#!/usr/bin/env bash\necho claims v1\n' > "$H/claims.sh"
printf '#!/usr/bin/env bash\necho launchd wrapper\n' > "$H/launchd-controller.sh"
printf '#!/usr/bin/env python3\nprint(1)\n' > "$H/gh-limit.py"
printf '#!/usr/bin/env python3\nprint("cred")\n' > "$H/gh-cred.py"
printf '#!/usr/bin/env bash\necho gh\n' > "$H/gh-rest/gh"
printf '#!/usr/bin/env bash\necho ghlimit\n' > "$H/gh-limit/gh"
chmod +x "$H"/*.sh "$H"/*.py "$H"/gh-rest/gh "$H"/gh-limit/gh
# The fixture forces a stale 0644 orch-pin-exec.sh (the pre-#4966 source mode, when the plist went
# through /bin/bash); the repair path must restore the x bit it now needs as argv[0], so the fixture
# chmod keeps that path exercised rather than masked.
chmod 0644 "$H/orch-pin-exec.sh"
( cd "$R" && $G init -q -b main . && $G add -A && $G commit -q -m base && $G update-ref refs/remotes/origin/main HEAD ) >/dev/null 2>&1
TARGET="$(git -C "$R" rev-parse origin/main)"
SHORT="$(printf '%s' "$TARGET" | cut -c1-12)"

SHOME="$T/home"; O="$T/o"
mkdir -p "$SHOME/Library/LaunchAgents" "$SHOME/.pi/agent/state" "$O"
PLIST="$SHOME/Library/LaunchAgents/com.eldato.orchestrator-loop.plist"
cat > "$PLIST" <<PL
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key>
  <string>com.eldato.orchestrator-loop</string>
  <key>ProgramArguments</key>
  <array>
    <string>/bin/bash</string>
    <string>$SHOME/harness/90029642b4a4/scripts/orchestrator-harness/launchd-controller.sh</string>
  </array>
  <key>EnvironmentVariables</key>
  <dict><key>O</key><string>$O</string><key>HARNESS_PIN_FILE</key><string>$SHOME/.harness-path</string></dict>
</dict>
</plist>
PL
printf '{"version":1,"surface":"laptop","commit":"oldoldoldoldoldoldoldoldoldoldoldoldoldold","payloadSha256":"deadbeefdeadbeef","agentInfraDirty":false,"deployedMatchesSource":false,"relation":"behind"}\n' > "$O/.agent-infra-stamp.json"

run() { # run [O]
  local _o="${1:-$O}"
  OUT="$(env -u CELL_HOME -u HARNESS -u HARNESS_REPO -u HARNESS_REF \
    -u MAC_SELF_PIN_NO_PLIST -u MAC_SELF_PIN_FETCH -u MAC_SELF_PIN_PLIST \
    -u ORCH_ENTRY -u HARNESS_PIN -u HARNESS_PIN_DIR \
    HOME="$SHOME" O="$_o" MAC_SELF_PIN_REPO="$R" \
    HARNESS_PIN_DIR="$SHOME/harness" HARNESS_PIN_FILE="$SHOME/.harness-path" \
    HARNESS_PIN="$SHOME/.pi/agent/state/HARNESS-PIN" \
    MAC_SELF_PIN_PLIST="$PLIST" MAC_SELF_PIN_SUPERVISOR="$R/scripts/cloud-cell-supervisor.sh" \
    MAC_SELF_PIN_CELL_HOME="$SHOME" MAC_SELF_PIN_FETCH=0 \
    bash "$SELF" 2>&1)"; RC=$?
}

echo
echo "── §0 REPO is resolved through repo-slug.sh and refuses by name when unset ──"
OUT="$(env -u CELL_HOME -u HARNESS -u HARNESS_REPO -u HARNESS_REF -u AI_MAIN \
  -u MAC_SELF_PIN_REPO -u REPO -u REPO_CANDIDATES -u OR \
  HOME="$SHOME" O="$O" MAC_SELF_PIN_FETCH=0 MAC_SELF_PIN_NO_PLIST=1 \
  bash "$SELF" 2>&1)"; RC=$?
ck "an unset REPO refuses (non-zero) instead of inventing a path" "$([ "$RC" -ne 0 ] && echo 0 || echo 1)"
ck "…and the refusal names REPO as unset" "$(qF "REPO is unset" "$OUT" && echo 0 || echo 1)"
ck "…and carries no \$HOME/Documents/GitHub/agent-infra fallback" "$(qF 'Documents/GitHub/agent-infra' "$OUT" && echo 1 || echo 0)"
# Ambient REPO (the operator's documented knob via launchd/keys.env) must be honoured when no
# harness-specific override is set — the script must not clobber it to empty.
O3="$T/o-ambient"; P3="$T/pin-ambient"
OUT="$(env -u CELL_HOME -u HARNESS -u HARNESS_REPO -u HARNESS_REF -u AI_MAIN \
  -u MAC_SELF_PIN_REPO -u REPO_CANDIDATES -u OR REPO="$R" \
  HOME="$SHOME" O="$O3" HARNESS_PIN_DIR="$P3/harness" HARNESS_PIN_FILE="$P3/.harness-path" \
  HARNESS_PIN="$P3/HARNESS-PIN" MAC_SELF_PIN_PLIST="$T/no-plist" MAC_SELF_PIN_NO_PLIST=1 \
  MAC_SELF_PIN_FETCH=0 bash "$SELF" 2>&1)"; RC=$?
ck "an ambient REPO is honoured (sync exits 0)" "$([ "$RC" -eq 0 ] && echo 0 || echo 1)"
# A pre-existing non-regular pin record must survive a failed run untouched (no rm -f of a symlink).
printf 'keep-me\n' > "$T/pin-target"; ln -s "$T/pin-target" "$T/pin-link"
OUT="$(env -u CELL_HOME -u HARNESS -u HARNESS_REF -u AI_MAIN -u REPO -u REPO_CANDIDATES \
  HOME="$SHOME" O="$T/o-symlink" MAC_SELF_PIN_REPO="$R" \
  HARNESS_PIN_DIR="$T/pin-sym/harness" HARNESS_PIN_FILE="$T/pin-link" HARNESS_PIN="$T/pin-sym/HARNESS-PIN" \
  MAC_SELF_PIN_PLIST="$T/no-plist" MAC_SELF_PIN_NO_PLIST=1 MAC_SELF_PIN_FETCH=0 \
  bash "$SELF" 2>&1)"; RC=$?
ck "a symlinked HARNESS_PIN_FILE makes the run fail (non-zero)" "$([ "$RC" -ne 0 ] && echo 0 || echo 1)"
ck "…and the symlink is preserved, not deleted by rollback" "$([ -L "$T/pin-link" ] && echo 0 || echo 1)"
ck "…and its target is untouched" "$(qF 'keep-me' "$(cat "$T/pin-target" 2>/dev/null)" && echo 0 || echo 1)"
# A keys.env carrying different HARNESS_PIN_* values must not override the paths this run resolved:
# the materialiser is passed ENV_FILE=/dev/null, so records cannot split.
HKEYS="$T/home-keys"; O4="$T/o-keys"; P4="$T/pin-keys"; mkdir -p "$HKEYS"
printf 'HARNESS_PIN_FILE="%s"\nHARNESS_PIN_DIR="%s"\n' "$HKEYS/alt-path" "$HKEYS/alt-harness" > "$HKEYS/keys.env"
OUT="$(env -u CELL_HOME -u HARNESS -u HARNESS_REF -u AI_MAIN -u REPO -u REPO_CANDIDATES \
  HOME="$HKEYS" O="$O4" MAC_SELF_PIN_REPO="$R" MAC_SELF_PIN_CELL_HOME="$HKEYS" \
  HARNESS_PIN_DIR="$P4/harness" HARNESS_PIN_FILE="$P4/.harness-path" HARNESS_PIN="$P4/HARNESS-PIN" \
  MAC_SELF_PIN_PLIST="$T/no-plist" MAC_SELF_PIN_NO_PLIST=1 MAC_SELF_PIN_FETCH=0 \
  bash "$SELF" 2>&1)"; RC=$?
ck "a keys.env with conflicting pin paths does not split the run (rc 0)" "$([ "$RC" -eq 0 ] && echo 0 || echo 1)"
ck "…and the resolved HARNESS_PIN_FILE is the record written" "$([ -f "$P4/.harness-path" ] && echo 0 || echo 1)"
ck "…and the keys.env override path was NOT touched" "$([ ! -e "$HKEYS/alt-path" ] && echo 0 || echo 1)"
# A HARNESS_REF spelling that names another remote is refused by name, not silently fetched wrong.
OUT="$(env -u CELL_HOME -u HARNESS -u AI_MAIN -u REPO -u REPO_CANDIDATES \
  HOME="$SHOME" O="$T/o-badref" MAC_SELF_PIN_REPO="$R" HARNESS_REF="refs/remotes/upstream/main" \
  HARNESS_PIN_DIR="$T/pin-badref/harness" HARNESS_PIN_FILE="$T/pin-badref/.harness-path" \
  HARNESS_PIN="$T/pin-badref/HARNESS-PIN" MAC_SELF_PIN_PLIST="$T/no-plist" MAC_SELF_PIN_NO_PLIST=1 \
  bash "$SELF" 2>&1)"; RC=$?
ck "a HARNESS_REF naming another remote is refused (non-zero)" "$([ "$RC" -ne 0 ] && echo 0 || echo 1)"
ck "…naming the remote spelling problem" "$(qF "another remote's tracking ref" "$OUT" && echo 0 || echo 1)"
# HOME unset must fail with a named refusal (never an unbound-variable crash) when seams are missing.
OUT="$(env -u HOME -u O -u HARNESS_PIN_DIR -u HARNESS_PIN_FILE -u HARNESS_PIN -u MAC_SELF_PIN_CELL_HOME \
  -u MAC_SELF_PIN_PLIST -u REPO -u REPO_CANDIDATES HOME= MAC_SELF_PIN_REPO="$R" \
  MAC_SELF_PIN_NO_PLIST=1 bash "$SELF" 2>&1)"; RC=$?
ck "HOME unset without path seams refuses (non-zero)" "$([ "$RC" -ne 0 ] && echo 0 || echo 1)"
ck "…with a named HOME/seams refusal, not an unbound-variable crash" \
   "$(if qF "HOME is unset" "$OUT" && ! qF "unbound variable" "$OUT"; then echo 0; else echo 1; fi)"
# HOME unset with EVERY seam set must actually sync (the materialiser receives HOME derived from
# MAC_SELF_PIN_CELL_HOME, so it never dies on an unbound HOME expansion).
O_HU="$T/o-homeunset"; P_HU="$T/pin-homeunset"
mkdir -p "$P_HU" "$T/observe-home"
# Observe the child argument before exec. Bash 3.2 still calls itself "bash" in BASH_ENV.
cat > "$T/observe-home/bash" <<'PROBE'
#!/bin/sh
case "${1-}" in
  */cloud-cell-supervisor.sh|*/deploy-harness.sh) printf '%s\n' "${HOME-unset}" >> "$HOME_PROBE_DIR/${1##*/}" ;;
esac
exec "$REAL_BASH" "$@"
PROBE
chmod +x "$T/observe-home/bash"
OUT="$(env -u HOME -u CELL_HOME -u HARNESS -u HARNESS_REF -u AI_MAIN -u REPO -u REPO_CANDIDATES \
  REAL_BASH="$(command -v bash)" PATH="$T/observe-home:$PATH" HOME_PROBE_DIR="$P_HU" \
  O="$O_HU" MAC_SELF_PIN_REPO="$R" MAC_SELF_PIN_CELL_HOME="$SHOME" \
  HARNESS_PIN_DIR="$P_HU/harness" HARNESS_PIN_FILE="$P_HU/.harness-path" HARNESS_PIN="$P_HU/HARNESS-PIN" \
  MAC_SELF_PIN_NO_PLIST=1 MAC_SELF_PIN_FETCH=0 bash "$SELF" 2>&1)"; RC=$?
ck "HOME unset with every seam set still syncs (rc 0)" "$([ "$RC" -eq 0 ] && echo 0 || echo 1)"
ck "…and writes the target pin record" "$(qF "$TARGET" "$(cat "$P_HU/HARNESS-PIN" 2>/dev/null)" && echo 0 || echo 1)"
for child in cloud-cell-supervisor.sh deploy-harness.sh; do
  ck "$child received the configured cell home" "$([ "$(cat "$P_HU/$child" 2>/dev/null)" = "$SHOME" ] && echo 0 || echo 1)"
done
echo
echo "── §1 one pass syncs \$O, writes provenance, advances HARNESS-PIN, and drift reads clean ──"
run
ck "mac-self-pin exits 0" "$([ "$RC" -eq 0 ] && echo 0 || echo 1)"
ck "it wrote \$O/.harness-provenance" "$([ -s "$O/.harness-provenance" ] && echo 0 || echo 1)"
ck "…naming the target commit" "$(qF "commit=$TARGET" "$(cat "$O/.harness-provenance" 2>/dev/null)" && echo 0 || echo 1)"
ck "provenance source names the stable checkout harness, not the pin worktree" \
   "$(qF "source=$(cd "$R/scripts/orchestrator-harness" && pwd -P)" "$(cat "$O/.harness-provenance" 2>/dev/null)" && echo 0 || echo 1)"
ck "HARNESS-PIN names the target commit" "$([ "$(head -1 "$SHOME/.pi/agent/state/HARNESS-PIN" 2>/dev/null)" = "$TARGET" ] && echo 0 || echo 1)"
ck "\$O/HARNESS-PIN names the target commit too" "$([ "$(head -1 "$O/HARNESS-PIN" 2>/dev/null)" = "$TARGET" ] && echo 0 || echo 1)"
ck "the per-commit pin tree was materialised at \$HARNESS_PIN_DIR/<sha12>" \
   "$([ -f "$SHOME/harness/$SHORT/scripts/orchestrator-harness/orch-loop.sh" ] && echo 0 || echo 1)"
OUT="$(env -u ORCH_ENTRY -u HARNESS_PIN -u HARNESS_PIN_DIR HOME="$SHOME" CELL_HOME="" HARNESS_PIN_FILE="$SHOME/.harness-path" HARNESS_PIN="" HARNESS_PIN_DIR="" bash "$DRIFT" --o "$O" --repo "$R" --ref origin/main --rel scripts/orchestrator-harness --no-fetch 2>&1)"; DRC=$?
ck "check-deployed-drift is CLEAN after the sync (rc=$DRC; the #4865 target)" "$([ "$DRC" -eq 0 ] && echo 0 || echo 1)"
ck "…and reports harness=current" "$(qF "harness=current" "$OUT" && echo 0 || echo 1)"
ck "…and does NOT call the synced files UNCOMMITTED EDIT" "$(qF "UNCOMMITTED EDIT" "$OUT" && echo 1 || echo 0)"

echo
echo "── §2 the legacy .agent-infra-stamp.json is REFRESHED to the same commit/bytes ──"
STAMP_TXT="$(cat "$O/.agent-infra-stamp.json" 2>/dev/null || true)"
ck "stamp commit advanced to the target" "$(qF "\"commit\": \"$TARGET\"" "$STAMP_TXT" && echo 0 || echo 1)"
ck "stamp relation is current" "$(qF '"relation": "current"' "$STAMP_TXT" && echo 0 || echo 1)"
ck "stamp deployedMatchesSource is true" "$(qF '"deployedMatchesSource": true' "$STAMP_TXT" && echo 0 || echo 1)"
LIVE_PAY="$( ( cd "$O" && for f in *.sh; do [ -f "$f" ] || continue; if command -v sha256sum >/dev/null 2>&1; then sha256sum "$f"; else shasum -a 256 "$f"; fi; done ) | { if command -v sha256sum >/dev/null 2>&1; then sha256sum; else shasum -a 256; fi; } | awk '{print $1}' )"
ck "stamp payloadSha256 matches the live \$O/*.sh fold" "$(qF "\"payloadSha256\": \"$LIVE_PAY\"" "$STAMP_TXT" && echo 0 || echo 1)"

echo
echo "── §3 the stale launchd plist is rewritten to the stable resolver ──"
PLIST_TXT="$(cat "$PLIST" 2>/dev/null || true)"
ck "plist ProgramArguments names \$O/orch-pin-exec.sh" "$(qF "<string>$O/orch-pin-exec.sh</string>" "$PLIST_TXT" && echo 0 || echo 1)"
ck "…and carries NO hardcoded 90029642b4a4 pin path" "$(qF "90029642b4a4" "$PLIST_TXT" && echo 1 || echo 0)"
ck "the stable resolver is present and executable" "$([ -x "$O/orch-pin-exec.sh" ] && echo 0 || echo 1)"
RESOLVED="$(env HARNESS_PIN_FILE="$SHOME/.harness-path" /bin/bash "$O/orch-pin-exec.sh" --resolve-only 2>/dev/null)"
ck "…and resolves to the pinned launchd-controller.sh" \
   "$([ "$RESOLVED" = "$SHOME/harness/$SHORT/scripts/orchestrator-harness/launchd-controller.sh" ] && echo 0 || echo 1)"
# A stale plist carrying ORCH_ENTRY in its EnvironmentVariables must be repaired/verified under
# that entry, not the ambient/default one.
cat > "$PLIST" <<PL2
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key>
  <string>com.eldato.orchestrator-loop</string>
  <key>ProgramArguments</key>
  <array>
    <string>/bin/bash</string>
    <string>$SHOME/harness/90029642b4a4/scripts/orchestrator-harness/launchd-controller.sh</string>
  </array>
  <key>EnvironmentVariables</key>
  <dict><key>O</key><string>$O</string><key>HARNESS_PIN_FILE</key><string>$SHOME/.harness-path</string><key>ORCH_ENTRY</key><string>orch-loop.sh</string></dict>
</dict>
</plist>
PL2
run
ck "a stale plist with ORCH_ENTRY in its env is repaired (rc 0)" "$([ "$RC" -eq 0 ] && echo 0 || echo 1)"
ck "…and rewritten to the stable resolver" "$(qF "<string>$O/orch-pin-exec.sh</string>" "$(cat "$PLIST" 2>/dev/null)" && echo 0 || echo 1)"
# A plist whose ORCH_ENTRY names a missing entry must fail repair, not silently pass.
PLIST_SAVE="$(cat "$PLIST")"
sed 's|<string>orch-loop.sh</string>|<string>missing-entry.sh</string>|' "$PLIST" > "$PLIST.tmp" && mv "$PLIST.tmp" "$PLIST"
sed 's|<string>'"$O"'/orch-pin-exec.sh</string>|<string>'"$SHOME"'/harness/90029642b4a4/scripts/orchestrator-harness/launchd-controller.sh</string>|' "$PLIST" > "$PLIST.tmp" && mv "$PLIST.tmp" "$PLIST"
run
ck "a plist ORCH_ENTRY naming a missing entry makes repair fail (non-zero)" "$([ "$RC" -ne 0 ] && echo 0 || echo 1)"
ck "…naming the missing entry path" "$(qF "missing-entry.sh" "$OUT" && echo 0 || echo 1)"
printf '%s\n' "$PLIST_SAVE" > "$PLIST"
# A stale plist whose resolver would read a DIFFERENT pin record must not be rewritten/certified.
PLIST_MISMATCH="$T/plist-mismatch.plist"
cp "$PLIST" "$PLIST_MISMATCH"
sed 's|<string>'"$O"'/orch-pin-exec.sh</string>|<string>'"$SHOME"'/harness/90029642b4a4/scripts/orchestrator-harness/launchd-controller.sh</string>|' "$PLIST_MISMATCH" > "$PLIST_MISMATCH.tmp" && mv "$PLIST_MISMATCH.tmp" "$PLIST_MISMATCH"
sed 's|<string>'"$SHOME"'/.harness-path</string>|<string>'"$SHOME"'/other-harness-path</string>|' "$PLIST_MISMATCH" > "$PLIST_MISMATCH.tmp" && mv "$PLIST_MISMATCH.tmp" "$PLIST_MISMATCH"
PLIST_MISMATCH_BEFORE="$(cat "$PLIST_MISMATCH")"
OUT="$(env -u CELL_HOME -u HARNESS -u HARNESS_REPO -u HARNESS_REF \
  -u MAC_SELF_PIN_NO_PLIST -u MAC_SELF_PIN_FETCH -u MAC_SELF_PIN_PLIST \
  -u ORCH_ENTRY -u HARNESS_PIN -u HARNESS_PIN_DIR \
  HOME="$SHOME" O="$O" MAC_SELF_PIN_REPO="$R" \
  HARNESS_PIN_DIR="$SHOME/harness" HARNESS_PIN_FILE="$SHOME/.harness-path" \
  HARNESS_PIN="$SHOME/.pi/agent/state/HARNESS-PIN" \
  MAC_SELF_PIN_PLIST="$PLIST_MISMATCH" MAC_SELF_PIN_SUPERVISOR="$R/scripts/cloud-cell-supervisor.sh" \
  MAC_SELF_PIN_CELL_HOME="$SHOME" MAC_SELF_PIN_FETCH=0 \
  bash "$SELF" 2>&1)"; RC=$?
ck "a stale plist whose resolver reads a different pin record is refused (non-zero)" "$([ "$RC" -ne 0 ] && echo 0 || echo 1)"
ck "…naming both the plist record and the record this run wrote" \
   "$(if qF "$SHOME/other-harness-path" "$OUT" && qF "$SHOME/.harness-path" "$OUT"; then echo 0; else echo 1; fi)"
ck "…and leaves the plist byte-identical" "$([ "$(cat "$PLIST_MISMATCH")" = "$PLIST_MISMATCH_BEFORE" ] && echo 0 || echo 1)"

echo
echo "── §4 an ABSENT legacy stamp is not invented by a sync ──"
O2="$T/o2"; mkdir -p "$O2"
run "$O2"
ck "second runtime syncs cleanly" "$([ "$RC" -eq 0 ] && echo 0 || echo 1)"
ck "…and no .agent-infra-stamp.json was created where none existed" "$([ -e "$O2/.agent-infra-stamp.json" ] && echo 1 || echo 0)"

echo
echo "── §5 advancing the commit updates provenance + records; a REFUSED sync advances neither ──"
printf '#!/usr/bin/env bash\necho claims v2\n' > "$H/claims.sh"
( cd "$R" && $G add -A && $G commit -q -m advance && $G update-ref refs/remotes/origin/main HEAD ) >/dev/null 2>&1
TARGET2="$(git -C "$R" rev-parse origin/main)"
run
ck "advance sync exits 0" "$([ "$RC" -eq 0 ] && echo 0 || echo 1)"
ck "provenance names the new commit" "$(qF "commit=$TARGET2" "$(cat "$O/.harness-provenance" 2>/dev/null)" && echo 0 || echo 1)"
ck "HARNESS-PIN advanced" "$([ "$(head -1 "$SHOME/.pi/agent/state/HARNESS-PIN")" = "$TARGET2" ] && echo 0 || echo 1)"
ck "legacy stamp advanced" "$(qF "\"commit\": \"$TARGET2\"" "$(cat "$O/.agent-infra-stamp.json" 2>/dev/null)" && echo 0 || echo 1)"
run
ck "a second run at the same commit is idempotent (rc 0)" "$([ "$RC" -eq 0 ] && echo 0 || echo 1)"
OUT="$(env -u ORCH_ENTRY -u HARNESS_PIN -u HARNESS_PIN_DIR HOME="$SHOME" CELL_HOME="" HARNESS_PIN_FILE="$SHOME/.harness-path" HARNESS_PIN="" HARNESS_PIN_DIR="" bash "$DRIFT" --o "$O" --repo "$R" --ref origin/main --rel scripts/orchestrator-harness --no-fetch 2>&1)"; DRC=$?
ck "drift still clean after advance" "$([ "$DRC" -eq 0 ] && echo 0 || echo 1)"

# advance ref again, then make $O carry an unrecorded edit: deploy must refuse, and ALL pin records
# must stay at the LAST VERIFIED commit (no record claims a tree that was not synced — including the
# dir record the materialiser writes before the deploy runs).
printf '#!/usr/bin/env bash\necho claims v3\n' > "$H/claims.sh"
( cd "$R" && $G add -A && $G commit -q -m advance3 && $G update-ref refs/remotes/origin/main HEAD ) >/dev/null 2>&1
TARGET3="$(git -C "$R" rev-parse origin/main)"
PIN_REC_BEFORE="$(head -1 "$SHOME/.harness-path" 2>/dev/null)"
printf '#!/usr/bin/env bash\necho HAND-EDIT\n' > "$O/claims.sh"
run
ck "a sync that would overwrite an unrecorded edit FAILS (non-zero)" "$([ "$RC" -ne 0 ] && echo 0 || echo 1)"
ck "…and HARNESS-PIN stays at the last VERIFIED commit" \
   "$([ "$(head -1 "$SHOME/.pi/agent/state/HARNESS-PIN")" = "$TARGET2" ] && echo 0 || echo 1)"
ck "…and .harness-path is RESTORED to the last VERIFIED pin (no split records)" \
   "$([ "$(head -1 "$SHOME/.harness-path" 2>/dev/null)" = "$PIN_REC_BEFORE" ] && echo 0 || echo 1)"
ck "…and the provenance record still names the last VERIFIED commit" \
   "$(qF "commit=$TARGET2" "$(cat "$O/.harness-provenance")" && echo 0 || echo 1)"

echo
echo "── §5b an unrecorded prior pin sync survives an advanced origin/main ──"
O7="$T/o7"; P7="$T/pin7"
run7() {
  OUT="$(env -u CELL_HOME -u HARNESS -u HARNESS_REF -u AI_MAIN -u REPO -u REPO_CANDIDATES \
    HOME="$SHOME" O="$O7" MAC_SELF_PIN_REPO="$R" \
    HARNESS_PIN_DIR="$P7/harness" HARNESS_PIN_FILE="$P7/.harness-path" HARNESS_PIN="$P7/HARNESS-PIN" \
    MAC_SELF_PIN_PLIST="$T/no-plist" MAC_SELF_PIN_NO_PLIST=1 MAC_SELF_PIN_FETCH=0 \
    MAC_SELF_PIN_CELL_HOME="$SHOME" bash "$SELF" 2>&1)"; RC=$?
}
run7
ck "§5b baseline sync succeeds" "$([ "$RC" -eq 0 ] && echo 0 || echo 1)"
SAVED_PROV="$T/prov-before-advance"; cp "$O7/.harness-provenance" "$SAVED_PROV"
SAVED_PATH="$(cat "$P7/.harness-path")"
SAVED_SHA="$(head -n1 "$P7/HARNESS-PIN" 2>/dev/null || true)"
printf '#!/usr/bin/env bash\necho claims v4\n' > "$H/claims.sh"
( cd "$R" && $G add -A && $G commit -q -m advance4 && $G update-ref refs/remotes/origin/main HEAD ) >/dev/null 2>&1
# A failed rename after deployment must not publish a mixture of old and new pin records.
mkdir -p "$T/fail-mv"
cat > "$T/fail-mv/mv" <<'FAIL_MV'
#!/usr/bin/env bash
if [ "${!#}" = "$FAIL_DEST" ] && [ ! -e "$FAIL_ONCE" ]; then
  : > "$FAIL_ONCE"
  exit 1
fi
exec "$REAL_MV" "$@"
FAIL_MV
chmod +x "$T/fail-mv/mv"
before_path="$(cat "$P7/.harness-path")"
before_sha="$(cat "$P7/HARNESS-PIN")"
before_local="$(cat "$O7/HARNESS-PIN")"
for dest in "$P7/HARNESS-PIN" "$O7/HARNESS-PIN"; do
  fail_once="$T/failed-$(basename "$(dirname "$dest")")"
  REAL_MV="$(command -v mv)" FAIL_DEST="$dest" FAIL_ONCE="$fail_once" PATH="$T/fail-mv:$PATH" run7
  ck "record rename failed at $dest and sync reported it" "$([ -f "$fail_once" ] && [ "$RC" -ne 0 ] && echo 0 || echo 1)"
  ck "failure at $dest leaves the three prior records intact" \
    "$([ "$(cat "$P7/.harness-path")" = "$before_path" ] && [ "$(cat "$P7/HARNESS-PIN")" = "$before_sha" ] && [ "$(cat "$O7/HARNESS-PIN")" = "$before_local" ] && echo 0 || echo 1)"
  # Reset the fixture so a failure in the first case cannot seed the second.
  printf '%s\n' "$before_path" > "$P7/.harness-path"
  printf '%s\n' "$before_sha" > "$P7/HARNESS-PIN"
  printf '%s\n' "$before_local" > "$O7/HARNESS-PIN"
done
run7
ck "§5b sync to the next commit succeeds" "$([ "$RC" -eq 0 ] && echo 0 || echo 1)"
# Simulate the old untracked syncer: $O and HARNESS-PIN advanced to the newer commit while
# .harness-path stayed at the older pin and provenance is stale.
cp "$SAVED_PROV" "$O7/.harness-provenance"
printf '%s\n' "$SAVED_PATH" > "$P7/.harness-path"
printf '#!/usr/bin/env bash\necho claims v5\n' > "$H/claims.sh"
( cd "$R" && $G add -A && $G commit -q -m advance5 && $G update-ref refs/remotes/origin/main HEAD ) >/dev/null 2>&1
TARGET5="$(git -C "$R" rev-parse origin/main)"
run7
ck "§5b mac-self-pin reconciles the prior pin and syncs the new target (rc 0)" "$([ "$RC" -eq 0 ] && echo 0 || echo 1)"
ck "§5b provenance now names the new target" "$(qF "commit=$TARGET5" "$(cat "$O7/.harness-provenance" 2>/dev/null)" && echo 0 || echo 1)"
OUT="$(env -u ORCH_ENTRY -u HARNESS_PIN -u HARNESS_PIN_DIR HOME="$SHOME" CELL_HOME="" HARNESS_PIN_FILE="$P7/.harness-path" HARNESS_PIN="" HARNESS_PIN_DIR="" bash "$DRIFT" --o "$O7" --repo "$R" --ref origin/main --rel scripts/orchestrator-harness --no-fetch 2>&1)"; DRC=$?
ck "§5b drift is clean after the reconciled sync" "$([ "$DRC" -eq 0 ] && echo 0 || echo 1)"
# A DIRTY pin worktree at TARGET must be repaired by the materialiser, never deployed as-is.
PIN7="$(head -n1 "$P7/.harness-path")"
printf '#!/usr/bin/env bash\necho HAND-EDIT-PIN\n' > "$PIN7/claims.sh"
run7
ck "§5c a dirty pin worktree is re-pinned and the run exits 0" "$([ "$RC" -eq 0 ] && echo 0 || echo 1)"
ck "§5c …and its hand edit is NOT deployed into \$O" "$(qF 'HAND-EDIT-PIN' "$(cat "$O7/claims.sh" 2>/dev/null)" && echo 1 || echo 0)"
# Old-sync shape where only $O/HARNESS-PIN carries the synced sha (global HARNESS-PIN and
# .harness-path stale, provenance stale): reconciliation must use $O/HARNESS-PIN.
printf '%s\n' "$SAVED_SHA" > "$P7/HARNESS-PIN"
printf '%s\n' "$SAVED_PATH" > "$P7/.harness-path"
cp "$SAVED_PROV" "$O7/.harness-provenance"
printf '#!/usr/bin/env bash\necho claims v6\n' > "$H/claims.sh"
( cd "$R" && $G add -A && $G commit -q -m advance6 && $G update-ref refs/remotes/origin/main HEAD ) >/dev/null 2>&1
TARGET6="$(git -C "$R" rev-parse origin/main)"
run7
ck "§5c2 old-sync with only \$O/HARNESS-PIN current reconciles and syncs (rc 0)" "$([ "$RC" -eq 0 ] && echo 0 || echo 1)"
ck "§5c2 …provenance names the new target" "$(qF "commit=$TARGET6" "$(cat "$O7/.harness-provenance" 2>/dev/null)" && echo 0 || echo 1)"
# Default fetch path: HARNESS_REF=main with local main stale must fetch the remote tip and pin it.
ORIG8="$T/origin8.git"; R8="$T/local8"; R8W="$T/writer8"
$G clone -q --bare "$R" "$ORIG8" >/dev/null 2>&1
$G clone -q "$ORIG8" "$R8" >/dev/null 2>&1
$G clone -q "$ORIG8" "$R8W" >/dev/null 2>&1
printf '#!/usr/bin/env bash\necho claims remote-advance\n' > "$R8W/scripts/orchestrator-harness/claims.sh"
( cd "$R8W" && $G add -A && $G commit -q -m remote-advance && $G push -q origin main ) >/dev/null 2>&1
REMOTE8="$(git -C "$R8W" rev-parse HEAD)"; LOCAL8="$(git -C "$R8" rev-parse main)"
O8="$T/o8"; P8="$T/pin8"; mkdir -p "$O8"
printf '{"version":1,"surface":"laptop","commit":"old","payloadSha256":"deadbeef"}\n' > "$O8/.agent-infra-stamp.json"
OUT="$(env -u CELL_HOME -u HARNESS -u HARNESS_REF -u AI_MAIN -u REPO -u REPO_CANDIDATES \
  HOME="$SHOME" O="$O8" MAC_SELF_PIN_REPO="$R8" HARNESS_REF="main" \
  HARNESS_PIN_DIR="$P8/harness" HARNESS_PIN_FILE="$P8/.harness-path" HARNESS_PIN="$P8/HARNESS-PIN" \
  MAC_SELF_PIN_PLIST="$T/no-plist" MAC_SELF_PIN_NO_PLIST=1 MAC_SELF_PIN_CELL_HOME="$SHOME" \
  bash "$SELF" 2>&1)"; RC=$?
ck "§5d setup: local main and remote main really differ" "$([ "$LOCAL8" != "$REMOTE8" ] && echo 0 || echo 1)"
ck "§5d HARNESS_REF=main fetches and syncs the remote advance (rc 0)" "$([ "$RC" -eq 0 ] && echo 0 || echo 1)"
ck "§5d …provenance names the fetched remote tip, not stale local main" \
   "$(qF "commit=$REMOTE8" "$(cat "$O8/.harness-provenance" 2>/dev/null)" && echo 0 || echo 1)"
ck "§5d …provenance refCommit names the fetched tip too" \
   "$(qF "refCommit=$REMOTE8" "$(cat "$O8/.harness-provenance" 2>/dev/null)" && echo 0 || echo 1)"
STAMP8="$(cat "$O8/.agent-infra-stamp.json" 2>/dev/null)"
ck "§5d …refreshed stamp record says relation current" "$(qF '"relation": "current"' "$STAMP8" && echo 0 || echo 1)"
ck "§5d …refreshed stamp refCommit is the remote tip" "$(qF "\"refCommit\": \"$REMOTE8\"" "$STAMP8" && echo 0 || echo 1)"

echo

echo "── §5e a failed record install rolls back the records already installed (no split pins) ──"
# Fail ONE destination of `mv` through a PATH shim, so the install of the second record fails AFTER
# the first was installed. Without a rollback that leaves .harness-path naming the new pin while the
# sha records name the previous commit — the exact split the whole write ordering exists to avoid.
O9="$T/o9"; P9="$T/pin9"
REAL_MV="$(command -v mv)"
SHIMMV="$T/shim-mv"; mkdir -p "$SHIMMV"
printf '#!/usr/bin/env bash\nlast=""\nfor a in "$@"; do last="$a"; done\nif [ -n "${FAIL_MV_DEST:-}" ] && [ "$last" = "$FAIL_MV_DEST" ]; then exit 1; fi\nexec %s "$@"\n' "$REAL_MV" > "$SHIMMV/mv"
chmod +x "$SHIMMV/mv"
run9() { # run9 [fail-mv-destination]
  OUT="$(env -u CELL_HOME -u HARNESS -u HARNESS_REF -u AI_MAIN -u REPO -u REPO_CANDIDATES \
    FAIL_MV_DEST="${1:-}" PATH="$SHIMMV:$PATH" \
    HOME="$SHOME" O="$O9" MAC_SELF_PIN_REPO="$R" \
    HARNESS_PIN_DIR="$P9/harness" HARNESS_PIN_FILE="$P9/.harness-path" HARNESS_PIN="$P9/HARNESS-PIN" \
    MAC_SELF_PIN_PLIST="$T/no-plist" MAC_SELF_PIN_NO_PLIST=1 MAC_SELF_PIN_FETCH=0 \
    MAC_SELF_PIN_CELL_HOME="$SHOME" bash "$SELF" 2>&1)"; RC=$?
}
run9
ck "§5e baseline sync succeeds (rc 0)" "$([ "$RC" -eq 0 ] && echo 0 || echo 1)"
P9_OLD_PATH="$(head -n1 "$P9/.harness-path" 2>/dev/null)"
P9_OLD_SHA="$(head -n1 "$P9/HARNESS-PIN" 2>/dev/null)"
printf '#!/usr/bin/env bash\necho claims v7\n' > "$H/claims.sh"
( cd "$R" && $G add -A && $G commit -q -m advance7 && $G update-ref refs/remotes/origin/main HEAD ) >/dev/null 2>&1
run9 "$P9/HARNESS-PIN"
ck "§5e a failed second record install makes the run FAIL (non-zero)" "$([ "$RC" -ne 0 ] && echo 0 || echo 1)"
ck "§5e …and .harness-path is rolled back to the last VERIFIED pin" \
   "$([ "$(head -n1 "$P9/.harness-path" 2>/dev/null)" = "$P9_OLD_PATH" ] && echo 0 || echo 1)"
ck "§5e …and HARNESS-PIN is still the last VERIFIED commit" \
   "$([ "$(head -n1 "$P9/HARNESS-PIN" 2>/dev/null)" = "$P9_OLD_SHA" ] && echo 0 || echo 1)"
ck "§5e …and \$O/HARNESS-PIN is still the last VERIFIED commit" \
   "$([ "$(head -n1 "$O9/HARNESS-PIN" 2>/dev/null)" = "$P9_OLD_SHA" ] && echo 0 || echo 1)"
ck "§5e …and no staged temp file is left behind" \
   "$(if ls "$P9"/.*.tmp.* >/dev/null 2>&1 || ls "$O9"/.*.tmp.* >/dev/null 2>&1; then echo 1; else echo 0; fi)"

echo
echo "── §5f unreadable SHA pin records are refused before any write ──"
if [ "$(id -u)" = "0" ]; then
  echo "  (skipped — running as root, where chmod 000 is still readable)"
else
  O10="$T/o10"; P10="$T/pin10"
  run10() {
    OUT="$(env -u CELL_HOME -u HARNESS -u HARNESS_REF -u AI_MAIN -u REPO -u REPO_CANDIDATES \
      -u ORCH_ENTRY -u HARNESS_PIN -u HARNESS_PIN_DIR \
      HOME="$SHOME" O="$O10" MAC_SELF_PIN_REPO="$R" \
      HARNESS_PIN_DIR="$P10/harness" HARNESS_PIN_FILE="$P10/.harness-path" HARNESS_PIN="$P10/HARNESS-PIN" \
      MAC_SELF_PIN_PLIST="$T/no-plist" MAC_SELF_PIN_NO_PLIST=1 MAC_SELF_PIN_FETCH=0 \
      MAC_SELF_PIN_CELL_HOME="$SHOME" bash "$SELF" 2>&1)"; RC=$?
  }
  run10
  ck "§5f baseline sync succeeds" "$([ "$RC" -eq 0 ] && echo 0 || echo 1)"
  for _target in "$P10/HARNESS-PIN" "$O10/HARNESS-PIN"; do
    _saved="$(cat "$_target")"; _saved_path="$(cat "$P10/.harness-path")"
    chmod 000 "$_target"
    run10
    chmod 644 "$_target"
    ck "§5f unreadable $_target is refused (non-zero)" "$([ "$RC" -ne 0 ] && echo 0 || echo 1)"
    ck "§5f …naming the record as UNREADABLE" "$(qF "UNREADABLE" "$OUT" && echo 0 || echo 1)"
    ck "§5f …and preserving its contents and .harness-path" \
       "$([ "$(cat "$_target")" = "$_saved" ] && [ "$(cat "$P10/.harness-path")" = "$_saved_path" ] && echo 0 || echo 1)"
  done
fi

echo
echo "── §6 this suite is REGISTERED as a shard (the ONE list both CI lanes run) ──"
LIST="$(bash "$SHARDS" --list 2>/dev/null)"
ck "run-bash-shards.sh --list carries this suite" \
   "$(grep -qx 'scripts/orchestrator-harness/mac-self-pin.test.sh' <<<"$LIST" && echo 0 || echo 1)"

echo
printf 'mac-self-pin self-test: %d passed, %d failed\n' "$PASS" "$FAIL"
[ "$FAIL" -eq 0 ] || exit 1
exit 0
