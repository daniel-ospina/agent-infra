#!/usr/bin/env bash
# mac-pin-parity.test.sh — the MAC runs the same pinned harness as the cells, and a divergence is RED.
#
# WHY THIS SUITE EXISTS (agent-infra#2231, mac pin parity)
# ------------------------------------------------------
# MEASURED. The Mac's launchd controller ran `$O/orch-loop.sh` — a COPY of a script the repo carries,
# in a directory that is not a git checkout (`git rev-parse --show-toplevel` there says "not a git
# repository"). Three fixes made on that box in one evening (a bounded `gh` probe, the worklist wiring,
# three cell bring-up traps) existed ONLY in copies of that shape, so any re-deploy would have erased
# them, and nothing on the box could answer "which commit am I running?". The cells never had this
# defect: they exec `<pin root>/<sha12>/scripts/orchestrator-harness/orch-loop.sh`, a detached worktree
# AT THE PINNED COMMIT recorded in `HARNESS-PIN`. The Mac was the one machine with no pin — and it was
# the machine whose divergence was invisible, because it had no such record to read.
#
# ⛔ THIS IS A TEST, NOT A CHECKER. `scripts/orchestrator-harness/check-deployed-drift.sh --surface`
# already answers "does the deployed dir match origin/main", and `scripts/harness-up` composes it. The
# question HERE is different and narrower: is the path the Mac's JOB is configured to exec the path the
# PIN names — and does the installer REFUSE when it is not? That is the pair whose disagreement is
# silent in every direction, so it gets an assertion of its own rather than a paragraph in a README.
#
# THE ARMS
#   A. the rendered job's program is the STABLE RESOLVER in `$O` — a path that never moves — and, run
#      now, it RESOLVES to the pinned tree (agent-infra#3309: the two halves whose disagreement is silent)
#   B. the FIRST pin is materialised by the cells' own materialiser (`apply --force --pin-only`)
#   C. the installer REFUSES, naming both paths, when: the resolved dir is a copy; the pin's sha and
#      the resolved tree disagree; the pin record cannot be read; the pin record cannot be examined;
#      no pin is recorded AND no materialiser exists; a LIVE-ONLY entrypoint the pin does not carry
#   D. the LIVE arm (macOS, when installed plists exist): every installed job whose program is a script
#      the repo carries must run it from the pin's tree. THIS is the arm that turns tonight's drift
#      into a red.
#   E. the home-dir-only fixes are not lost: each named fix's carrier AND its witness test are present
#      in this tree and wired into the ONE shard list (so a revert, or a de-listed suite, reds here)
#   F. portability: nothing here or in the changed scripts reaches for `timeout`/`gtimeout`/`pgrep -c`
#      (absent or incompatible on macOS — the reason the launcher uses perl's alarm and `ps`)
#
# ⛔ MACOS-SAFE BY CONSTRUCTION: no `timeout`/`gtimeout` (bounds are `perl -e 'alarm …'`, and there is
# nothing here that needs a bound at all), no `pgrep -c` (BSD pgrep has no `-c`; process reads use `ps`
# or nothing), no GNU-only `sed -i`/`readlink -f`, no `date -d`. Every arm is hermetic: a fixture git
# repo, a sandbox HOME, and stub binaries — no network, no launchd, no real `$O`.
set -uo pipefail

# ⛔ THE SUITE IS HERMETIC, AND THAT IS ASSERTED, NOT ASSUMED (agent-infra#3762, measured 2026-11-08).
# Every arm below drives the REAL installer against a sandbox `$HOME`, and `install.sh` defaults its
# three record paths FROM `$HOME` (`HARNESS_PIN_DIR`, `HARNESS_PIN_FILE`, `HARNESS_PIN`). An INHERITED
# value therefore silently overrode the sandbox for every arm that does not pass one of its own. Two
# measured consequences, and both were invisible:
#   1. IT WROTE THE OPERATOR'S LIVE `.harness-path`. `pin_write_record` writes `$HARNESS_PIN_FILE`, and
#      that file is what this box's running controller EXECS. Measured: the record was left naming
#      `/tmp/macpin.<rand>/repo/scripts/orchestrator-harness`, a fixture the suite deletes on exit —
#      i.e. one suite run pointed a live controller at a tree that no longer exists.
#   2. THE VERDICT DEPENDED ON THE BOX, not on the tree. Same checkout, same commit: 82 passed / 48
#      failed with the ambient record, and 130 passed / 0 failed with it cleared. The 48 reds were
#      `REFUSED (pin): the resolved harness dir /tmp/macpin… does not exist` — the fixture's own
#      leftovers read back as the operator's pin.
# A suite that can be RED on a correct tree by inheritance is a false FAIL; one that writes the live
# record is worse than that. So the records are cleared HERE, and every arm supplies its own under its
# sandbox `$HOME`. §G below re-reads the real records at exit and reddens if anything here touched them.
_snap_pin_file() { # <path> -> 'absent' | 'nonregular' | cksum output
  if [ ! -e "$1" ] && [ ! -L "$1" ]; then
    printf 'absent'
  elif [ ! -f "$1" ] || [ ! -r "$1" ]; then
    printf 'nonregular'
  else
    cksum <"$1" 2>/dev/null || printf 'nonregular'
  fi
}
HERMETIC_SNAP_PATH="$(_snap_pin_file "$HOME/.harness-path")"
HERMETIC_SNAP_PIN="$(_snap_pin_file "$HOME/.pi/agent/state/HARNESS-PIN")"
unset HARNESS_PIN_FILE HARNESS_PIN_DIR HARNESS_PIN HARNESS_REPO HARNESS_REF \
      HARNESS_MATERIALISER CELL_HOME

# Controlled canary probe (#4827): invoked from §G with all 7 guarded variables exported
# pointing into a disposable poison dir. Runs strictly AFTER the unset above and exits
# before mktemp / §A–§G so it proves the unset guard works even on clean CI shells.
if [ "${MAC_PIN_CANARY_PROBE:-0}" = "1" ]; then
  _c_rc=0
  for _req in MAC_PIN_CANARY_SHOME MAC_PIN_CANARY_STAGE MAC_PIN_CANARY_FX \
              MAC_PIN_CANARY_BIN MAC_PIN_CANARY_O MAC_PIN_CANARY_LABEL; do
    if [ -z "${!_req:-}" ]; then
      printf 'CANARY FAIL: missing %s\n' "$_req" >&2
      exit 1
    fi
  done
  for _cv in HARNESS_PIN_FILE HARNESS_PIN_DIR HARNESS_PIN HARNESS_REPO HARNESS_REF \
             HARNESS_MATERIALISER CELL_HOME; do
    if [ -n "${!_cv+x}" ]; then
      printf 'CANARY FAIL: %s remained set after header unset\n' "$_cv" >&2
      _c_rc=1
    fi
  done
  if ! env -u HARNESS -u HARNESS_ENTRY \
        HOME="$MAC_PIN_CANARY_SHOME" O="$MAC_PIN_CANARY_O" \
        REPO="$MAC_PIN_CANARY_FX" OR="acme/widget" \
        HARNESS_REPO="$MAC_PIN_CANARY_FX" \
        LABEL_OVERRIDE="$MAC_PIN_CANARY_LABEL" \
        ELDATO_ALLOW_NON_DARWIN=1 ELDATO_ALLOW_TEST_HOME=1 \
        LC_SETTLE=1 START_TIMEOUT=2 \
        PATH="$MAC_PIN_CANARY_SHOME/.local/share/pi-node/current/bin:$MAC_PIN_CANARY_BIN:$PATH" \
        "${BASH:-bash}" "$MAC_PIN_CANARY_STAGE/install.sh"; then
    printf 'CANARY FAIL: install.sh exited non-zero under canary sandbox\n' >&2
    _c_rc=1
  fi
  exit "$_c_rc"
fi

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SELF_SCRIPT="$HERE/$(basename "${BASH_SOURCE[0]}")"
REPO_ROOT="$(cd "$HERE/.." && pwd)"
HARNESS="$HERE/orchestrator-harness"
INSTALL="$HARNESS/install.sh"
TEMPLATE="$HARNESS/launchd.plist.template"
PLATFORM="$(uname -s)"
PASS=0; FAIL=0; SKIP=0
ok()   { PASS=$((PASS+1)); printf '  \033[32mPASS\033[0m  %s\n' "$*"; }
bad()  { FAIL=$((FAIL+1)); printf '  \033[31mFAIL\033[0m  %s\n' "$*"; }
skip() { SKIP=$((SKIP+1)); printf '  \033[33mSKIP\033[0m  %s\n' "$*"; }
sec()  { printf '\n-- %s\n' "$*"; }
ck()   { if [ "$1" -eq 0 ]; then ok "$2"; else bad "$2"; fi; }
# `has <haystack> <needle>` as a status, so every assertion reads the same way.
has()  { case "$1" in *"$2"*) return 0 ;; *) return 1 ;; esac; }
need() { [ -e "$1" ] || { bad "missing fixture: $1"; return 1; }; }

T="$(mktemp -d "${TMPDIR:-/tmp}/macpin.XXXXXX")" || { echo "mac-pin-parity: cannot create a temp dir" >&2; exit 2; }
trap 'rm -rf "$T"' EXIT
T_PHYS="$(cd -P "$T" 2>/dev/null && pwd -P || printf '%s' "$T")"
FIXTURE_SHAS_FILE="$T/fixture-shas.txt"
: > "$FIXTURE_SHAS_FILE"
record_fixture_shas() {
  local _r
  for _r in "$@"; do
    [ -d "$_r" ] && git -C "$_r" rev-list --all 2>/dev/null >> "$FIXTURE_SHAS_FILE" || true
  done
}

sec "A. the rendered job's program is STABLE and RESOLVES to the PINNED tree"
# ── fixture: a real git repo carrying a harness, so "is a worktree at a commit" is TRUE for it and
# FALSE for a copy. That difference is the whole point — a copy has no answer to `rev-parse HEAD`.
FX="$T/repo"
mkdir -p "$FX/scripts/orchestrator-harness"
( cd "$FX" || exit 1
  git init -q -b main . >/dev/null 2>&1
  printf '.worktrees/\n' > .gitignore
  printf '#!/bin/bash\necho loop\n' > scripts/orchestrator-harness/orch-loop.sh
  printf '#!/bin/bash\necho claims\n' > scripts/orchestrator-harness/claims.sh
  git add -A >/dev/null 2>&1
  git -c user.email=t@t -c user.name=t commit -qm base >/dev/null 2>&1
  git update-ref refs/remotes/origin/main HEAD
) || { bad "the fixture git repo could not be created (git is required by this suite AND by the installer)"; }
FXH="$FX/scripts/orchestrator-harness"
need "$FXH/orch-loop.sh" || true
FX_SHA="$(git -C "$FX" rev-parse HEAD 2>/dev/null)"
record_fixture_shas "$FX"

# The installer is driven from a STAGE copy, so nothing it does can reach this checkout's neighbours
# and its own `bash -n` sweep sees only what is under test.
STAGE="$T/stage"; mkdir -p "$STAGE"
# ⛔ `merge-reminder.py`, `check-class.py`, `nochk-resolve.py` AND `surface_policy.py` ARE STAGED, NOT STUBBED (main's
# install.sh gates on them; agent-infra#2603, #2719, #4747). The installer parses each with `ast.parse` and DIES
# when one is absent — deliberately unguarded, because a `[ -f ]` guard once let a MISSING file read as
# "parses fine" while the timer/classifier had no script. Without them in the stage, every arm stops at
# that gate instead of at its own assertion (measured: 66 arms red on a tree whose real defect was the
# label seam, reading as `❌ check-class.py is missing or does not parse`); they are shipped companions
# of install.sh (see install.sh's own drift list), so the stage carries the REAL ones rather than a stub
# — a stub would pass the parse gate while proving nothing about the ship set.
# ⛔ AND `orch-pin-exec.sh` IS STAGED FOR A HARDER REASON (agent-infra#3309 review, P1): install.sh SEEDS
# it from the pinned tree and FALLS BACK to `$HERE/orch-pin-exec.sh`, and `$HERE` here is `$STAGE`. A
# stage without it made every install-driven arm die at that `die` ("orch-pin-exec.sh not found in the
# pinned tree … or this checkout"), which is 24 newly-red assertions measured on the head — the shard was
# red on its own suite and nobody ran it. The stage carries the REAL file so the seeded program is the
# one under test.
cp "$INSTALL" "$HARNESS/launchd-cycle.sh" "$TEMPLATE" "$HARNESS/refresh-candidates.sh" \
   "$HARNESS/merge-reminder.py" "$HARNESS/check-class.py" "$HARNESS/nochk-resolve.py" \
   "$HARNESS/surface_policy.py" "$HARNESS/orch-pin-exec.sh" "$HARNESS/plist-program.sh" "$STAGE/" 2>/dev/null
# ⛔ THE STAGE MUST CARRY IT, OR EVERY ARM READS AS A CONTRACT FAILURE (asserted, not assumed): a silent
# `cp` failure would re-create the same 24 reds with a misleading cause.
[ -f "$STAGE/orch-pin-exec.sh" ] || bad "fixture: orch-pin-exec.sh was not staged into $STAGE — the installer cannot seed the stable program and every arm below reads as a contract failure"
BIN="$T/bin"; mkdir -p "$BIN"
# install.sh probes the real binaries (gh/network, tmux, pi, jq) and lints the plist with plutil. ALL of
# them are stubbed IN $BIN: the assertions below are about the RENDERED PROGRAM, not the host's toolchain.
# ⛔ `pi` AND `jq` BELONG IN THIS LOOP, NOT ONLY IN $SHOME (the arms' Linux-CI red, 2026-10-24). `RUN()`
# prepends $SHOME/…/pi-node/current/bin, but most arms invoke the installer directly with
# `PATH="$BIN:$PATH"`, so a `pi` that existed ONLY under $SHOME left those arms reading the HOST's
# toolchain: green on a dev Mac (where `pi` is on the ambient PATH), and ~20 arms RED on the runner with
# `✓ gh ❌ pi not on PATH` — install.sh's hard-dependency probe (tmux gh pi jq) died before the arm's own
# assertion could run. jq is in that same probe (#1962) and is used by install.sh ONLY to test presence,
# so a no-op stub is faithful. Stub the DEPENDENCY; never the host.
for b in gh tmux plutil pi jq; do printf '#!/bin/sh\nexit 0\n' > "$BIN/$b"; chmod +x "$BIN/$b"; done
SHOME="$T/home"; mkdir -p "$SHOME/Library/LaunchAgents" "$SHOME/.local/share/pi-node/current/bin"
printf '#!/bin/bash\nexit 0\n' > "$SHOME/.local/share/pi-node/current/bin/pi"
chmod +x "$SHOME/.local/share/pi-node/current/bin/pi"
# ⛔ THE SANDBOX LABEL IS PART OF THE CONTRACT, NOT A DETAIL OF THE FIXTURE (agent-infra#1996).
# launchd resolves a label in the USER DOMAIN and IGNORES `$HOME`, so a plist rendered under this
# throwaway home with the PRODUCTION label still addresses the live controller — and
# `ELDATO_ALLOW_TEST_HOME=1` (which this suite must set so launchd-cycle.sh's #446 guard permits a
# sandbox run) says nothing about WHICH job is addressed. `install.sh`'s `label_guard` therefore
# REFUSES a production label outside the real `$HOME`, and its refusal names the seam: `LABEL_OVERRIDE`.
# That refusal is CORRECT (it is the only thing standing between a hermetic fixture and the live job a
# `-w` verb addresses by name), so the suite sets the documented seam instead of asking install.sh to
# make an exception for tests — exactly as `selftest.sh` and `install-launchd-durability.test.sh` do.
# ⛔ EVERY plist path below is DERIVED from `$LABEL` through `plist_at`: the installer addresses
# `<label>.plist`, so a fixture that kept the production filename would be a plist nothing reads and the
# arm would pass on a file the installer never looked at.
LABEL="com.eldato.orchestrator-loop-test"
export LABEL_OVERRIDE="$LABEL"
plist_at() { printf '%s/Library/LaunchAgents/%s.plist' "$1" "$LABEL"; }
PLIST="$(plist_at "$SHOME")"
O="$T/o"; mkdir -p "$O"

RUN() { # <extra-env…> -- <install.sh args…>
  env HOME="$SHOME" O="$O" REPO="$FX" OR="acme/widget" HARNESS_REPO="$FX" \
      ELDATO_ALLOW_NON_DARWIN=1 ELDATO_ALLOW_TEST_HOME=1 LC_SETTLE=1 START_TIMEOUT=2 \
      PATH="$SHOME/.local/share/pi-node/current/bin:$BIN:$PATH" \
      "$@" 2>&1
}

# ⛔ AND THE SEAM MUST NOT HAVE WEAKENED THE GUARD — the arm that keeps every other arm honest. The SAME
# sandbox `$HOME` with the production label and NO override must still be REFUSED; otherwise
# `LABEL_OVERRIDE` here would be indistinguishable from having deleted the guard, and this suite would
# be green on a box where a "sandbox" install writes into the live LaunchAgents (and a `-w` verb
# disables the controller it names). This is the refusal `label_guard` exists for; it is asserted, not
# assumed, so a future lane cannot buy green by relaxing install.sh instead of setting the seam.
SHOME_L="$T/home-label"; mkdir -p "$SHOME_L/Library/LaunchAgents"
out="$(env -u LABEL_OVERRIDE HOME="$SHOME_L" O="$T/o-label" REPO="$FX" OR="acme/widget" HARNESS_REPO="$FX" \
        ELDATO_ALLOW_NON_DARWIN=1 ELDATO_ALLOW_TEST_HOME=1 \
        PATH="$BIN:$PATH" bash "$STAGE/install.sh" 2>&1)"; rc=$?
ck "$([ "$rc" -ne 0 ] && echo 0 || echo 1)" "a PRODUCTION label under the sandbox \$HOME is still REFUSED (rc=$rc)"
ck "$(has "$out" "LABEL_OVERRIDE" && echo 0 || echo 1)" "…and the refusal names the seam this suite uses (not a silent pass)"
ck "$([ ! -f "$(plist_at "$SHOME_L")" ] && [ ! -f "$SHOME_L/Library/LaunchAgents/com.eldato.orchestrator-loop.plist" ] && echo 0 || echo 1)" \
   "…and NEITHER a production nor a test plist was written by the refused run"
# The same parser `install.sh` uses to read the program back out of its own render. Duplicated on
# purpose: a suite that re-implemented the check with a DIFFERENT parse would pass while the shipped
# assertion was broken, and the shipped one is the thing that must fire.
# ⛔ THE SUITE'S COPY OF THE SHIPPED RULE, AND IT MUST BE THE SAME RULE (review finding): `install.sh`
# flattens the file, matches each `<string>` ELEMENT, and takes the FIRST token that is not a flag and not
# an interpreter. A copy that took the LAST `<string>` would keep passing while the shipped parser
# regressed — the witness would vouch for a rule the installer no longer implements.
plist_program() { # <plist>
  local flat args
  [ -f "$1" ] || return 0
  flat="$(tr '\n' ' ' < "$1" 2>/dev/null || true)"
  args="$(printf '%s' "$flat" | sed -n 's:.*<key>ProgramArguments</key>[[:space:]]*<array>\(.*\)</array>.*:\1:p')"
  printf '%s' "$args" | awk '
    { s = $0
      while (match(s, /<string>[^<]*<\/string>/)) {
        v = substr(s, RSTART + 8, RLENGTH - 17)
        print v
        s = substr(s, RSTART + RLENGTH)
      } }' \
    | awk '!(/^-/) && !/(^|\/)(ba|z|k)?sh$/ && !/\/env$/ { print; exit }'
}
# The program the STABLE RESOLVER would exec RIGHT NOW — the stub's OWN `--resolve-only`, run the way
# launchd runs it (from that arm's HOME, with the pin record the installer wrote there). ⛔ THIS IS THE
# ASSERTION THAT MATTERS: it is the behaviour the job gets, read out of the artifact launchd parses, not
# out of the installer's variables.
# ⛔ AND IT DROPS STDERR, WHERE THE PROBES IT REPLACED CAPTURED IT (`2>&1`) — deliberately, and it is
# NOT cosmetic: a resolver that dies prints to stderr, and with stderr folded in the capture is a
# NON-EMPTY string that a `has <resolved> <empty-record>` assertion would accept. Dropping it makes
# "the resolver said nothing" mean nothing, so the arm fails closed; the A1 arm below then asserts the
# resolution on both halves (non-empty record AND non-empty resolved).
#
# ⛔ AND IT CLEARS `ORCH_ENTRY`, BECAUSE THIS BATCH RENDERS THAT VARIABLE INTO THE PLIST (#3243 review
# cycle-2, F3). The helper is carried from `3dca11e81` (a commit this branch's merge with `main` dropped;
# its inline predecessors passed only `HARNESS_PIN_FILE`), and the difference is not cosmetic: an
# `ORCH_ENTRY` exported in the OPERATOR'S shell was inherited by the resolver and answered for it — a
# suite whose verdict depends on the caller's environment is not a test, and the P8 arm (a pin that
# CARRIES launchd-controller.sh) is exactly where it shows: `ORCH_ENTRY=orch-loop.sh` in the shell makes
# an inline probe report orch-loop.sh and the arm goes RED on a correct install. launchd supplies
# `ORCH_ENTRY` from the plist, so the empty value here reproduces "the plist did not override the
# entrypoint".
stub_prog() { # <stub path> <home with the pin dir record> — the entrypoint the stub resolves to NOW
  [ -f "$1" ] || return 0
  env HOME="$2" HARNESS_PIN_FILE="$2/.harness-path" ORCH_ENTRY="" \
      /bin/bash "$1" --resolve-only 2>/dev/null
}

# A1 — the FIRST pin, materialised by the cells' own materialiser.
out="$(RUN HARNESS_MATERIALISER="$REPO_ROOT/scripts/cloud-cell-supervisor.sh" bash "$STAGE/install.sh")"
rc=$?
ck "$([ "$rc" -eq 0 ] && echo 0 || echo 1)" "install.sh pins and renders on a box with NO pin record (rc=$rc; out=$(printf %s "$out" | tail -2 | tr "\n" " "))"
[ -f "$PLIST" ] && ok "the plist was rendered" || bad "no plist was rendered"
PIN_DIR_REC="$(head -1 "$SHOME/.harness-path" 2>/dev/null)"
PIN_SHA_REC="$(head -1 "$SHOME/.pi/agent/state/HARNESS-PIN" 2>/dev/null)"
ck "$(has "$PIN_DIR_REC" "/harness/" && echo 0 || echo 1)" "the dir record names a per-commit worktree under the pin root ($PIN_DIR_REC)"
ck "$([ "$PIN_SHA_REC" = "$FX_SHA" ] && echo 0 || echo 1)" "the sha record names the pinned commit ($PIN_SHA_REC)"
ck "$(git -C "$PIN_DIR_REC" rev-parse --git-dir >/dev/null 2>&1 && echo 0 || echo 1)" "the pinned dir IS a git worktree (a copy would fail here)"
PROG="$(plist_program "$PLIST")"
# ⛔ THE CONTRACT INVERTED IN #3309 AND THIS ARM ENCODES THE NEW ONE: the rendered program is the STABLE
# RESOLVER in `$O`, NOT the pin path. (Before: "the job's program IS the pinned tree".) Both halves are
# asserted, because either alone passes on a broken pair — a plist naming the pin is the #3309 defect,
# and a resolver that does not resolve is a job that exits 127 on every tick while `launchctl list`
# still says `loaded`.
ck "$([ "$PROG" = "$O/orch-pin-exec.sh" ] && echo 0 || echo 1)" \
   "the job's program is the STABLE RESOLVER \$O/orch-pin-exec.sh ($PROG)"
case "$PROG" in
  "$PIN_DIR_REC"/*|"$HOME"/harness/*)
    bad "the job's program is INSIDE the pin tree ($PROG) — a hash-named snapshot the pin GC deletes on the next advance: this IS the #3309 defect" ;;
  *) ok "…and it is OUTSIDE the pin tree, so it survives a pin advance (the path never moves)" ;;
esac
# ⛔ THE POSITIVE FORM OF THE SAME RULE, which is what a reviewer needs: what the job will ACTUALLY run
# (the resolver's own answer, not the installer's bookkeeping) must be a path with a commit identity.
RESOLVED="$(stub_prog "$PROG" "$SHOME")"
# ⛔ AN EMPTY NEEDLE MATCHES EVERY HAYSTACK, SO AN EMPTY `PIN_DIR_REC` MADE THIS ARM PASS ON ANY
# NON-EMPTY `RESOLVED` (batch review cycle-6, P2). `has "$X" ""` is `case "$X" in *""*)` → status 0, so
# a box where the installer never wrote the dir record — the very state this arm exists to catch —
# certified "it resolves to the pinned tree". Both halves are now asserted explicitly, and the needle
# is required to be non-empty: an arm that answers its own question from the ABSENCE of a datum is a
# false PASS, whichever direction it fails.
ck "$([ -n "$PIN_DIR_REC" ] && [ -n "$RESOLVED" ] && has "$RESOLVED" "$PIN_DIR_REC" && echo 0 || echo 1)" \
   "…and run now it RESOLVES to the pinned tree (record='${PIN_DIR_REC}', resolved='${RESOLVED}')"
if [ -n "$RESOLVED" ] && git -C "$(dirname "$RESOLVED")" rev-parse --verify --quiet 'HEAD^{commit}' >/dev/null 2>&1; then
  ok "the RESOLVED program lives in a directory with a commit identity (re-pin can be checked against it)"
else
  bad "the resolved program's directory has no commit identity — the job would run code nothing can name ($RESOLVED)"
fi
# The pin records ride in the daemon's ENVIRONMENT too, or `harness-refresh.sh` (which runs INSIDE the
# controller's cycle) cannot compare this box to the ref, and the spawn lines lose the harness token.
for k in HARNESS_PIN_FILE HARNESS_PIN_DIR HARNESS_REPO; do
  case "$(cat "$PLIST" 2>/dev/null)" in
    *"<key>$k</key>"*) ok "the plist exports $k to the daemon" ;;
    *) bad "the plist does NOT export $k — the controller's own refresh cannot see the pin" ;;
  esac
done

# A2 — an EXPLICIT checkout (the documented first-pin route) mends the records instead of materialising.
SHOME2="$T/home2"; mkdir -p "$SHOME2/Library/LaunchAgents"
out="$(env HOME="$SHOME2" O="$T/o2" REPO="$FX" OR="acme/widget" HARNESS="$FXH" \
        ELDATO_ALLOW_NON_DARWIN=1 ELDATO_ALLOW_TEST_HOME=1 \
        PATH="$SHOME2/.local/share/pi-node/current/bin:$BIN:$PATH" bash "$STAGE/install.sh" 2>&1)"
rc=$?
ck "$([ "$rc" -eq 0 ] && echo 0 || echo 1)" "an explicit HARNESS=<checkout harness> installs (rc=$rc; out=$(printf %s "$out" | tail -2 | tr "\n" " "))"
P2="$(plist_at "$SHOME2")"
ck "$([ "$(plist_program "$P2" 2>/dev/null)" = "$T/o2/orch-pin-exec.sh" ] && echo 0 || echo 1)" \
   "…and the rendered program is the STABLE RESOLVER, not the checkout's orch-loop.sh"
ck "$([ "$(stub_prog "$T/o2/orch-pin-exec.sh" "$SHOME2")" = "$FXH/orch-loop.sh" ] && echo 0 || echo 1)" \
   "…and that resolver run now resolves to that checkout's orch-loop.sh ($(stub_prog "$T/o2/orch-pin-exec.sh" "$SHOME2"))"
ck "$([ -f "$SHOME2/.harness-path" ] && [ -f "$SHOME2/.pi/agent/state/HARNESS-PIN" ] && echo 0 || echo 1)" \
   "…and it MENDED both pin records, so the next reader resolves the same tree"

sec "B. the installer REFUSES (and names both paths) when the pin and the job disagree"
# B1 — a COPY is not a pin. This is the exact shape of `~/orchestrator` and `~/.cache/orc`.
COPY="$T/copy-harness"; mkdir -p "$COPY"; cp "$FXH"/*.sh "$COPY/"
out="$(RUN HARNESS="$COPY" bash "$STAGE/install.sh")"; rc=$?
ck "$([ "$rc" -eq 78 ] && echo 0 || echo 1)" "a COPY as the harness is REFUSED with rc=78 (got $rc)"
ck "$(has "$out" "NOT a git worktree" && echo 0 || echo 1)" "…the refusal says it is not a git worktree"
ck "$(has "$out" "$COPY" && echo 0 || echo 1)" "…and names the copy's path"

# B2 — the pin names one commit, the resolved dir is another. #2216's shape: a re-pin nobody reads.
OTHER="$T/other"; git -C "$FX" worktree add --detach "$OTHER" "$FX_SHA" >/dev/null 2>&1
# A REAL second commit, so the record names a commit that IS in the repo but is NOT the tree resolved
# below — the only way to reach the DISAGREE arm. A junk sha would refuse one step earlier (it cannot be
# resolved at all), and a suite that accepted either message would not be testing this arm.
printf 'second\n' > "$FX/scripts/orchestrator-harness/claims.sh"
git -C "$FX" -c user.email=t@t -c user.name=t commit -qam second >/dev/null 2>&1
FX_SHA2="$(git -C "$FX" rev-parse HEAD 2>/dev/null)"
record_fixture_shas "$FX"
SHOME3="$T/home3"; mkdir -p "$SHOME3/Library/LaunchAgents" "$SHOME3/.pi/agent/state"
printf '%s\n' "$FX_SHA2" > "$SHOME3/.pi/agent/state/HARNESS-PIN"
out="$(env HOME="$SHOME3" O="$T/o3" REPO="$FX" OR="acme/widget" HARNESS="$OTHER/scripts/orchestrator-harness" \
        ELDATO_ALLOW_NON_DARWIN=1 ELDATO_ALLOW_TEST_HOME=1 \
        PATH="$BIN:$PATH" bash "$STAGE/install.sh" 2>&1)"; rc=$?
ck "$([ "$rc" -eq 78 ] && echo 0 || echo 1)" "a pin sha that is NOT the resolved tree's commit is REFUSED (rc=$rc; out=$(printf %s "$out" | tail -2 | tr "\n" " "))"
ck "$(has "$out" "DISAGREE" && echo 0 || echo 1)" "…the refusal says the pin and the tree disagree"

# B3 — the pin record exists but cannot be READ: unknown is never a pass.
SHOME4="$T/home4"; mkdir -p "$SHOME4/Library/LaunchAgents" "$SHOME4/.pi/agent/state"
printf '%s\n' "$FX_SHA" > "$SHOME4/.pi/agent/state/HARNESS-PIN"; chmod 000 "$SHOME4/.pi/agent/state/HARNESS-PIN"
out="$(env HOME="$SHOME4" O="$T/o4" REPO="$FX" OR="acme/widget" HARNESS="$FXH" \
        ELDATO_ALLOW_NON_DARWIN=1 ELDATO_ALLOW_TEST_HOME=1 \
        PATH="$BIN:$PATH" bash "$STAGE/install.sh" 2>&1)"; rc=$?
if [ "$(id -u)" -eq 0 ]; then
  skip "an unreadable pin record is untestable as root (root reads a mode-000 file)"
else
  ck "$([ "$rc" -eq 78 ] && echo 0 || echo 1)" "an UNREADABLE pin sha record is REFUSED (rc=$rc; out=$(printf %s "$out" | tail -2 | tr "\n" " "))"
  ck "$(has "$out" "cannot be READ" && echo 0 || echo 1)" "…and the refusal distinguishes unreadable from absent"
fi
chmod 644 "$SHOME4/.pi/agent/state/HARNESS-PIN" 2>/dev/null

# B4 — the record is behind an unsearchable ancestor: unexaminable, not absent.
SHOME5="$T/home5"; mkdir -p "$SHOME5/Library/LaunchAgents" "$SHOME5/priv/state"
printf '%s\n' "$FX_SHA" > "$SHOME5/priv/state/HARNESS-PIN"
chmod 000 "$SHOME5/priv"
out="$(env HOME="$SHOME5" O="$T/o5" REPO="$FX" OR="acme/widget" HARNESS="$FXH" \
        HARNESS_PIN="$SHOME5/priv/state/HARNESS-PIN" \
        ELDATO_ALLOW_NON_DARWIN=1 ELDATO_ALLOW_TEST_HOME=1 \
        PATH="$BIN:$PATH" bash "$STAGE/install.sh" 2>&1)"; rc=$?
if [ "$(id -u)" -eq 0 ]; then
  skip "an unexaminable pin record is untestable as root"
else
  ck "$([ "$rc" -eq 78 ] && echo 0 || echo 1)" "a pin record behind an unsearchable ancestor is REFUSED (rc=$rc; out=$(printf %s "$out" | tail -2 | tr "\n" " "))"
  ck "$(has "$out" "cannot be EXAMINED" && echo 0 || echo 1)" "…and says it cannot be examined (never 'absent')"
fi
chmod 755 "$SHOME5/priv" 2>/dev/null

# B5 — no pin, no materialiser: refuse rather than copy. The forbidding case is the whole design.
SHOME6="$T/home6"; mkdir -p "$SHOME6/Library/LaunchAgents"
out="$(env HOME="$SHOME6" O="$T/o6" REPO="$FX" OR="acme/widget" HARNESS_REPO="$FX" \
        HARNESS_MATERIALISER="$T/does-not-exist" \
        ELDATO_ALLOW_NON_DARWIN=1 ELDATO_ALLOW_TEST_HOME=1 \
        PATH="$BIN:$PATH" bash "$STAGE/install.sh" 2>&1)"; rc=$?
ck "$([ "$rc" -eq 78 ] && echo 0 || echo 1)" "no pin + no materialiser is REFUSED (rc=$rc; out=$(printf %s "$out" | tail -2 | tr "\n" " "))"
ck "$(has "$out" "will not fall back to copying" && echo 0 || echo 1)" "…and says it will not fall back to copying"

# A3 — THE FIRST PIN ON A CHECKOUT THAT *IS* THE REF (review P1) — AND WHY IT MUST NOT BE RECORDED AS THE
# PIN (review N1). The materialiser answers `unchanged` and writes NO record when its resolved tree is
# already at the ref, and the installer used to refuse with "reported success but … is empty" — so the
# fresher the checkout, the more certain the refusal. The fix must NOT simply adopt that tree: on this
# fleet every clone lives under `~/Documents/GitHub`, which macOS TCC protects from a launchd-born bash,
# so a job whose program is the checkout cannot open it (a silent KeepAlive crash-loop) while every
# install-time check — run as the installing user — passes. The pin is therefore materialised INTO the
# TCC-safe pin root: `$HARNESS` is named as the per-commit child, which forces the `changed` branch.
FX3="$T/repo3"; mkdir -p "$FX3/scripts/orchestrator-harness"
( cd "$FX3" || exit 1
  git init -q -b main . >/dev/null 2>&1
  printf '.worktrees/\n' > .gitignore
  printf '#!/bin/bash\necho loop\n' > scripts/orchestrator-harness/orch-loop.sh
  printf '#!/bin/bash\necho claims\n' > scripts/orchestrator-harness/claims.sh
  cp "$REPO_ROOT/scripts/cloud-cell-supervisor.sh" "$REPO_ROOT/scripts/repo-slug.sh" scripts/ 2>/dev/null
  git add -A >/dev/null 2>&1
  git -c user.email=t@t -c user.name=t commit -qm base >/dev/null 2>&1
  git update-ref refs/remotes/origin/main HEAD
) >/dev/null 2>&1
FX3H="$FX3/scripts/orchestrator-harness"
FX3_SHA="$(git -C "$FX3" rev-parse HEAD 2>/dev/null)"
record_fixture_shas "$FX3"
SHOME3P="$T/home-a3"; mkdir -p "$SHOME3P/Library/LaunchAgents"
O3P="$T/o-a3"; mkdir -p "$O3P"
out="$(env HOME="$SHOME3P" O="$O3P" REPO="$FX3" OR="acme/widget" HARNESS_REPO="$FX3" \
        ELDATO_ALLOW_NON_DARWIN=1 ELDATO_ALLOW_TEST_HOME=1 LC_SETTLE=1 START_TIMEOUT=2 \
        PATH="$SHOME3P/.local/share/pi-node/current/bin:$BIN:$PATH" \
        bash "$STAGE/install.sh" 2>&1)"; rc=$?
ck "$([ "$rc" -eq 0 ] && echo 0 || echo 1)" "a FIRST pin on a checkout that IS the ref installs (rc=$rc; out=$(printf %s "$out" | tail -2 | tr "\n" " "))"
PIN_DIR_A3="$(head -1 "$SHOME3P/.harness-path" 2>/dev/null)"
ck "$(has "$PIN_DIR_A3" "$SHOME3P/harness/" && echo 0 || echo 1)" \
   "…and the dir record names a per-commit tree under the PIN ROOT ($PIN_DIR_A3)"
ck "$([ "$(git -C "$PIN_DIR_A3" rev-parse HEAD 2>/dev/null)" = "$FX3_SHA" ] && echo 0 || echo 1)" \
   "…at the ref commit"
ck "$([ "$PIN_DIR_A3" != "$FX3H" ] && echo 0 || echo 1)" \
   "…and NOT the operator's checkout (a TCC-protected tree a launchd job cannot read)"
ck "$([ "$(head -1 "$SHOME3P/.pi/agent/state/HARNESS-PIN" 2>/dev/null)" = "$FX3_SHA" ] && echo 0 || echo 1)" \
   "…and the sha record names that commit"
P3P="$(plist_at "$SHOME3P")"
ck "$([ "$(plist_program "$P3P" 2>/dev/null)" = "$O3P/orch-pin-exec.sh" ] && echo 0 || echo 1)" \
   "…and the job execs the STABLE RESOLVER (\$O3P/orch-pin-exec.sh), not the moving pin path"
ck "$([ "$(stub_prog "$O3P/orch-pin-exec.sh" "$SHOME3P")" = "$PIN_DIR_A3/orch-loop.sh" ] && echo 0 || echo 1)" \
   "…and that resolver execs THAT tree ($PIN_DIR_A3/orch-loop.sh)"
# The launcher's verdict on the SAME two records: it must not call the box BROKEN.
# ⛔ `HARNESS_REPO` IS PART OF THE FIXTURE, NOT DECORATION. `harness-up` resolves the repo whose object
# DB the pin commit is read in from `HARNESS_REPO`, then this machine's config file, then ITS OWN
# checkout — so without it these arms silently ask the INSTALLER'S checkout (whose object DB does not
# contain a `git init`'d fixture commit) and the pin row reads `UNRESOLVABLE`, reding every arm here on
# a tree that is correct. Measured: 100 passed / 3 failed on this suite before this line, with
# `pin: UNRESOLVABLE — the commit … is not an object in the harness repo <checkout>`.
hs_out="$(CELL_HOME="$SHOME3P" HOME="$SHOME3P" O="$O3P" REPO="$FX3" HARNESS_REPO="$FX3" HARNESS_PIN_DIR="$SHOME3P/harness" \
          HARNESS_PIN_FILE="$SHOME3P/.harness-path" HARNESS="$PIN_DIR_A3" \
          bash "$REPO_ROOT/scripts/harness-up" status 2>&1)"; hs_rc=$?
ck "$(has "$hs_out" "NOT MATERIALISED" && echo 1 || echo 0)" "harness-up does NOT report the installed pin NOT MATERIALISED"
ck "$(has "$hs_out" "pin: OK" && echo 0 || echo 1)" "…and its pin row reads OK (rc=$hs_rc; other rows are fixture-incomplete)"
# ⛔ AND THE TCC HAZARD IS NOW UNREACHABLE ON THE DEFAULT ROUTE: with the pin root in place the operator's
# checkout is never what launchd is told to exec.
ck "$(has "$out" "MAIN WORKTREE" && echo 1 || echo 0)" "…and the install does not warn about a mutable checkout pin (none was recorded)"

# A3b — an EXPLICIT HARNESS (the documented 'pin a deliberate checkout' route) still records THAT tree, and
# the install says out loud that it is a mutable main worktree (review K5/N2): the weakened claim is
# disclosed where the operator acts on it.
SHOME3Q="$T/home-a3b"; mkdir -p "$SHOME3Q/Library/LaunchAgents"
out="$(env HOME="$SHOME3Q" O="$T/o-a3b" REPO="$FX3" OR="acme/widget" HARNESS="$FX3H" \
        ELDATO_ALLOW_NON_DARWIN=1 ELDATO_ALLOW_TEST_HOME=1 \
        PATH="$BIN:$PATH" bash "$STAGE/install.sh" 2>&1)"; rc=$?
ck "$([ "$rc" -eq 0 ] && echo 0 || echo 1)" "an EXPLICIT HARNESS installs (rc=$rc; out=$(printf %s "$out" | tail -2 | tr "\n" " "))"
ck "$([ "$(head -1 "$SHOME3Q/.harness-path" 2>/dev/null)" = "$FX3H" ] && echo 0 || echo 1)" \
   "…and records exactly the tree the operator named"
ck "$(has "$out" "MAIN WORKTREE" && echo 0 || echo 1)" "…and DISCLOSES that the pin names a mutable main worktree"
ck "$(has "$out" "rm -f" && has "$out" ".harness-path" && echo 0 || echo 1)" \
   "…with the STEP that clears it (remove the dir record), not a re-run that re-reads it"
# ⛔ AND THE REMEDY MUST WORK (review M2): run 1 recorded the checkout, so a bare re-run re-reads that
# record; the printed step is what reaches the materialise path. Verified by EXECUTING it.
out2="$(env HOME="$SHOME3Q" O="$T/o-a3b" REPO="$FX3" OR="acme/widget" \
        ELDATO_ALLOW_NON_DARWIN=1 ELDATO_ALLOW_TEST_HOME=1 \
        PATH="$BIN:$PATH" bash "$STAGE/install.sh" 2>&1)"; rc2=$?
ck "$([ "$rc2" -eq 0 ] && [ "$(head -1 "$SHOME3Q/.harness-path" 2>/dev/null)" = "$FX3H" ] && echo 0 || echo 1)" \
   "…and a BARE re-run records the same checkout (which is why the step is named, not just 're-run')"
# (The printed step's EFFECT — a bare re-run after the record is removed reaching the materialise path —
# is what arm A3 already asserts end to end on a clean HOME; re-driving it here as well would only re-test
# A3 through a box whose records A3b has already touched.)

# A4 — K4's mend: a sha record with NO dir record that the materialiser SUPERSEDES must be MENDED, not
# refused DISAGREE (the false block this change removes). Deleting only the dir record is the ordinary
# state install.sh itself describes (harness-refresh writes sha then dir; an interrupted first install).
SHOME4P="$T/home-a4"; mkdir -p "$SHOME4P/Library/LaunchAgents" "$SHOME4P/.pi/agent/state"
_prog4() { env HOME="$SHOME4P" O="$T/o-a4" REPO="$FX3" OR="acme/widget" HARNESS_REPO="$FX3" \
             ELDATO_ALLOW_NON_DARWIN=1 ELDATO_ALLOW_TEST_HOME=1 LC_SETTLE=1 START_TIMEOUT=2 \
             PATH="$SHOME4P/.local/share/pi-node/current/bin:$BIN:$PATH" bash "$STAGE/install.sh" 2>&1; }
out="$(_prog4)"; rc=$?
S4_OLD="$(head -1 "$SHOME4P/.pi/agent/state/HARNESS-PIN" 2>/dev/null)"
ck "$([ "$rc" -eq 0 ] && [ -n "$S4_OLD" ] && echo 0 || echo 1)" "A4 setup: the first pin records a sha ($S4_OLD)"
# Advance the ref by one commit, then drop ONLY the dir record.
( cd "$FX3" || exit 1
  printf 'advance\n' >> scripts/orchestrator-harness/claims.sh
  git -c user.email=t@t -c user.name=t commit -qam advance >/dev/null 2>&1
  git update-ref refs/remotes/origin/main HEAD ) >/dev/null 2>&1
S4_NEW="$(git -C "$FX3" rev-parse HEAD 2>/dev/null)"
record_fixture_shas "$FX3"
rm -f "$SHOME4P/.harness-path"
out="$(_prog4)"; rc=$?
ck "$([ "$rc" -eq 0 ] && echo 0 || echo 1)" "A4: a superseded sha + no dir record INSTALLS (rc=$rc, was a post-materialise DISAGREE; out=$(printf %s "$out" | tail -2 | tr "\n" " "))"
ck "$([ "$(head -1 "$SHOME4P/.pi/agent/state/HARNESS-PIN" 2>/dev/null)" = "$S4_NEW" ] && echo 0 || echo 1)" \
   "…and the sha record was MENDED to the commit the materialiser pinned"
ck "$(has "$out" "MENDED after the materialise" && echo 0 || echo 1)" "…and the mend is SAID, not silent"

# A4b — the P3 relaxation at the LAUNCHER (review M4): a dir record that names a worktree at the pinned
# commit OUTSIDE the pin root is OK; the same tree with a sha record naming another commit is MISMATCH.
SHOME4Q="$T/home-a4b"; mkdir -p "$SHOME4Q/Library/LaunchAgents" "$SHOME4Q/.pi/agent/state"
printf '%s\n' "$S4_NEW" > "$SHOME4Q/.pi/agent/state/HARNESS-PIN"
# ⛔ `HARNESS_REPO="$FX3"` for the reason A3's `hs_out` names: without it the launcher resolves the pin
# in its own checkout and both arms below red with `pin: UNRESOLVABLE` (measured).
_hs4() { CELL_HOME="$SHOME4Q" HOME="$SHOME4Q" O="$T/o-a4b" REPO="$FX3" HARNESS_REPO="$FX3" HARNESS_PIN_DIR="$SHOME4Q/harness" \
           HARNESS_PIN_FILE="$T/a4-path" HARNESS="$1" bash "$REPO_ROOT/scripts/harness-up" status 2>&1; }
printf '%s\n' "$FX3H" > "$T/a4-path"
ck "$(has "$(_hs4 "$FX3H")" "pin: OK" && echo 0 || echo 1)" "a worktree at the pinned commit OUTSIDE the pin root reads pin: OK"
printf '%s\n' "$S4_OLD" > "$SHOME4Q/.pi/agent/state/HARNESS-PIN"
mkdir -p "$SHOME4Q/harness"
ck "$(has "$(_hs4 "$FX3H")" "NOT MATERIALISED" && echo 0 || echo 1)" "…and the same tree with a sha record naming another commit is NOT MATERIALISED (a refusal, not OK)"
printf '%s\n' "$S4_NEW" > "$SHOME4Q/.pi/agent/state/HARNESS-PIN"

# A3c — THE `unchanged` + NO-DIR-RECORD STATE MUST NOT RECORD THE CHECKOUT (review F1). Run 1 pins into the
# pin root; then ONLY the dir record is deleted (the state install.sh itself calls ordinary), and the
# operator's checkout is made DIRTY. Re-running must still record the PIN-ROOT tree — never the checkout
# (a TCC-unreadable tree a launchd job cannot open, and carrying bytes no commit describes).
SHOME3R="$T/home-a3c"; mkdir -p "$SHOME3R/Library/LaunchAgents"
_prog3r() { env HOME="$SHOME3R" O="$T/o-a3c" REPO="$FX3" OR="acme/widget" HARNESS_REPO="$FX3" \
              ELDATO_ALLOW_NON_DARWIN=1 ELDATO_ALLOW_TEST_HOME=1 LC_SETTLE=1 START_TIMEOUT=2 \
              PATH="$SHOME3R/.local/share/pi-node/current/bin:$BIN:$PATH" bash "$STAGE/install.sh" 2>&1; }
out="$(_prog3r)"; rc=$?
ck "$([ "$rc" -eq 0 ] && echo 0 || echo 1)" "A3c run 1: the shipped route pins into the pin root (rc=$rc)"
PIN_DIR_3R="$(head -1 "$SHOME3R/.harness-path" 2>/dev/null)"
rm -f "$SHOME3R/.harness-path"
printf '# hand edit\n' >> "$FX3/scripts/orchestrator-harness/orch-loop.sh"     # the checkout is now DIRTY
out="$(_prog3r)"; rc=$?
ck "$([ "$rc" -eq 0 ] && echo 0 || echo 1)" "A3c run 2: a missing dir record still installs (rc=$rc; out=$(printf %s "$out" | tail -2 | tr "\n" " "))"
ck "$([ "$(head -1 "$SHOME3R/.harness-path" 2>/dev/null)" = "$PIN_DIR_3R" ] && echo 0 || echo 1)" \
   "…and records the PIN-ROOT tree, not the (now dirty) checkout"
ck "$([ "$(head -1 "$SHOME3R/.harness-path" 2>/dev/null)" != "$FX3H" ] && echo 0 || echo 1)" \
   "…NEVER the operator's checkout"
# ⛔ NO `git checkout` HERE, DELIBERATELY. The fleet's own worktree-discard guard reads every
# `git … checkout -- <path>` an agent's script contains and FAILS CLOSED when the repo it discards from is
# a shell variable (`$FX3` is one) — so this single line made the whole suite UN-RUNNABLE through the
# agent tooling (`⛔ Working-tree discard blocked … the invocation's effective repo could not be
# resolved`), and a suite nobody can run rots. The fixture file is restored by writing the bytes it was
# COMMITTED with, which is exactly what the checkout did — and it says so, so the next reader does not
# "helpfully" put the verb back.
printf '#!/bin/bash\necho loop\n' > "$FX3/scripts/orchestrator-harness/orch-loop.sh"

# B6 — THE HOME-DIR-ONLY ENTRYPOINT. A box that is LIVE on `launchd-controller.sh` (the tmux/Full-Disk-
# Access wrapper that exists in NO commit — PR #2020 lifts it) must not be silently moved onto the
# pin's `orch-loop.sh`: that would drop the wrapper and every candidate would be refused with
# "could not build claim commit" (docs/ops/fleet-harness-baseline.md §3.1). Refuse, name it.
SHOME7="$T/home7"; mkdir -p "$SHOME7/Library/LaunchAgents"; O7="$T/o7"; mkdir -p "$O7"
printf '#!/bin/bash\necho wrapper\n' > "$O7/launchd-controller.sh"
# ⛔ THE EVIDENCE IS THE INSTALLED JOB, NOT A FILE IN `$O`. `$O` is the worker seed, so a leftover copy
# there is NOT proof that anything runs it — a box whose plist already names the pin's `orch-loop.sh`
# must NOT be blocked by it (review finding, P1: the first form of this refusal was a permanent false
# block on exactly that box). So the arm writes the plist the box is actually running.
P7="$(plist_at "$SHOME7")"
cat > "$P7" <<PLIST7
<?xml version="1.0" encoding="UTF-8"?>
<plist version="1.0"><dict>
  <key>Label</key><string>com.eldato.orchestrator-loop-test</string>
  <key>ProgramArguments</key>
  <array>
    <string>/bin/bash</string>
    <string>$O7/launchd-controller.sh</string>
  </array>
</dict></plist>
PLIST7
out="$(env HOME="$SHOME7" O="$O7" REPO="$FX" OR="acme/widget" HARNESS="$FXH" \
        ELDATO_ALLOW_NON_DARWIN=1 ELDATO_ALLOW_TEST_HOME=1 \
        PATH="$BIN:$PATH" bash "$STAGE/install.sh" 2>&1)"; rc=$?
ck "$([ "$rc" -eq 78 ] && echo 0 || echo 1)" "a LIVE-ONLY entrypoint the pin does not carry is REFUSED (rc=$rc; out=$(printf %s "$out" | tail -2 | tr "\n" " "))"
ck "$(has "$out" "LIVE-ONLY entrypoint" && echo 0 || echo 1)" "…and the refusal names the class"
ck "$(has "$out" "$O7/launchd-controller.sh" && echo 0 || echo 1)" "…and names the installed program that would have been lost"
# The false-block companion: the SAME leftover `$O/launchd-controller.sh`, but the installed job already
# runs the pin's `orch-loop.sh` — nothing is lost, so nothing may be refused.
SHOME9="$T/home9"; mkdir -p "$SHOME9/Library/LaunchAgents"
P9="$(plist_at "$SHOME9")"
cat > "$P9" <<PLIST9
<?xml version="1.0" encoding="UTF-8"?>
<plist version="1.0"><dict>
  <key>Label</key><string>com.eldato.orchestrator-loop-test</string>
  <key>ProgramArguments</key>
  <array>
    <string>/bin/bash</string>
    <string>$FXH/orch-loop.sh</string>
  </array>
</dict></plist>
PLIST9
out="$(env HOME="$SHOME9" O="$O7" REPO="$FX" OR="acme/widget" HARNESS="$FXH" \
        ELDATO_ALLOW_NON_DARWIN=1 ELDATO_ALLOW_TEST_HOME=1 \
        PATH="$BIN:$PATH" bash "$STAGE/install.sh" 2>&1)"; rc=$?
ck "$([ "$rc" -eq 0 ] && echo 0 || echo 1)" "a leftover \$O entrypoint does NOT block a box whose installed job already runs the pin (rc=$rc; out=$(printf %s "$out" | tail -2 | tr "\n" " "))"
# …and once the pin CARRIES an entrypoint, that entrypoint is what the job runs (so #2020's landing is
# effective without a second change here).
FXH2="$T/repo2/scripts/orchestrator-harness"
mkdir -p "$FXH2"
( cd "$T/repo2" && git init -q -b main . >/dev/null 2>&1 && printf '.worktrees/\n' > .gitignore \
  && cp "$FXH"/*.sh "$FXH2/" && printf '#!/bin/bash\necho wrapper\n' > "$FXH2/launchd-controller.sh" \
  && git add -A >/dev/null 2>&1 && git -c user.email=t@t -c user.name=t commit -qm base >/dev/null 2>&1 \
  && git update-ref refs/remotes/origin/main HEAD ) >/dev/null 2>&1
record_fixture_shas "$T/repo2"
SHOME8="$T/home8"; mkdir -p "$SHOME8/Library/LaunchAgents"
out="$(env HOME="$SHOME8" O="$O7" REPO="$T/repo2" OR="acme/widget" HARNESS="$FXH2" \
        ELDATO_ALLOW_NON_DARWIN=1 ELDATO_ALLOW_TEST_HOME=1 \
        PATH="$BIN:$PATH" bash "$STAGE/install.sh" 2>&1)"; rc=$?
P8="$(plist_at "$SHOME8")"
ck "$([ "$rc" -eq 0 ] && echo 0 || echo 1)" "a pin that CARRIES the entrypoint installs (rc=$rc; out=$(printf %s "$out" | tail -2 | tr "\n" " "))"
ck "$([ "$(plist_program "$P8" 2>/dev/null)" = "$O7/orch-pin-exec.sh" ] && echo 0 || echo 1)" \
   "…and the job runs the STABLE RESOLVER, not \$O's copy of the entrypoint"
ck "$([ "$(stub_prog "$O7/orch-pin-exec.sh" "$SHOME8")" = "$FXH2/launchd-controller.sh" ] && echo 0 || echo 1)" \
   "…and the resolver picks the PINNED entrypoint (launchd-controller.sh), so the pin's preference is what a tick gets"
# ⛔ ONE PROGRAM LINE, AND IT NAMES THE PROGRAM THE JOB WILL EXEC (review P5). The installer used to print
# `harness pinned … the job will exec <pin>/orch-loop.sh` BEFORE `HARNESS_ENTRY` was chosen, so a pin
# carrying the entrypoint printed two contradictory programs; and the documented recovery `pkill` still
# matched `$O/orch-loop.sh`, which after this change is not the daemon's argv.
_prog_lines="$(printf '%s\n' "$out" | grep -c 'job will exec\|^  ✓ program:' || true)"
ck "$([ "${_prog_lines:-0}" -eq 1 ] && echo 0 || echo 1)" "exactly ONE program line is printed (got $_prog_lines)"
ck "$(has "$out" "job will exec" && echo 1 || echo 0)" "…and it no longer names a program before the entrypoint is chosen"
ck "$(has "$out" "program: $FXH2/launchd-controller.sh" && echo 0 || echo 1)" "…and the named program is the PINNED entrypoint"
ck "$(has "$out" "pkill -f \"[b]ash $FXH2/launchd-controller.sh\"" && echo 0 || echo 1)" \
   "…and the recovery pkill pattern is the program the daemon actually has"

# B6b — A JOB THAT DECLARES ITS PROGRAM WITH THE `Program` KEY (review P2, fail-open). launchd accepts
# that spelling; the parser read only ProgramArguments, so the job parsed as EMPTY and the gate read
# "nothing is running" — silently dropping the very wrapper it exists to protect.
SHOME7b="$T/home7b"; mkdir -p "$SHOME7b/Library/LaunchAgents"
P7b="$(plist_at "$SHOME7b")"
cat > "$P7b" <<PLIST7B
<?xml version="1.0" encoding="UTF-8"?>
<plist version="1.0"><dict>
  <key>Label</key><string>com.eldato.orchestrator-loop-test</string>
  <key>Program</key>
  <string>$O7/launchd-controller.sh</string>
</dict></plist>
PLIST7B
out="$(env HOME="$SHOME7b" O="$O7" REPO="$FX" OR="acme/widget" HARNESS="$FXH" \
        ELDATO_ALLOW_NON_DARWIN=1 ELDATO_ALLOW_TEST_HOME=1 \
        PATH="$BIN:$PATH" bash "$STAGE/install.sh" 2>&1)"; rc=$?
ck "$([ "$rc" -eq 78 ] && echo 0 || echo 1)" "a \`Program\`-key job running the live-only entrypoint is REFUSED (rc=$rc; out=$(printf %s "$out" | tail -2 | tr "\n" " "))"
ck "$(has "$out" "LIVE-ONLY entrypoint" && echo 0 || echo 1)" "…and names the class (the Program key is READ, not skipped)"
# …and a plist whose program cannot be parsed at all is CANNOT-VERIFY, never "nothing to lose".
SHOME7c="$T/home7c"; mkdir -p "$SHOME7c/Library/LaunchAgents"
P7c="$(plist_at "$SHOME7c")"
printf 'binary-plist-junk' > "$P7c"
out="$(env HOME="$SHOME7c" O="$T/o7c" REPO="$FX" OR="acme/widget" HARNESS="$FXH" \
        ELDATO_ALLOW_NON_DARWIN=1 ELDATO_ALLOW_TEST_HOME=1 \
        PATH="$BIN:$PATH" bash "$STAGE/install.sh" 2>&1)"; rc=$?
ck "$([ "$rc" -eq 78 ] && echo 0 || echo 1)" "an INSTALLED job whose program cannot be parsed is REFUSED (cannot-verify), not read as 'nothing running' (rc=$rc; out=$(printf %s "$out" | tail -2 | tr "\n" " "))"
ck "$(has "$out" "cannot be READ" && echo 0 || echo 1)" "…and the refusal says the program could not be read"

# B6d — A JOB THAT PASSES AN ARGUMENT (review P2/P3). The program is the first non-interpreter token,
# not the LAST <string>: taking the last read `status` as the program, concluded "no live-only
# entrypoint", and OVERWROTE the wrapper. And a token beginning with `-` made `basename` abort the whole
# installer with its own stderr and no refusal at all.
for _arg in status --keep; do
  SHOME7e="$T/home7e$(printf '%s' "$_arg" | tr -d '-')"; mkdir -p "$SHOME7e/Library/LaunchAgents"
  P7e="$(plist_at "$SHOME7e")"
  cat > "$P7e" <<PLIST7E
<?xml version="1.0" encoding="UTF-8"?>
<plist version="1.0"><dict>
  <key>Label</key><string>com.eldato.orchestrator-loop-test</string>
  <key>ProgramArguments</key>
  <array>
    <string>/bin/bash</string>
    <string>$O7/launchd-controller.sh</string>
    <string>$_arg</string>
  </array>
</dict></plist>
PLIST7E
  out="$(env HOME="$SHOME7e" O="$O7" REPO="$FX" OR="acme/widget" HARNESS="$FXH" \
          ELDATO_ALLOW_NON_DARWIN=1 ELDATO_ALLOW_TEST_HOME=1 \
          PATH="$BIN:$PATH" bash "$STAGE/install.sh" 2>&1)"; rc=$?
  ck "$([ "$rc" -eq 78 ] && echo 0 || echo 1)" "a job running the live-only entrypoint WITH the argument '$_arg' is REFUSED (rc=$rc; out=$(printf %s "$out" | tail -2 | tr "\n" " "))"
  ck "$(has "$out" "LIVE-ONLY entrypoint" && echo 0 || echo 1)" "…and the refusal names the class (the program is the script, not '$_arg')"
done

# B6f — LAYOUT AND WHITESPACE (review finding, P1): the program parser must read a ONE-LINE plist (what a
# hand-edited install looks like) and a program path containing a SPACE. Both were lost by the earlier
# parsers — the gate failed OPEN on a one-line `Program` key and the post-render assertion refused a
# correct render.
SHOME7g="$T/home7g"; mkdir -p "$SHOME7g/Library/LaunchAgents"
P7g="$(plist_at "$SHOME7g")"
printf '%s' "<?xml version=\"1.0\"?><plist version=\"1.0\"><dict><key>Label</key><string>com.eldato.orchestrator-loop-test</string><key>Program</key><string>$O7/launchd-controller.sh</string></dict></plist>" > "$P7g"
out="$(env HOME="$SHOME7g" O="$O7" REPO="$FX" OR="acme/widget" HARNESS="$FXH" \
        ELDATO_ALLOW_NON_DARWIN=1 ELDATO_ALLOW_TEST_HOME=1 \
        PATH="$BIN:$PATH" bash "$STAGE/install.sh" 2>&1)"; rc=$?
ck "$([ "$rc" -eq 78 ] && echo 0 || echo 1)" "a ONE-LINE \`Program\` plist is still read (rc=$rc, the gate does not fail open)"
ck "$(has "$out" "LIVE-ONLY entrypoint" && echo 0 || echo 1)" "…and the live-only entrypoint is named"
# A pin whose path contains a SPACE: the rendered program must survive the post-render assertion.
FXSP="$T/pin dir"; mkdir -p "$FXSP"; cp -r "$FX"/. "$FXSP"/ 2>/dev/null
record_fixture_shas "$FXSP"
SHOME7h="$T/home7h"; mkdir -p "$SHOME7h/Library/LaunchAgents"
out="$(env HOME="$SHOME7h" O="$T/o7h" REPO="$FXSP" OR="acme/widget" HARNESS_REPO="$FXSP" \
        HARNESS="$FXSP/scripts/orchestrator-harness" \
        ELDATO_ALLOW_NON_DARWIN=1 ELDATO_ALLOW_TEST_HOME=1 LC_SETTLE=1 START_TIMEOUT=2 \
        PATH="$SHOME7h/.local/share/pi-node/current/bin:$BIN:$PATH" \
        bash "$STAGE/install.sh" 2>&1)"; rc=$?
ck "$([ "$rc" -eq 0 ] && echo 0 || echo 1)" "a pin path containing a SPACE installs (rc=$rc, the post-render assertion accepts the correct program)"
ck "$([ "$(plist_program "$(plist_at "$SHOME7h")" 2>/dev/null)" = "$T/o7h/orch-pin-exec.sh" ] && echo 0 || echo 1)" \
   "…and the rendered program is the stable resolver at its space-free path"
# ⛔ THE SPACE HAZARD MOVED, IT DID NOT DISAPPEAR: the spaced path is now what the RESOLVER must print and
# exec, so a quoting regression here is a 127 every tick. Asserted on the resolver's own output.
ck "$(has "$(stub_prog "$T/o7h/orch-pin-exec.sh" "$SHOME7h")" "$FXSP/scripts/orchestrator-harness/orch-loop.sh" && echo 0 || echo 1)" \
   "…and the resolver returns the SPACED pin path intact ($(stub_prog "$T/o7h/orch-pin-exec.sh" "$SHOME7h"))"

# B6c — `set -e` HAZARDS IN THE RECORD CAPTURES (review P4). A pin RECORD that is a directory used to
# abort the installer with `head`'s status and NO message; the block promises a named rc=78 refusal.
SHOME7d="$T/home7d"; mkdir -p "$SHOME7d/Library/LaunchAgents" "$SHOME7d/.pi/agent/state/HARNESS-PIN"
out="$(env HOME="$SHOME7d" O="$T/o7d" REPO="$FX" OR="acme/widget" HARNESS="$FXH" \
        ELDATO_ALLOW_NON_DARWIN=1 ELDATO_ALLOW_TEST_HOME=1 \
        PATH="$BIN:$PATH" bash "$STAGE/install.sh" 2>&1)"; rc=$?
ck "$([ "$rc" -eq 78 ] && echo 0 || echo 1)" "a pin sha record that is a DIRECTORY is refused by NAME (rc=$rc, not a silent exit 1)"
ck "$(has "$out" "REFUSED (pin)" && echo 0 || echo 1)" "…and the refusal is the installer's own, with a message"

# B7 — THE POST-RENDER BACKSTOP. `install.sh` parses the program back OUT of the file it just rendered and
# refuses when it is not `<pin>/<entry>`. Nothing else exercises that refusal: every other fixture renders
# the CURRENT template, whose token already agrees with the pin — so a stale/deviant template (a staging
# copy from an older checkout, the exact "which copy you run decides the effect" hazard in
# docs/ops/fleet-harness-baseline.md §3.1) would sail through with the suite green (review finding, P2).
# The mutation below IS that deviant template — and it is the OLD contract (`__HARNESS__/__ENTRY__`, the
# pin path) rather than `__O__`: #3309's whole subject is that the pin path is what must never be
# rendered, so the backstop is proved against the shape that actually recurred.
STAGE_OLD="$T/stage-old"; mkdir -p "$STAGE_OLD"
cp "$STAGE/install.sh" "$STAGE/launchd-cycle.sh" "$STAGE/refresh-candidates.sh" "$STAGE/merge-reminder.py" \
   "$STAGE/check-class.py" "$STAGE/nochk-resolve.py" "$STAGE/surface_policy.py" "$STAGE/orch-pin-exec.sh" \
   "$STAGE/plist-program.sh" "$STAGE_OLD/" 2>/dev/null
sed 's|<string>__PROGRAM__</string>|<string>__HARNESS__/__ENTRY__</string>|' "$TEMPLATE" > "$STAGE_OLD/launchd.plist.template"
# ⛔ AND THE MUTATION IS ASSERTED, or a template whose token was renamed makes this arm refuse for the
# WRONG reason (`__PROGRAM__` rendered literally) and still look green.
ck "$(has "$(cat "$STAGE_OLD/launchd.plist.template")" '<string>__HARNESS__/__ENTRY__</string>' && echo 0 || echo 1)" \
   "fixture: the deviant template renders the OLD pin-path contract"
SHOME10="$T/home10"; mkdir -p "$SHOME10/Library/LaunchAgents"
out="$(env HOME="$SHOME10" O="$T/o10" REPO="$FX" OR="acme/widget" HARNESS_REPO="$FX" HARNESS="$FXH" \
        ELDATO_ALLOW_NON_DARWIN=1 ELDATO_ALLOW_TEST_HOME=1 \
        PATH="$BIN:$PATH" bash "$STAGE_OLD/install.sh" 2>&1)"; rc=$?
ck "$([ "$rc" -ne 0 ] && echo 0 || echo 1)" "a template that renders the OLD pin path as the program is REFUSED (rc=$rc; out=$(printf %s "$out" | tail -2 | tr "\n" " "))"
ck "$(has "$out" "the plist and the pin disagree" && echo 0 || echo 1)" "…and the refusal says the plist and the pin disagree"
ck "$(has "$out" "$FXH/orch-loop.sh" && echo 0 || echo 1)" "…and names the pin path the deviant template would have installed"
ck "$(has "$out" "$T/o10/orch-pin-exec.sh" && echo 0 || echo 1)" "…and names the STABLE program it refuses in favour of"
ck "$([ ! -f "$(plist_at "$SHOME10")" ] && echo 0 || echo 1)" \
   "…and NOTHING was installed (the refusal is atomic: the previous plist is untouched)"

# B6e — a `HARNESS-PIN` that is a DIRECTORY is NOT an absent pin (review finding, pre-existing fail-open in
# the function this PR changes): `-e` is true for a directory and `head -1 <dir>` yields nothing, which
# `hu_verify_pin` read as "ABSENT, the first start records it" (rc=0).
SHOME7f="$T/home7f"; mkdir -p "$SHOME7f/Library/LaunchAgents" "$SHOME7f/.pi/agent/state/HARNESS-PIN"
_hs="$(CELL_HOME="$SHOME7f" HOME="$SHOME7f" O="$T/o7f" REPO="$FX" HARNESS_PIN_DIR="$SHOME7f/harness" HARNESS="$FXH" \
       bash "$REPO_ROOT/scripts/harness-up" status 2>&1)"
ck "$(has "$_hs" "ABSENT" && echo 1 || echo 0)" "a directory-shaped HARNESS-PIN is NOT read as an absent pin"
ck "$(has "$_hs" "NOT A REGULAR FILE" && echo 0 || echo 1)" "…it is named for what it is"

sec "B8. the #3309 contract is PROVED BY RUNNING the installer, not by reading its source"
# ⛔ WHY THIS SECTION EXISTS (agent-infra#3309 review, P2 finding 6). The durability suite asserted #3309
# by grepping install.sh's TEXT for three strings — and those three greps pass on code that carries the
# silent-abort defect, the false re-run diagnosis and the trailing-slash-fail-open, because all three are
# about BEHAVIOUR under conditions the grep never creates. So each finding gets an arm here that runs the
# shipped installer and reads the outcome. Every arm is hermetic ($STAGE + stubs + a sandbox $HOME).

# B8a — THE PIN PREDATES THIS COMMIT: it carries no `orch-pin-exec.sh`, and the installer must still
# install (seeding from its own checkout). This is the documented fallback, and it is also the condition
# under which the re-run below becomes the wrong-refusal hazard.
SHOME_8A="$T/home-8a"; mkdir -p "$SHOME_8A/Library/LaunchAgents"
O_8A="$T/o-8a"; mkdir -p "$O_8A"
[ -f "$FXH/orch-pin-exec.sh" ] && bad "fixture: the pin must NOT carry orch-pin-exec.sh for this arm" \
  || ok "fixture: the pin carries NO orch-pin-exec.sh (the state every pin predating #3309 is in)"
out="$(env HOME="$SHOME_8A" O="$O_8A" REPO="$FX" OR="acme/widget" HARNESS="$FXH" \
        ELDATO_ALLOW_NON_DARWIN=1 ELDATO_ALLOW_TEST_HOME=1 LC_SETTLE=1 START_TIMEOUT=2 \
        PATH="$SHOME_8A/.local/share/pi-node/current/bin:$BIN:$PATH" \
        bash "$STAGE/install.sh" 2>&1)"; rc=$?
ck "$([ "$rc" -eq 0 ] && echo 0 || echo 1)" "a pin that does NOT carry orch-pin-exec.sh still installs, seeded from this checkout (rc=$rc; out=$(printf %s "$out" | tail -2 | tr "\n" " "))"
ck "$([ -x "$O_8A/orch-pin-exec.sh" ] && echo 0 || echo 1)" "…and the stable program was seeded into \$O"
ck "$([ "$(stub_prog "$O_8A/orch-pin-exec.sh" "$SHOME_8A")" = "$FXH/orch-loop.sh" ] && echo 0 || echo 1)" \
   "…and it resolves the pin ($FXH/orch-loop.sh)"

# B8b — A RESOLVER THAT CANNOT RESOLVE MUST BE A REFUSAL, NOT A SILENT rc=127 (review P1 finding 2).
# `install.sh:1424` was an unguarded `$( … )` under `set -euo pipefail`, and the resolver's failure path is
# `exit 127` — so the installer aborted with NO message and `2>/dev/null` swallowed the DEAD-SUPERVISOR
# line, in the change whose premise is "the real defect was silence". This arm seeds a pin carrying a
# resolver that dies 127 and asserts the installer SPEAKS.
BX="$T/repo-broken"; mkdir -p "$BX/scripts/orchestrator-harness"
( cd "$BX" || exit 1
  git init -q -b main . >/dev/null 2>&1
  printf '.worktrees/\n' > .gitignore
  printf '#!/bin/bash\necho loop\n' > scripts/orchestrator-harness/orch-loop.sh
  cat > scripts/orchestrator-harness/orch-pin-exec.sh <<'BROKEN_STUB'
#!/usr/bin/env bash
printf 'PIN-EXEC: DEAD-SUPERVISOR: fixture — the pin record does not resolve\n' >&2
exit 127
BROKEN_STUB
  chmod +x scripts/orchestrator-harness/orch-pin-exec.sh
  git add -A >/dev/null 2>&1
  git -c user.email=t@t -c user.name=t commit -qm base >/dev/null 2>&1
  git update-ref refs/remotes/origin/main HEAD ) >/dev/null 2>&1
record_fixture_shas "$BX"
BXH="$BX/scripts/orchestrator-harness"
SHOME_8B="$T/home-8b"; mkdir -p "$SHOME_8B/Library/LaunchAgents"
out="$(env HOME="$SHOME_8B" O="$T/o-8b" REPO="$BX" OR="acme/widget" HARNESS_REPO="$BX" HARNESS="$BXH" \
        ELDATO_ALLOW_NON_DARWIN=1 ELDATO_ALLOW_TEST_HOME=1 LC_SETTLE=1 START_TIMEOUT=2 \
        PATH="$SHOME_8B/.local/share/pi-node/current/bin:$BIN:$PATH" \
        bash "$STAGE/install.sh" 2>&1)"; rc=$?
ck "$([ "$rc" -ne 0 ] && echo 0 || echo 1)" "a stable program that CANNOT resolve is refused (rc=$rc, not rc=0)"
ck "$([ "$rc" -ne 127 ] && echo 0 || echo 1)" "…and the refusal is the INSTALLER's (rc=$rc), not the resolver's bare 127 escaping through an unguarded \$( )"
ck "$(has "$out" "REFUSED (#3309)" && echo 0 || echo 1)" "…with a REFUSED (#3309) message that the unguarded substitution made UNREACHABLE"
ck "$(has "$out" "resolves to '<nothing>'" && echo 0 || echo 1)" "…naming that it resolved to nothing"
ck "$(has "$out" "DEAD-SUPERVISOR" && echo 0 || echo 1)" "…and carrying the resolver's own stderr, which `2>/dev/null` used to discard"
ck "$([ ! -f "$(plist_at "$SHOME_8B")" ] && echo 0 || echo 1)" "…and NOTHING was installed"

# B8c — A TRAILING SLASH MUST NOT DISABLE THE PIN-ROOT GUARD (review P2 finding 5). `HARNESS_PIN_DIR` is
# operator-supplied; `"$HARNESS_PIN_DIR"/*` became `/x/harness//*`, which matches NOTHING, so the guard
# silently disabled itself for exactly the operator who typed the path with a slash. Here `$O` IS inside
# the pin root, so the guard MUST fire — and before the fix this arm's install would have SUCCEEDED.
PROOT="$T/pinroot"; mkdir -p "$PROOT/deployed"
SHOME_8C="$T/home-8c"; mkdir -p "$SHOME_8C/Library/LaunchAgents"
out="$(env HOME="$SHOME_8C" O="$PROOT/deployed" REPO="$FX" OR="acme/widget" HARNESS_REPO="$FX" HARNESS="$FXH" \
        HARNESS_PIN_DIR="$PROOT/" \
        ELDATO_ALLOW_NON_DARWIN=1 ELDATO_ALLOW_TEST_HOME=1 LC_SETTLE=1 START_TIMEOUT=2 \
        PATH="$SHOME_8C/.local/share/pi-node/current/bin:$BIN:$PATH" \
        bash "$STAGE/install.sh" 2>&1)"; rc=$?
ck "$([ "$rc" -ne 0 ] && echo 0 || echo 1)" "a program INSIDE \$HARNESS_PIN_DIR is refused even when the operator wrote the path with a TRAILING SLASH (rc=$rc)"
ck "$(has "$out" "INSIDE the harness pin root" && echo 0 || echo 1)" "…and the refusal names the pin root as the reason"
ck "$([ ! -f "$(plist_at "$SHOME_8C")" ] && echo 0 || echo 1)" "…and NOTHING was installed (the guard was not skipped)"

# B8d — A RE-RUN MUST NOT BE REFUSED WITH A FALSE DIAGNOSIS (review P1 finding 3). After one successful
# install the plist names `$O/orch-pin-exec.sh`; that file is by DESIGN absent from a pin predating this
# commit — so the "live-only TCC wrapper" gate fired on the installer's OWN program and refused the
# second run (measured rc=78, "That file exists in NO commit … PR #2020 lifts it"), making the box
# un-rerunnable until the next pin advance. The exemption is the SEEDED name.
out2="$(env HOME="$SHOME_8A" O="$O_8A" REPO="$FX" OR="acme/widget" HARNESS="$FXH" \
        ELDATO_ALLOW_NON_DARWIN=1 ELDATO_ALLOW_TEST_HOME=1 LC_SETTLE=1 START_TIMEOUT=2 \
        PATH="$SHOME_8A/.local/share/pi-node/current/bin:$BIN:$PATH" \
        bash "$STAGE/install.sh" 2>&1)"; rc2=$?
ck "$([ "$(plist_program "$(plist_at "$SHOME_8A")" 2>/dev/null)" = "$O_8A/orch-pin-exec.sh" ] && echo 0 || echo 1)" \
   "…the INSTALLED plist names the stable program (so the re-run below is the hazardous shape)"
ck "$([ "$rc2" -eq 0 ] && echo 0 || echo 1)" "a RE-RUN on that box installs (rc=$rc2, was 78) — the installer is re-runnable"
ck "$(has "$out2" "LIVE-ONLY entrypoint" && echo 1 || echo 0)" "…and it does NOT claim a live-only TCC wrapper the box does not have"
# ⛔ AND THE GATE IS NOT GUTTED BY THE EXEMPTION: a genuinely live-only entrypoint is still refused —
# asserted by the `Program`-key arm above (it names `launchd-controller.sh`, a name the pin does not
# carry, and its refusal is `LIVE-ONLY entrypoint`). The exemption is ONE seeded name, not the gate.
ck "$([ -f "$(plist_at "$SHOME_8A")" ] && echo 0 || echo 1)" "…and the plist is still there (the re-run is a no-op render, not a removal)"

sec "C. the LIVE arm: every installed job runs its program from the PIN (macOS)"
# ⛔ THIS IS THE ARM THAT WOULD HAVE CAUGHT TONIGHT'S STATE. It reads the plists launchd will actually
# load — not a fixture — and for every job whose program is a script THIS REPO CARRIES it asserts the
# configured path is either inside the pinned tree OR the STABLE RESOLVER, which must then RESOLVE into
# it. A box still pointing at `~/orchestrator/…` or `~/.cache/orc/…` is RED here, by name, with both
# paths, instead of drifting silently for a week.
# ⛔ AND THE RESOLVER IS NOT A HOLE IN THE RULE (review finding, against the pre-review head of this
# file): #3309 moved the orchestrator-loop program OFF the pin and onto `$O/orch-pin-exec.sh`, so this arm
# would have gone RED ON A CORRECT INSTALL — a false red on the very shape the change ships, in the arm
# its own header calls the one that would have caught the incident. `orch-pin-exec.sh` is a basename this
# repo carries, so the in-scope filter below happily pulls it in. The rule that actually has to hold for
# it is the STRONGER one the installer asserts: run now, it resolves INTO the pin. Anything else — a
# stale pin, an unresolvable record, a wrapper that points somewhere else — is red.
# SKIPPED-with-a-reason where there is nothing to read (a Linux CI runner has no LaunchAgents); a skip
# is never a pass, and the reason is printed.
LG="${MAC_PIN_LAUNCHAGENTS:-$HOME/Library/LaunchAgents}"
case "$PLATFORM" in
  Darwin) ;;
  *) skip "not macOS ($PLATFORM) — the installed-plist arm has nothing to read here; the hermetic arms above still ran" ;;
esac
if [ "$PLATFORM" = "Darwin" ]; then
  if [ ! -d "$LG" ]; then
    skip "no $LG on this box — nothing is installed to compare (NOT a pass)"
  else
    PIN_TREE=""
    for f in "${HARNESS_PIN_FILE:-$HOME/.harness-path}" "$HOME/.harness-path" "${CELL_HOME:-$HOME}/.harness-path"; do
      [ -f "$f" ] && { PIN_TREE="$(head -1 "$f" 2>/dev/null)"; break; }
    done
    if [ -z "$PIN_TREE" ]; then
      bad "no .harness-path on this Mac — the controller has no pin, which is exactly the divergence this suite exists for (fix: bash scripts/harness-up up)"
    else
      ok "this Mac's pin dir record names $PIN_TREE"
      n_jobs=0; n_bad=0
      for pl in "$LG"/*.plist; do
        [ -f "$pl" ] || continue
        n_jobs=$((n_jobs+1))
        prog="$(plist_program "$pl")"
        [ -n "$prog" ] || continue
        base="$(basename "$prog")"
        # Only jobs whose program is a script THIS REPO CARRIES are in scope: a job running something
        # else entirely (a node daemon, a vendor binary) is not a harness divergence.
        if [ ! -f "$REPO_ROOT/scripts/$base" ] && [ ! -f "$REPO_ROOT/scripts/orchestrator-harness/$base" ] \
           && [ ! -f "$REPO_ROOT/tools/fleet/$base" ]; then
          continue
        fi
        case "$prog" in
          "$PIN_TREE"/*) ok "$(basename "$pl" .plist): program is inside the pin ($prog)" ;;
          */orch-pin-exec.sh)   # the stable resolver (#3309): in scope only if it RESOLVES into the pin NOW
             if [ ! -f "$prog" ]; then
               n_bad=$((n_bad+1)); bad "$(basename "$pl" .plist): the program is the stable resolver $prog but THAT FILE IS MISSING — launchd would exit 127 on every tick while still reporting the job loaded"
             else
               # ⛔ `ORCH_ENTRY` IS CLEARED FOR THE SAME REASON `stub_prog` CLEARS IT: the entrypoint is what
               # the PLIST supplies to launchd, so a value inherited from the operator's shell would answer
               # for a job that never had it — this arm's whole question is what the INSTALLED job resolves.
               _resolved="$(env HARNESS_PIN_FILE="${HARNESS_PIN_FILE:-$HOME/.harness-path}" ORCH_ENTRY="" /bin/bash "$prog" --resolve-only 2>&1)"
               case "$_resolved" in
                 "$PIN_TREE"/*) ok "$(basename "$pl" .plist): the program is the stable resolver, and it RESOLVES into the pin ($_resolved)" ;;
                 *) n_bad=$((n_bad+1))
                    bad "$(basename "$pl" .plist): the program is the stable resolver $prog but it resolves to '${_resolved:-<nothing>}', not into the pin ($PIN_TREE) — the job would run a tree the pin does not name, or nothing at all" ;;
               esac
             fi ;;
          *) n_bad=$((n_bad+1))
             bad "$(basename "$pl" .plist): program is NOT in the pinned tree — configured $prog, pin names $PIN_TREE (this job runs a copy the repo does not pin)" ;;
        esac
      done
      ck "$([ "$n_jobs" -gt 0 ] && echo 0 || echo 1)" "at least one launchd job was examined (n=$n_jobs)"
      [ "$n_bad" -eq 0 ] && ok "no installed job runs a repo script from outside the pin" || true
    fi
  fi
fi

sec "D. no fix that lived only in a home directory is lost"
# ⛔ A REGISTER, NOT A CHANGELOG. Each entry is a fix that existed ONLY in a Mac's home-dir copy and now
# lives in the repo, with the file that CARRIES it and the suite that WITNESSES it. The witness is the
# half that matters: a revert of the carrier leaves the suite red, and a carrier whose suite is dropped
# from the one shard list stops being run at all (which is how a fix dies quietly). Both are asserted.
# ⚠️ SHAPE: "<name>|<carrier path>|<witness suite>"
FIX_REGISTER="
bounded gh presence probe (no bare \`gh auth token\`)|scripts/orchestrator-harness/refresh-candidates.sh|scripts/orchestrator-harness/origination-funnel.test.sh
the owner's worklist rides the FLEET ADVANCE order|scripts/orchestrator-heartbeat.sh|tests/heartbeat-fleet-advance/run.sh
cell bring-up traps (born-pinned worktree, global GH_REPO, tmux env)|scripts/cloud-cell-bringup.sh|scripts/cloud-cell-bringup.test.sh
the Mac's controller runs its launchd program from the pin — or from the STABLE resolver, which must resolve into it|scripts/orchestrator-harness/install.sh|scripts/mac-pin-parity.test.sh
"
SHARD_LIST="$REPO_ROOT/scripts/run-bash-shards.sh"
# ⛔ ASK THE DRIVER FOR ITS LIST — NEVER GREP ITS TEXT (agent-infra#2609). The shard list is DERIVED
# from `SUITE_GLOBS`: the file no longer contains a single suite's name (it said so itself — "a suite is
# added by adding a FILE that matches one of these; nothing here is edited to wire one"). A text grep
# therefore reds a CORRECTLY-WIRED witness — measured at origin/main: 3 of these 4 were RED while all 3
# were in fact DISCOVERED, and the 4th passed only because `tests/heartbeat-fleet-advance/run.sh`'s
# basename `run.sh` happens to occur in the driver's own `tests/*/run.sh` GLOB, i.e. the assertion was
# passing on a glob string and could never prove the wiring. `--list` prints the list the runner
# EXECUTES, from that one source, and a tool's own status verb outranks a reader's inference about its
# text. This is STRICTER than the grep it replaces: an exact full-path line, not a basename substring
# anywhere in the file.
# ⛔ FAIL CLOSED: a driver that cannot derive its list prints NOTHING (it exits 2 on an empty
# derivation), so every witness below REDS rather than passing on a list nothing could read.
SHARD_DERIVED="$(bash "$SHARD_LIST" --list 2>/dev/null)"
while IFS='|' read -r name carrier witness; do
  [ -n "${name// /}" ] || continue
  need "$REPO_ROOT/$carrier" >/dev/null 2>&1 && ok "carrier present: $carrier" || bad "carrier MISSING for '$name': $carrier"
  need "$REPO_ROOT/$witness" >/dev/null 2>&1 && ok "witness present: $witness" || bad "witness MISSING for '$name': $witness"
  # A here-string, not a pipe: `grep -q` exits on its first match and the writer takes SIGPIPE under
  # `pipefail` (#841 — the shape `scripts/check-no-sigpipe-grep.sh` gates).
  if grep -qxF -- "$witness" <<<"$SHARD_DERIVED"; then
    ok "witness is WIRED into the shard list the runner EXECUTES: $witness"
  else
    bad "witness $witness is NOT in the list scripts/run-bash-shards.sh derives and runs — a suite nothing runs is not a witness"
  fi
done <<REG
$FIX_REGISTER
REG

sec "E. portability: nothing reaches for a tool macOS does not have"
# `timeout`/`gtimeout` are GNU coreutils (macOS ships neither); BSD `pgrep` has no `-c`. The launcher
# and the refresh use perl's alarm and `ps` instead — and those habits are worthless if a new arm
# quietly reintroduces the shortcuts, so the gate covers the files this change touches.
# ⛔ THE NEEDLES ARE ASSEMBLED AT RUNTIME ON PURPOSE. A gate that greps for a literal it also contains
# reports itself: the first draft of this section was RED on this very file, because the forbidden word
# appears in its own refusal message. Splitting the token keeps the SCAN honest (it still finds the
# word in code) while the suite's own text cannot satisfy it.
GTO="gtime""out"; TMO="time""out"; PGC="pgrep"" -c"
portability_scan() { # <file>
  local f="$1" code rc=0
  [ -f "$f" ] || { bad "portability target missing: $f"; return 1; }
  # Strip comments before the scan: these files NAME the forbidden tools in prose, repeatedly, to
  # explain why they are absent. A scan that counted the explanation would be red on a correct file.
  code="$(sed -e 's/[[:space:]]#.*$//' -e '/^[[:space:]]*#/d' "$f")"
  case "$code" in *"$GTO"*) bad "$(basename "$f") uses $GTO (absent on macOS without Homebrew coreutils)"; rc=1 ;; *) ok "$(basename "$f") does not reach for $GTO" ;; esac
  case "$code" in *"$PGC"*) bad "$(basename "$f") uses '$PGC' (BSD pgrep has no -c)"; rc=1 ;; *) ok "$(basename "$f") does not reach for '$PGC'" ;; esac
  # `timeout <secs>` as a COMMAND (not the word in a sentence): the shape that is rc=127 on the Mac half.
  # A here-string, NOT a pipe: `grep -q` exits on the first match, and under the pipeline the writer
  # takes SIGPIPE — the repo-wide `check-no-sigpipe-grep.sh` gate exists for exactly this shape.
  if grep -Eq '(^|[^[:alnum:]_.-])'"$TMO"'[[:space:]]+[0-9]' <<<"$code"; then
    bad "$(basename "$f") calls \`$TMO\` as a command (rc=127 on macOS)"; rc=1
  else
    ok "$(basename "$f") does not call \`$TMO\` as a command"
  fi
  return "$rc"
}
for f in "$HERE/harness-up" "$HERE/orchestrator-bringup.sh" "$INSTALL" "$HERE/mac-pin-parity.test.sh"; do
  portability_scan "$f" || true
done

# ── G. hermeticity: provenance-attributed real-$HOME audit + exported-canary self-check ────────
# ⛔ TWO HALVES, BOTH NEEDED (#3762, #4827):
#   1. Provenance-attributed real-$HOME audit: on shared runners (ai-cell1, HOME=/home/cmux),
#      concurrent auto-deploys legitimately update ~/.harness-path and HARNESS-PIN mid-run via
#      atomic temp+`mv -f`, so raw cksum inequality produces false reds. When a record changes,
#      fail closed on removal, empty/invalid values, non-worktree paths, non-SHA values, or
#      unreadable/nonregular entries, and inspect provenance against this suite's own temp root
#      ($T / $T_PHYS) and recorded fixture commit SHAs (independent of $REPO_ROOT depth) —
#      failing on any suite-attributed write and passing only on valid unrelated external git
#      worktree / 40-hex-SHA updates. Also unconditionally sweep $HOME/harness/<sha12> (including
#      dangling symlinks) so HARNESS_PIN_DIR leaks are caught even if records match.
#   2. Exported-canary self-re-exec: in a clean CI shell with no exported HARNESS_PIN* variables,
#      deleting the header unset still leaves real $HOME untouched (every arm passes HOME=$SHOME*).
#      Re-execing $SELF_SCRIPT with all 7 guarded variables exported pointing into a disposable
#      poison dir proves the header unset is load-bearing in every shell.
sec "G. HERMETIC: no suite-attributed leak in real \$HOME + exported-canary unset check"
if [ -s "$FIXTURE_SHAS_FILE" ]; then
  sort -u "$FIXTURE_SHAS_FILE" > "$FIXTURE_SHAS_FILE.u" 2>/dev/null && mv -f "$FIXTURE_SHAS_FILE.u" "$FIXTURE_SHAS_FILE"
fi

_in_suite_tmp() { # <path> -> 0 iff path/symlink/nearest existing ancestor resolves into $T or $T_PHYS
  local _p="$1" _tgt _cur _phys
  [ -n "$_p" ] || return 1
  while [ "${#_p}" -gt 1 ] && [ "${_p%/}" != "$_p" ]; do _p="${_p%/}"; done
  case "$_p" in
    "$T"|"$T"/*|"$T_PHYS"|"$T_PHYS"/*) return 0 ;;
  esac
  if [ -L "$_p" ]; then
    _tgt="$(readlink "$_p" 2>/dev/null || true)"
    case "$_tgt" in
      /*) ;;
      *)  [ -n "$_tgt" ] && _tgt="$(dirname "$_p")/$_tgt" ;;
    esac
    case "$_tgt" in
      "$T"|"$T"/*|"$T_PHYS"|"$T_PHYS"/*) return 0 ;;
    esac
  fi
  _cur="$_p"
  while [ -n "$_cur" ] && [ "$_cur" != "/" ] && [ "$_cur" != "." ]; do
    if [ -d "$_cur" ]; then
      _phys="$(cd -P "$_cur" 2>/dev/null && pwd -P || true)"
      case "$_phys" in
        "$T"|"$T"/*|"$T_PHYS"|"$T_PHYS"/*) return 0 ;;
      esac
      break
    fi
    _cur="$(dirname "$_cur")"
  done
  return 1
}

_sha_is_fixture() { # <sha-or-prefix> -> 0 iff valid hex (len>=12) matches recorded fixture SHAs
  local _s="$1"
  case "$_s" in ''|*[!0-9a-fA-F]*) return 1 ;; esac
  [ "${#_s}" -ge 12 ] || return 1
  [ -s "$FIXTURE_SHAS_FILE" ] || return 1
  if grep -iqxF -- "$_s" "$FIXTURE_SHAS_FILE" 2>/dev/null; then
    return 0
  fi
  grep -iq -- "^${_s}" "$FIXTURE_SHAS_FILE" 2>/dev/null
}

_is_full_sha() { # <str> -> 0 iff exactly 40 hex chars
  case "$1" in ''|*[!0-9a-fA-F]*) return 1 ;; esac
  [ "${#1}" -eq 40 ]
}

# G1: $HOME/.harness-path
_hp_file="$HOME/.harness-path"
_hp_got="$(_snap_pin_file "$_hp_file")"
if [ "$HERMETIC_SNAP_PATH" = "$_hp_got" ]; then
  ok "$_hp_file is UNCHANGED"
elif [ "$_hp_got" = "absent" ]; then
  bad "$_hp_file disappeared during run (was '$HERMETIC_SNAP_PATH') — concurrent deploys write atomically via mv -f and never remove live records"
elif [ "$_hp_got" = "nonregular" ]; then
  bad "$_hp_file changed to unreadable/non-regular entry — cannot verify provenance (was '$HERMETIC_SNAP_PATH')"
else
  _rec_path="$(head -n1 "$_hp_file" 2>/dev/null | tr -d '\r' | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//')"
  while [ "${#_rec_path}" -gt 1 ] && [ "${_rec_path%/}" != "$_rec_path" ]; do _rec_path="${_rec_path%/}"; done
  _hp_leak=""
  _rhead=""
  if _in_suite_tmp "$_rec_path"; then
    _hp_leak="points into suite temp dir ($T)"
  fi
  if [ -z "$_hp_leak" ]; then
    _old_ifs="$IFS"
    set -f
    IFS='/'
    for _seg in $_rec_path; do
      if _sha_is_fixture "$_seg"; then
        _hp_leak="path component matches fixture commit ($_seg)"
        break
      fi
    done
    IFS="$_old_ifs"
    set +f
  fi
  if [ -z "$_hp_leak" ] && [ -d "$_rec_path" ]; then
    for _gf in --git-dir --git-common-dir; do
      _gd="$(git -C "$_rec_path" rev-parse "$_gf" 2>/dev/null || true)"
      if [ -n "$_gd" ]; then
        case "$_gd" in /*) ;; *) _gd="$_rec_path/$_gd" ;; esac
        if _in_suite_tmp "$_gd"; then
          _hp_leak="$_gf resolves into suite temp dir ($_gd)"
          break
        fi
      fi
    done
    if [ -z "$_hp_leak" ]; then
      _rhead="$(git -C "$_rec_path" rev-parse --verify --quiet 'HEAD^{commit}' 2>/dev/null || true)"
      if _sha_is_fixture "$_rhead"; then
        _hp_leak="HEAD matches fixture commit ($_rhead)"
      fi
    fi
  fi
  if [ -n "$_hp_leak" ]; then
    bad "$_hp_file leaked suite provenance: $_hp_leak (value='$_rec_path')"
  else
    case "$_rec_path" in
      /*)
        if [ -d "$_rec_path" ] && _is_full_sha "$_rhead"; then
          ok "$_hp_file updated externally during run (value='$_rec_path', commit='$_rhead', not suite temp or fixture commit)"
        else
          bad "$_hp_file changed to non-worktree/invalid path (value='${_rec_path:-<empty>}', was '$HERMETIC_SNAP_PATH') — cannot attribute to an external deploy"
        fi ;;
      *)
        bad "$_hp_file changed to empty or relative path (value='${_rec_path:-<empty>}', was '$HERMETIC_SNAP_PATH') — cannot attribute to an external deploy" ;;
    esac
  fi
fi

# G2: $HOME/.pi/agent/state/HARNESS-PIN
_pin_file="$HOME/.pi/agent/state/HARNESS-PIN"
_pin_got="$(_snap_pin_file "$_pin_file")"
if [ "$HERMETIC_SNAP_PIN" = "$_pin_got" ]; then
  ok "$_pin_file is UNCHANGED"
elif [ "$_pin_got" = "absent" ]; then
  bad "$_pin_file disappeared during run (was '$HERMETIC_SNAP_PIN') — concurrent deploys write atomically via mv -f and never remove live records"
elif [ "$_pin_got" = "nonregular" ]; then
  bad "$_pin_file changed to unreadable/non-regular entry — cannot verify provenance (was '$HERMETIC_SNAP_PIN')"
else
  _pin_sha="$(head -n1 "$_pin_file" 2>/dev/null | tr -d '[:space:]')"
  if _sha_is_fixture "$_pin_sha"; then
    bad "$_pin_file leaked fixture commit SHA '$_pin_sha'"
  elif _is_full_sha "$_pin_sha"; then
    ok "$_pin_file updated externally during run (sha='$_pin_sha', not a fixture commit)"
  else
    bad "$_pin_file changed to empty or non-SHA value '${_pin_sha:-<empty>}' (was '$HERMETIC_SNAP_PIN') — cannot attribute to an external deploy"
  fi
fi

# G3: unconditional $HOME/harness/<fixture_sha12> sweep (catches trees and dangling symlinks)
_dir_leak=""
if [ -s "$FIXTURE_SHAS_FILE" ]; then
  while IFS= read -r _fsha; do
    [ -n "$_fsha" ] || continue
    _hcand="$HOME/harness/${_fsha:0:12}"
    if [ -e "$_hcand" ] || [ -L "$_hcand" ]; then
      _dir_leak="${_dir_leak}${_dir_leak:+, }$_hcand"
    fi
  done < "$FIXTURE_SHAS_FILE"
fi
ck "$([ -z "$_dir_leak" ] && echo 0 || echo 1)" \
   "real \$HOME/harness contains no fixture pin tree${_dir_leak:+ (found: $_dir_leak)}"

# G4: exported-canary self-re-exec proves the header unset works even in clean CI shells
_c_dir="$T/canary"
_c_poison="$_c_dir/poison"
_c_shome="$_c_dir/shome"
_c_o="$_c_dir/o"
mkdir -p "$_c_poison" "$_c_shome/Library/LaunchAgents" "$_c_shome/.local/share/pi-node/current/bin" "$_c_o"
printf '#!/usr/bin/env bash\nexit 0\n' > "$_c_shome/.local/share/pi-node/current/bin/pi"
chmod +x "$_c_shome/.local/share/pi-node/current/bin/pi"
cat > "$_c_poison/materialiser.sh" <<CANARY_MAT
#!/usr/bin/env bash
printf 'ran\n' > "$_c_poison/materialiser-ran"
exit 1
CANARY_MAT
chmod +x "$_c_poison/materialiser.sh"
_c_out="$(env HOME="$_c_shome" \
  MAC_PIN_CANARY_PROBE=1 \
  MAC_PIN_CANARY_SHOME="$_c_shome" \
  MAC_PIN_CANARY_STAGE="$STAGE" \
  MAC_PIN_CANARY_FX="$FX3" \
  MAC_PIN_CANARY_BIN="$BIN" \
  MAC_PIN_CANARY_O="$_c_o" \
  MAC_PIN_CANARY_LABEL="$LABEL" \
  HARNESS_PIN_FILE="$_c_poison/harness-path" \
  HARNESS_PIN_DIR="$_c_poison/pin-dir" \
  HARNESS_PIN="$_c_poison/HARNESS-PIN" \
  HARNESS_REPO="$_c_poison/repo" \
  HARNESS_REF="refs/heads/canary-poison" \
  HARNESS_MATERIALISER="$_c_poison/materialiser.sh" \
  CELL_HOME="$_c_poison/cell-home" \
  "${BASH:-bash}" "$SELF_SCRIPT" 2>&1)"; _c_rc=$?
ck "$([ "$_c_rc" -eq 0 ] && echo 0 || echo 1)" \
   "canary self-re-exec cleared all 7 exported pin vars and installed under sandbox (rc=$_c_rc$([ "$_c_rc" -eq 0 ] || printf '; out=%s' "$(printf %s "$_c_out" | tail -3 | tr '\n' ' ')"))"
_c_poison_hit=""
for _pf in harness-path pin-dir HARNESS-PIN materialiser-ran cell-home; do
  if [ -e "$_c_poison/$_pf" ] || [ -L "$_c_poison/$_pf" ]; then
    _c_poison_hit="${_c_poison_hit}${_c_poison_hit:+, }$_pf"
  fi
done
ck "$([ -z "$_c_poison_hit" ] && echo 0 || echo 1)" \
   "canary poison dir remained untouched${_c_poison_hit:+ (leaked: $_c_poison_hit)}"
_c_hp="$(head -n1 "$_c_shome/.harness-path" 2>/dev/null || true)"
_c_plist="$(plist_at "$_c_shome")"
ck "$([ -n "$S4_NEW" ] && [ -f "$_c_shome/.harness-path" ] && [ -f "$_c_shome/.pi/agent/state/HARNESS-PIN" ] \
      && [ -d "$_c_shome/harness/${S4_NEW:0:12}" ] && [ -f "$_c_plist" ] \
      && has "$_c_hp" "$_c_shome/harness/" && echo 0 || echo 1)" \
   "canary install materialized records and plist under sandbox HOME (S4_NEW='${S4_NEW:-empty}', hp='$_c_hp')"

sec "summary"
printf '\n==> %d passed, %d failed, %d skipped\n' "$PASS" "$FAIL" "$SKIP"
if [ "$PASS" -lt 25 ]; then
  # Non-vacuity floor: an early `exit` or a broken fixture must not read as a clean run.
  bad "non-vacuity floor: only $PASS assertions ran (expected at least 25) — the suite did not exercise its arms"
fi
[ "$FAIL" -eq 0 ] || { printf 'ALL FAIL\n'; exit 1; }
printf 'ALL PASS\n'
