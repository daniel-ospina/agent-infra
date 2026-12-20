#!/usr/bin/env bash
# capacity-transfer.test.sh — R8: a capacity refusal must stay ELIGIBLE on another machine
# (agent-infra#1909).
#
# WHAT WAS BROKEN, and how each section is RED on the pre-change tree.
#
#   The harness already recorded refusals (`spawn-gate.sh`'s 75/77, the controller's `[cap]` line),
#   and nothing downstream could tell a REFUSED lane from a WORKING one. Two consequences, both
#   measured-shaped:
#
#   • `chain-merge.sh` waited its full 90 minutes for a PR that no agent could ever open, and the
#     whole time it held this box's cross-box claim `refs/claims/issue-<N>`. Every peer's
#     `claim_issue_preflight` reads a live claim as COLLISION, so ONE box's load spike made the
#     issue ineligible on ALL FIVE boxes. That is the reported 2026-10-17 stall: 47 P0/P1 issues
#     untouched while ~20 vCPU and ~35 GB sat idle on the same account.
#       → §2 is RED pre-change because `lane.sh` writes no refusal record at all, so `chain-merge.sh`
#         has nothing to read and waits (the bounded watchdog in this suite kills it and the check
#         reports "did not exit early").
#
#   • nothing stopped the refusing box from re-winning the claim on the next cycle and being
#     refused again, so the peers it had just yielded to never got the issue.
#       → §3 is RED pre-change because `capacity_yield_live()` does not exist in `orch-loop.sh`
#         (the extraction fails loudly, the way test-gates.sh's does).
#
#   §1 (the writer) is RED pre-change for the plainest reason: on the pre-change tree the gate
#   refuses and NOTHING is written to `$O/state`.
#
#   §2b3 (the epoch bound's BOUNDARY, round-2 review P2) is RED on the round-1 shape: with the slack
#   knob at or above the record's own yield window, `min()` returned the window itself and the bound
#   admitted the PREVIOUS dispatch's record at the one second this box may first re-dispatch. The
#   check reds on that shape — measured `50 passed / 2 failed` with this suite against the ROUND-1
#   scripts (i.e. the reviewed head, HEAD before the clamp), both reds being this section's boundary
#   check and its mutation control — and the section carries its own mutation control, so it cannot
#   rot into a green check that the clamp is not what makes it green.
#
# HOW THESE ARE WRITTEN. Every check drives the SHIPPED script it names — `lane.sh`,
# `chain-merge.sh`, `cap_refusal_gate()` extracted from the live `chain-merge.sh`, and
# `capacity_yield_live()` / `dispatch_funnel()` extracted from the live
# `orch-loop.sh` (never re-implemented: a copy would pass on the broken tree too). `pi`, `df` and `gh`
# are stubbed, so the suite is hermetic: no network, no model, and a LOCAL bare repo stands in for the
# shared origin, so §2's claim release is a real fenced push and not a mock.
#
# ⛔ THE STUBS ARE EXPORTED FUNCTIONS, NOT FILES ON PATH (round-1 review, P2). `lane.sh` and
# `chain-merge.sh` both begin with `export PATH=/opt/homebrew/bin:/usr/local/bin:$PATH`, which puts
# two ABSOLUTE dirs AHEAD of any PATH this suite supplies — so a PATH-ordered stub loses to the
# machine's real binary. Measured while writing §1c: the `pi` stub was dead on this very runner
# (`/usr/local/bin/pi` exists) and a live agent ran for 98 s. The same hole was open for `gh` on any
# macOS deployment box (`/opt/homebrew/bin/gh` is the standard install, and the prepend exists
# BECAUSE that is where the deployed `gh` lives) — a real, authenticated `gh pr list` from a suite
# whose header promises "no network". An exported bash function is resolved before any PATH lookup,
# and the markers below prove it answered (a stub that silently did not is the false green).
#
# ⛔ `rc=$?` IS CAPTURED IMMEDIATELY AFTER EVERY TESTED COMMAND — never inline inside a `ck`
# argument, where a `$(…)` substituion would silently supply the status of `cat` instead.
set -u
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# ⛔ THE CAPABILITY GATE IS DISABLED FOR THE ARMS IN THIS FILE, BY NAME AND ON PURPOSE (agent-infra#2935).
# `run_agent` measures the box — one bounded `pi` call — immediately before every launch, and these
# arms drive `run_agent` with a STUB `pi` that never emits the probe's answer token. With the gate live
# here, each arm would spend up to 2 x LANE_PREFLIGHT_BOUND on a stub and then be REFUSED by a gate
# this file is not testing, so an arm about the LOAD or DISK gate would report a capability refusal.
# The capability gate has its own arms (`cell-lane-preflight.test.sh`, and the capability block in
# `spawn-gate.test.sh`, which re-enables it with LANE_PREFLIGHT=1). This is the documented operator
# escape, declared where it applies — not a silent bypass: unsetting it here turns the gate back on and
# these arms go red, which is the assertion that the line is load-bearing rather than decorative.
export LANE_PREFLIGHT=0
PASS=0; FAIL=0
ck() { # ck <name> <0|1>
  if [ "$2" -eq 0 ]; then printf '  ✅ %s\n' "$1"; PASS=$((PASS+1));
  else printf '  ❌ %s\n' "$1"; FAIL=$((FAIL+1)); fi
}
TMP="$(mktemp -d)"; trap 'rm -rf "$TMP"' EXIT
O="$TMP/O"; mkdir -p "$O/state" "$O/logs" "$TMP/bin"
# ⛔ THE MEMORY GATE'S NEUTRALISER (agent-infra#2387), for exactly the reason every arm below pins
# `DISK_MIN_FREE_MB=1`: since #2387 `run_agent` refuses a spawn when available memory is below its
# floor, so without this a memory-tight box answers 84 to a LOAD arm and the suite reports a
# capacity-transfer regression that is not one. It is a FLOOR, not a switch — there is still a probe,
# still a comparison, still a refusal path (driven in spawn-gate.test.sh §12, which owns the floor's
# arithmetic and asserts the shipped default under `env -u`).
export MEM_MIN_AVAIL_MB=1
# ⛔ THE BOX'S CREDENTIALS FILE'S NEUTRALISER (the third member of this family, agent-infra#4153).
# `lane.sh` dots `lane-env.sh`, which dots `${ENV_FILE:-$HOME/keys.env}` under `set -a` — so a box file
# carrying `export MAX_LOAD=20` (this fleet's own "CAPACITY CEILING = 2.5 x cores" line) REPLACES the
# ceiling an arm states on the command line. §1 states `MAX_LOAD=0` to drive the LOAD gate; the file
# won, the gate admitted the spawn with the box's 20, and the arm reached the CREATION gate instead —
# measured on a box with that keys.env: rc=74 and `gate=land`, so §1's three checks reddened and the
# suite reported a capacity-transfer regression that is not one.
# ⛔ THE PRECEDENCE IS DELIBERATE AND IS NOT WHAT THIS FIXES (lane-env.sh's PRECEDENCE paragraph: "the
# file wins, exactly as on the controller path"). A fixture must therefore declare that its arms run
# with no box file — through the seam the cell supervisor itself uses (`${ENV_FILE:-$CELL_HOME/keys.env}`)
# — rather than assert a ceiling the ambient box is entitled to override. Pointing it at a path that
# does not exist takes lane-env.sh's "no readable … relying on the inherited environment" branch, which
# is the honest description of a fixture whose `pi` is stubbed and whose key gate is off by argv.
export ENV_FILE="$TMP/no-such-keys-env"
LANE="$HERE/lane.sh"; CHAIN="$HERE/chain-merge.sh"; ORCH="$HERE/orch-loop.sh"; CLAIMS="$HERE/claims.sh"
for f in "$LANE" "$CHAIN" "$ORCH" "$CLAIMS"; do
  [ -s "$f" ] || { echo "❌ missing $f"; exit 2; }
done

# ⛔ A COMPLIANT BRIEF FIXTURE (#2258): `run_agent` now runs the research-first gate BEFORE the load,
# disk, land-backlog and fork gates, so a fixture whose whole body is `prompt` is refused with 80 and
# every arm below that asserts a CAPACITY outcome reads that refusal instead of its subject (measured
# on this suite: 8 arms — `bgrc=80` and `frc=80` where 74 and 0 were wanted, and the land-backlog lines
# they grep for never appear). RENDERED from the shipped validator, never hand-typed, so the fixture
# cannot drift from the gate’s own advice — the same rule `spawn-gate.test.sh` follows.
BRIEF_OK="$TMP/brief-ok.txt"; export BRIEF_OK   # every driver below is a `bash -c` child
{ printf 'RESEARCH FIRST\n'; "$HERE/brief-gate.sh" --section lane; } > "$BRIEF_OK"
[ -s "$BRIEF_OK" ] || { echo "❌ could not render the compliant brief fixture"; exit 2; }

echo "==> capacity-transfer self-test ($HERE)"

# ⛔ THE MODEL-CREDENTIAL GATE IS DECLARED OFF FOR THIS SUITE, BY NAME AND ON PURPOSE (agent-infra#3331).
# `lane.sh` asserts, immediately before it spawns `pi`, that the lane's own environment holds the
# credential its provider resolves from `models.json`. These arms STUB `pi` — the credential is not what
# they measure — and a fixture that inherited whatever key the runner happens to have would be a false
# GREEN on one box and a false RED on another (the same defect provider-credential.test.sh records for
# `PI_LANE_*`).
# ⛔ THE ESCAPE IS ARGV, NOT AN ENVIRONMENT VARIABLE (review, P1). It used to be `export LANE_KEY_GATE=0`
# here — which worked in this suite and was, in the same breath, a fleet-wide off switch: on a cell the
# controller sources `keys.env` under `set -a`, so any descendant lane inherited the value and the gate
# never ran, while the suite stayed green. `--key-gate-off` on the invocation cannot be inherited, so a
# box cannot turn the assertion off for every lane it dispatches; `lane-outcome.test.sh` pins both
# directions (the flag skips, the variable is IGNORED and reported). The escape is still loud: every run
# here logs `[key-gate] … check=skipped reason=--key-gate-off`.

# ── stubs on PATH ────────────────────────────────────────────────────────────────────────────────
# `pi` must NEVER be reached by a refusing gate; when §1c lets an agent run it records that it did.
PI_LOG="$TMP/pi.log"; : > "$PI_LOG"; export PI_LOG
cat > "$TMP/bin/pi" <<STUB
#!/usr/bin/env bash
echo "RAN \$*" >> "$PI_LOG"
exit 0
STUB
# `df` reports ~0 MiB free in the 4th column (1 KiB blocks) when STUB_DISK_FULL=1, so the disk gate
# is refused deterministically on ANY filesystem — the suite must not depend on how full the runner's
# /tmp is — and delegates to the REAL `df` otherwise (the load cases need a real reading). It is
# switched per CASE by the variable, not by PATH, because the scripts under test re-prepend absolute
# dirs (see the header): a PATH-ordered `df` only wins by luck of the runner's prefix layout.
mkdir -p "$TMP/dbin"
cat > "$TMP/dbin/df" <<'STUB'
#!/usr/bin/env bash
printf 'Filesystem 1024-blocks Used Available Capacity Mounted on\n/dev/stub 1000 999 1 100%% /\n'
STUB
# `gh pr list` finds no PR, ever: that is the whole point (no agent ran, so no PR can exist).
cat > "$TMP/bin/gh" <<'STUB'
#!/usr/bin/env bash
shift 0
exit 0
STUB
chmod +x "$TMP/bin/pi" "$TMP/dbin/df" "$TMP/bin/gh"
PATH="$TMP/bin:$PATH"; export PATH

# ── the CREATION back-pressure readings (agent-infra#2409) ────────────────────────────────────
# `run_agent` now measures the repo's landing ratio before it starts a CREATION worker (#2409), via
# spawn-gate.sh's `land_backlog_*`. That is a gh read of the repo the worktree's origin names, so
# every arm that lets a lane actually start must SUPPLY the reading — the same rule #2333 applied to
# its CI-queue gate: an env var that switches a gate off would not be a gate, so the reading is given.
# ⛔ IT IS GIVEN THE WAY A BOX GIVES IT: by installing `$O/gh-rest/gh`, the REST adapter that
# `lane.sh`/`fix-one.sh` prepend to PATH (install.sh ships it; it is in the drift list). There is
# deliberately NO `LB_GH`-style env seam — review cycle 1 reproduced one opening the gate on a repo
# with 82 open PRs, and §LB pins that setting it now changes nothing.
#
# Shapes, all against `daniel-ospina/agent-infra` (the slug the fixture worktree's origin names):
#   lbgh-ok     3 open  / 40 landings in the last 24h -> ceiling 40 -> OK
#   lbgh-deep  81 open  / 15 landings in the last 24h -> ceiling 15 -> LAND-BACKLOG
#   lbgh-broken  every read fails                    -> UNREADABLE (must HOLD, never OK)
#   lbgh-p0     lbgh-deep + issue labelled P0-blocker    -> EXEMPT
#   lbgh-basered lbgh-deep + issue title 'main is red…'  -> EXEMPT
#   lbgh-paged 250 open in 3 pages / 10 landings last 24h, 40 the 24h before -> OK (both rules)
#   lbgh-nopr   lbgh-deep with NO PR at this worktree    -> a `prfix` claim is UNPROVABLE, so the
#               RATIO decides (deep backlog here -> HOLD); the same claim UNDER the ceiling RUNS
lbgh_shape() { # <file> <open1> <open2(page 2+)> <lands-last-24h> <lands-prior-24h> [labels] [title] [branch-rule PR#] [PR-head-sha] [commit-rule PR#]
  local f="$1" o1="$2" o2="$3" l24="$4" p24="$5" lab="${6:-}" ti="${7:-a normal issue}"
  local prn="${8:-1}" prhead="${9:-HEAD}" pstate="${10:-open}"
  # @PSTATE@ is the FIRST open-listing object's state: `closed` is the shape that proves the gate's
  # `select(.state=="open")` is load-bearing (without it, a commit on `main` "proves" itself via the
  # MERGED PR that introduced it — measured, and it left the suite green before this arm existed).
  # A QUOTED heredoc, so nothing here is expanded by the test shell; the @TOKENS@ are the only
  # substitutions. `\001` is the field separator the reader cuts on, and bash's printf interprets it
  # in the FORMAT string (the stub's shebang is bash), so the label/title pair arrives verbatim.
  sed -e "s|@O1@|$o1|g" -e "s|@O2@|$o2|g" -e "s|@L24@|$l24|g" -e "s|@P24@|$p24|g" \
      -e "s|@LAB@|$lab|g" -e "s|@TITLE@|$ti|g" -e "s|@PRN@|$prn|g" -e "s|@PRHEAD@|$prhead|g" \
      -e "s|@PSTATE@|$pstate|g" > "$f.raw" <<'STUB'
#!/usr/bin/env bash
# ⛔ THE EVIDENCE ARMS MUST APPLY THE GATE'S OWN `--jq`, OR THEY TEST PLUMBING INSTEAD OF LOGIC.
# A stub that prints a fixed answer regardless of the filter makes the gate's selection UNEXERCISED:
# measured in review cycle 5, breaking the commit rule's `select(.state=="open")` (and the branch
# rule's whole body) left the suite GREEN, because the stub never looked at the filter. These two arms
# therefore emit JSON and run the filter the gate passed, like `$O/gh-rest/gh` does.
jqf() { local a prev=""; for a in "$@"; do if [ "$prev" = "--jq" ]; then printf '%s' "$a"; return 0; fi; prev="$a"; done; return 1; }
cjq() { local f; if f="$(jqf "$@")"; then printf '%s\n' "$1" | jq -r "$f"; else printf '%s\n' "$1"; fi; }
case "$*" in
  *broken*) exit 1 ;;
  # ⛔ THE `prfix` EXEMPTION'S EVIDENCE, AND THE STUB MUST TELL THE TWO RULES APART (review cycle 5,
  # P2-4: with one answer for every `pr list`, BOTH rules could be broken and the suite stayed green).
  #   rule 1 (branch): `gh pr list --head <br> --json number,headRefOid` -> "<pr#> <headRefOid>"
  #                                       → @PRN@ @PRHEAD@   (the gate compares the sha to this HEAD)
  *pr\ list*headRefOid*) cjq "[{\"number\":@PRN@,\"headRefOid\":\"@PRHEAD@\"}]" "$@"; exit 0 ;;
  #   rule 2 (commit): the BASE repo's open-PR listing, ONE PAGE, filtered by the gate's own jq. The
  #   FIRST object is the controllable one: number @PRN@, state @PSTATE@, head.sha @PRHEAD@. The rest
  #   are decoys with an unrelated sha, so "found a PR" can never stand in for "found THIS head".
  #   ⛔ THE COUNT READER HITS THE SAME URL with `--jq length`, so the array IS the count — which is
  #   what makes the state/head selects testable at all (dropping `select(.state=="open")` was
  #   measured GREEN before this shape existed: a commit on `main` "proved" itself via the MERGED PR
  #   that introduced it).
  *pr\ list*) printf '%s\n' "@PRN@"; exit 0 ;;
  *"/issues/"*) printf '%s\001%s\n' "@LAB@" "@TITLE@"; exit 0 ;;
  # ⛔ `&page=1 ` — WITH THE TRAILING SPACE: the URL also carries `per_page=100`, which CONTAINS the
  # substring `page=1`, so a loose glob served page 1 for every page (measured: 5 x 100 = "500 open"
  # for a 150-PR fixture, and the reader could not tell it from a real 500).
  *state=open*'&page=1 '*)
    js=""; i=0
    if [ "@O1@" -gt 0 ]; then
      js="{\"number\":$(( @PRN@ > 0 ? @PRN@ : 9000 )),\"state\":\"@PSTATE@\",\"head\":{\"sha\":\"@PRHEAD@\"}}"
      i=1
      while [ "$i" -lt "@O1@" ]; do js="$js,{\"number\":$(( 9100 + i )),\"state\":\"open\",\"head\":{\"sha\":\"dddddddddddddddddddddddddddddddddddddddd\"}}"; i=$(( i + 1 )); done
    fi
    cjq "[$js]" "$@"; exit 0 ;;
  *state=open*)
    js=""; i=0
    while [ "$i" -lt "@O2@" ]; do js="$js${js:+,}{\"number\":$(( 9200 + i )),\"state\":\"open\",\"head\":{\"sha\":\"eeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeee\"}}"; i=$(( i + 1 )); done
    cjq "[$js]" "$@"; exit 0 ;;
  # PAGE 2 HAS NOTHING: the real listing is paged, and a stub that re-served page 1 doubled every
  # count, which the reader cannot tell from a genuinely longer list (measured: it did).
  *state=closed*page=2*) exit 0 ;;
  *state=closed*)
    for i in $(seq 1 @L24@); do printf '%s\n' "$(( $(date +%s) - (i % 20) * 3600 ))"; done
    for i in $(seq 1 @P24@); do printf '%s\n' "$(( $(date +%s) - 86400 - (i % 20) * 3600 ))"; done
    exit 0 ;;
  *) exit 0 ;;
esac
STUB
  mv "$f.raw" "$f"
  chmod +x "$f"
}
# Install/uninstall the adapter the tested scripts actually resolve (see above).
lbgh_install() { mkdir -p "$O/gh-rest"; cp "$1" "$O/gh-rest/gh"; chmod +x "$O/gh-rest/gh"; }
lbgh_clear()   { rm -f "$O/gh-rest/gh"; rmdir "$O/gh-rest" 2>/dev/null || true; }
lbgh_shape "$TMP/lbgh-ok"      3  0   40 0
lbgh_shape "$TMP/lbgh-deep"   81  0   15 0
lbgh_shape "$TMP/lbgh-paged" 100 50  120 0
lbgh_shape "$TMP/lbgh-prior"  30  0   10 40
# A gh chain that cannot answer AT ALL (agent-infra#2320's shape): every read fails, so the ratio is
# UNREADABLE. It is its own file rather than a `lbgh_shape` marker because the shape stub dispatches
# on the ARGUMENTS, which never contain the word "broken".
printf '#!/usr/bin/env bash\nexit 1\n' > "$TMP/lbgh-broken"; chmod +x "$TMP/lbgh-broken"
lbgh_shape "$TMP/lbgh-p0"     81  0   15 0 "P0-blocker,harness" "crash on boot"
lbgh_shape "$TMP/lbgh-basered" 81 0   15 0 "bug" "main is red: lander.test.sh pipes"
lbgh_shape "$TMP/lbgh-nopr"    81  0   15 0 "bug" "a normal issue" 0
# A worktree whose origin names a real GitHub slug — the gate DERIVES the repo (there is no `LB_REPO`
# env over-ride on purpose: pointing it at an empty repo would be a bypass). No commits needed; the
# gate only reads `remote.origin.url`.
git init -q --bare -b main "$TMP/lb-origin.git" >/dev/null 2>&1
LBWT="$TMP/lbwt"; mkdir -p "$LBWT"
( cd "$LBWT" && git init -q . && git remote add origin https://github.com/daniel-ospina/agent-infra.git \
    && git config url."$TMP/lb-origin.git".insteadOf https://github.com/daniel-ospina/agent-infra.git \
    && git -c user.email=t@t -c user.name=t commit -q --allow-empty -m init && git checkout -q --detach ) >/dev/null 2>&1
# ⛔ THE LANE'S CWD MUST BE THE TARGET REPO (agent-infra#2724/#2694). lane.sh now asserts the
# worktree's origin against the repo it was dispatched for and REFUSES (72) when they disagree — the
# measured wrong-repo lane. These fixtures drive the GATE, not the repo check, so their cwd is a real
# checkout of the repo they name. A `cd "$TMP"` (a plain temp dir) would be the very defect the
# assertion exists to catch, and the suite would report gate regressions that are not regressions.
LANECWD="$TMP/lanecwd"; mkdir -p "$LANECWD"
( cd "$LANECWD" && git init -q . && git remote add origin https://github.com/daniel-ospina/agent-infra.git \
    && git config url."$TMP/lb-origin.git".insteadOf https://github.com/daniel-ospina/agent-infra.git \
    && git -c user.email=t@t -c user.name=t commit -q --allow-empty -m init && git checkout -q --detach ) >/dev/null 2>&1
# A SECOND fixture WITH A COMMIT (and therefore a branch name). `git rev-parse --abbrev-ref HEAD` is
# what the `prfix` evidence reads, and it fails on a repo with no commits — so the positive arm needs a
# tree a branch can be named in, while the negative arm must be a real "branch exists, no PR" case.
LBWT2="$TMP/lbwt2"; mkdir -p "$LBWT2"
( cd "$LBWT2" && git init -q . && git remote add origin https://github.com/daniel-ospina/agent-infra.git \
    && git config url."$TMP/lb-origin.git".insteadOf https://github.com/daniel-ospina/agent-infra.git \
    && git -c user.email=t@t -c user.name=t commit -q --allow-empty -m init && git checkout -q --detach ) >/dev/null 2>&1

# The AUTHORITATIVE stubs: exported functions (see the header). Each records that it answered, so a
# stub the tested script never resolved cannot pass as "stubbed".
GH_FUNC_MARK="$TMP/gh-func.mark"; DF_FUNC_MARK="$TMP/df-func.mark"; GH_LOG="$TMP/gh-calls.log"
: > "$GH_LOG"
# BOTH paths are exported: the tested scripts run under `set -u`, so a function referencing a
# non-exported variable ACROSS an exec boundary aborts with `unbound variable` — which reads as "the
# chain failed" and is the wrong reason for a red check.
export GH_FUNC_MARK DF_FUNC_MARK GH_LOG STUB_DISK_FULL
gh() {
  printf '%s\n' "$*" >> "$GH_LOG"; printf 'used\n' > "$GH_FUNC_MARK"
  # ⛔ A `gh` BASHLESS-FUNCTION OUTRANKS EVERY PATH LOOKUP, so it would SHADOW the box's own REST
  # adapter (`$O/gh-rest/gh`, which lane.sh/fix-one.sh prepend to PATH). The creation gate reads its
  # measurement through exactly that adapter (there is no env seam, by design — see §LB), so this
  # stub defers to one when it is installed, which is what a real box's PATH does too.
  if [ -x "${O:-}/gh-rest/gh" ]; then command "$O/gh-rest/gh" "$@"; return $?; fi
  return 0
}
df() {
  printf 'used\n' > "$DF_FUNC_MARK"
  if [ "${STUB_DISK_FULL:-0}" = "1" ]; then
    printf 'Filesystem 1024-blocks Used Available Capacity Mounted on\n/dev/stub 1000 999 1 100%% /\n'
    return 0
  fi
  command df "$@"   # `command` bypasses this function: the real reading, by absolute resolution
}
export -f gh df 2>/dev/null || true

# run_bounded <seconds> <command…> — runs a command under a watchdog and exposes BOUNDED_RC /
# BOUNDED_OUT. Needed because the PRE-CHANGE `chain-merge.sh` waits 90 x 60 s; without a bound this
# suite would hang instead of reporting the regression. 124 = it outlived the bound.
run_bounded() {
  local lim="$1"; shift
  local outp="$TMP/bounded.$$.out" pid i
  "$@" > "$outp" 2>&1 &
  pid=$!
  wait_bounded "$pid" "$lim"
  BOUNDED_OUT="$(cat "$outp" 2>/dev/null)"; rm -f "$outp"
}
# wait_bounded <pid> <seconds> — the watchdog on its own, for a background command that must be
# STARTED before the test does something else (the production race in §2a2).
wait_bounded() {
  local pid="$1" lim="$2" i=0
  while kill -0 "$pid" 2>/dev/null && [ "$i" -lt "$lim" ]; do sleep 1; i=$((i+1)); done
  if kill -0 "$pid" 2>/dev/null; then
    kill -9 "$pid" 2>/dev/null; wait "$pid" 2>/dev/null; BOUNDED_RC=124
  else
    wait "$pid" 2>/dev/null; BOUNDED_RC=$?
  fi
}

# ═══ §1 THE WRITER — `lane.sh` records the refusal, with the yield and the gate that fired ═══════
echo
echo "=== §1 the refusal becomes a durable record (state/capacity-refused-<N>) ==="
# The yield length is pinned to a non-default value so the check is not satisfied by the default.
LANE_YIELD=120
BEFORE="$(date +%s)"
( cd "$LANECWD" && O="$O" MAX_LOAD=0 DISK_MIN_FREE_MB=1 DISK_GATE_PATH="$TMP" \
    CAPACITY_YIELD_SECS=$LANE_YIELD bash "$LANE" --key-gate-off 7 feat/7-tm daniel-ospina/agent-infra ) > "$TMP/lane7.out" 2>&1
lrc=$?
AFTER="$(date +%s)"
REC="$O/state/capacity-refused-7"
{ [ "$lrc" -eq 75 ] && [ -f "$REC" ]; }; rc=$?
ck "a LOAD refusal (exit 75) writes state/capacity-refused-7" $rc

ep=""; until=""; gate=""
[ -f "$REC" ] && read -r ep until gate < "$REC"
{ [ -n "${ep:-}" ] && [ "$ep" -ge "$BEFORE" ] && [ "$ep" -le "$AFTER" ]; }; rc=$?
ck "field 1 is THIS refusal's epoch (${ep:-<none>} within [$BEFORE,$AFTER]) — the per-dispatch bound" $rc
[ "$(( ${until:-0} - ${ep:-0} ))" -eq "$LANE_YIELD" ]; rc=$?
ck "field 2 is field1 + CAPACITY_YIELD_SECS ($LANE_YIELD), not the 900 default" $rc
[ "${gate:-}" = "load" ]; rc=$?
ck "field 3 names the gate that actually fired ('load', got '${gate:-<none>}')" $rc
{ [ ! -s "$PI_LOG" ]; }; rc=$?
ck "no agent was started by the refused lane (the gate, not the record, did the refusing)" $rc
grep -q 'capacity transfer' <<<"$(cat "$O/logs/lane-7.log" 2>/dev/null)"; rc=$?
ck "the lane log states the transfer (an operator can see the release is coming)" $rc

# The DISK gate reports itself as 'disk': the two refusals have opposite remedies, so a record that
# said 'load' on a full filesystem would send the operator to wait for an event that cannot arrive.
rm -f "$DF_FUNC_MARK"
( cd "$LANECWD" && O="$O" MAX_LOAD=999999 DISK_MIN_FREE_MB=500 DISK_GATE_PATH="$TMP" STUB_DISK_FULL=1 \
    CAPACITY_YIELD_SECS=$LANE_YIELD bash "$LANE" --key-gate-off 8 feat/8-tm daniel-ospina/agent-infra ) > "$TMP/lane8.out" 2>&1
l8rc=$?
dgate=""
[ -f "$O/state/capacity-refused-8" ] && { read -r _d1 _d2 dgate < "$O/state/capacity-refused-8"; }
{ [ "$l8rc" -eq 77 ] && [ "${dgate:-}" = "disk" ]; }; rc=$?
ck "a DISK refusal (exit 77) records gate='disk' (rc=$l8rc, gate='${dgate:-<none>}')" $rc
# The disk reading must be the STUB's, not whatever `df` the box happens to have (the failure mode
# this override exists for: a PATH stub silently losing to /opt/homebrew or /usr/local).
{ [ -s "$DF_FUNC_MARK" ]; }; rc=$?
ck "  …and the exported df stub answered (not a real filesystem reading — a PATH stub loses to the scripts' PATH prepend)" $rc

# ── THE FORK REFUSAL IS CONSUMED AS `fork`, NOT BUCKETED AS `load` (review P1, agent-infra#2293) ──
# `spawn-gate.sh` gained a THIRD refusal code (73, fork) before the disk (77) and load (75) gates, and
# ⛔ 73, NOT 74: 74 is AGENT_LAND_BACKLOG (§LB below shares this file), and the two remedies are
# opposite — a shared code let `fork` and `land` refusals be labelled as each other, which is the
# instrument false positive both issues exist to delete. The batch's integration review caught it.
# `spawn-gate.sh`'s own comment states the contract this arm pins: "a caller that reads a fork refusal as a load
# refusal retries forever on a box that cannot start a process to retry with." Before this arm the
# writer folded every code except disk into `load`, so a fork refusal published the LOAD remedy and
# its remedy line said "load gate" — the two failures the issue names.
# Driven through the SHIPPED lane.sh: only the headroom SOURCE is faked (10 spare pids against the
# shipped 200 margin), by exporting the two capacity functions the gate consumes, so the gate, the
# refusal code, the record and the log line are all the real ones.
rm -f "$O/state/capacity-refused-17"
# ⛔ THE CREATION-BACK-PRESSURE GATE SITS ON THIS SAME PATH, AND A FAILED READ IS NOT AN OK (#2409,
# measured 2026-11-10). This arm sets `MAX_LOAD=999999`, so the only things ahead of the fork gate are
# the disk one (cleared) and the fork one — but BELOW them sits the land-backlog gate, which reads this
# repo's LIVE open-PR count and landing rate through the `$O/gh-rest/gh` adapter. With no adapter
# installed that read FAILS, the gate answers 74 (`UNREADABLE open-PR count` — correctly, a measurement
# that cannot be taken is never an OK), and the lane refused with `gate='land'` instead of `fork`:
# the arm measured a gate it does not name. The reading is therefore SUPPLIED as a box supplies it, the
# same `lbgh_install`/`lbgh_clear` pairing the stale-record arm and §LB already use. The gate still runs
# for real; only its measurement is a fixture. ⛔ It is supplied HERE and not to §1's load/disk arms
# above, deliberately: those sit ABOVE the creation gate and must be decided by the capacity gate —
# and on a box whose `keys.env` raises `MAX_LOAD` (the documented, credentials-file-authoritative
# reading) they fall through to the creation gate and red locally. Supplying it there too would let
# that box REACH A LIVE AGENT on an arm that is supposed to refuse, which is strictly worse than a
# local-only false red.
lbgh_install "$TMP/lbgh-ok"
( cd "$LANECWD"
  # shellcheck shell=bash
  cap_procs_pair_vars() { printf -v "$1" '%s' 15631; printf -v "$2" '%s' 15641; printf -v "$3" '%s' uid; }
  # ⛔ ALL THREE OF `SPAWN_GATE_CAP_NEEDS` MUST BE FAKED, OR NONE OF THEM ARE USED (#3231 follow-up,
  # measured 2026-11-10). `spawn-gate.sh` accepts a PRELOADED capacity module only when it provides
  # EVERY function in `SPAWN_GATE_CAP_NEEDS` (`cap_procs_pair_vars cap_h_for_vars cap_fork_probe`);
  # with one missing it falls through to the candidate walk and SOURCES a real `capacity.sh` over all
  # of them. `cap_fork_probe` was added to that set by #3231 (the fork floor reading its own
  # instrument), and this fixture was not updated — so the headroom override below was silently
  # DISCARDED, the gate read the box's real headroom, the fork gate passed, and the run fell through
  # to the LAND-BACKLOG gate on the live repo's PR count (rc=74 gate='land').
  # The probe is stubbed as `ok` and never decides anything here: the arithmetic arm refuses FIRST
  # (`headroom=10 < CAP_MIN_FORK_HEADROOM=200`), so the refusal below is still the arithmetic's — the
  # property this arm exists to pin — and a real two-fork probe would make the arm depend on the box.
  cap_fork_probe() { return 0; }
  cap_h_for_vars() {
    case "${1:-}" in ''|*[!0-9]*) return 1 ;; esac
    case "${2:-}" in ''|*[!0-9]*) return 1 ;; esac
    printf -v "$3" '%s' "$(( $2 - $1 ))"
  }
  export -f cap_procs_pair_vars cap_h_for_vars cap_fork_probe
  O="$O" MAX_LOAD=999999 DISK_MIN_FREE_MB=1 DISK_GATE_PATH="$TMP" CAPACITY_YIELD_SECS=$LANE_YIELD \
    bash "$LANE" --key-gate-off 17 feat/17-tm daniel-ospina/agent-infra
) > "$TMP/lane17.out" 2>&1
l17rc=$?
fgate=""
[ -f "$O/state/capacity-refused-17" ] && { read -r _fg1 _fg2 fgate < "$O/state/capacity-refused-17"; }
{ [ "$l17rc" -eq 73 ] && [ "${fgate:-}" = "fork" ]; }; rc=$?
ck "a FORK refusal (exit 73) records gate='fork', and is NOT bucketed as 'load' (rc=$l17rc, gate='${fgate:-<none>}')" $rc
L17LOG="$(cat "$O/logs/lane-17.log" 2>/dev/null)"
grep -q 'FORK gate refused' <<<"$L17LOG"; rc=$?
ck "  …and the lane log names the FORK remedy (restart or drain the box from outside), not a load wait" $rc
grep -q 'load gate refused' <<<"$L17LOG"; rc=$?
[ "$rc" -ne 0 ]; rc=$?
ck "  …and it is NOT reported as a load refusal — the remedies are opposite, and one of them cannot work" $rc
grep -q 'disk-gate' <<<"$L17LOG"; rc=$?
[ "$rc" -ne 0 ]; rc=$?
ck "  …and the disk gate never ran (fork is evaluated first, so the un-clearable cause is the one named)" $rc
lbgh_clear   # the creation-gate reading supplied for the fork arm is withdrawn here

# A lane that DOES run supersedes an old refusal: otherwise a later chain for the same issue could
# read the stale record. (The epoch bound already protects it; this keeps the state dir clean.)
#
# ⛔ THE `pi` OVERRIDE IS A BASH FUNCTION, PROVEN BEFORE IT IS RELIED ON. `lane.sh` prepends
# `/opt/homebrew/bin:/usr/local/bin` to PATH at its own start, so a PATH-ordered stub CANNOT win:
# measured while writing this file, §1c resolved the machine's REAL `pi` and ran a live agent for
# 98 s. An exported function is resolved before any PATH lookup, and the probe below proves the
# override reaches a bash child *before* lane.sh is launched — if it does not, the check is SKIPPED
# (loudly) rather than silently invoking whatever `pi` this box happens to have.
PI_FUNC_MARK="$TMP/pi-func.mark"
# ⛔ BOTH PATHS ARE EXPORTED: lane.sh runs with `set -u`, and the injected function references these
# two variables ACROSS an exec boundary, so a non-exported one aborts the agent with `unbound
# variable` — which reads as "the lane failed" and is the wrong reason for a red check.
export PI_FUNC_MARK PI_LOG
pi() { echo "RAN $*" >> "$PI_LOG"; printf 'used\n' > "$PI_FUNC_MARK"; return 0; }
export -f pi 2>/dev/null || true
rm -f "$PI_FUNC_MARK"
( pi probe ) >/dev/null 2>&1
if [ -e "$PI_FUNC_MARK" ]; then
  printf '1\t2\tload\n' > "$O/state/capacity-refused-9"
  # The creation gate's reading, supplied as a box supplies it (see the adapter fixtures above).
  lbgh_install "$TMP/lbgh-ok"
  ( cd "$LBWT" && O="$O" MAX_LOAD=999999 DISK_MIN_FREE_MB=1 DISK_GATE_PATH="$TMP" LANE_TIMEOUT=5 \
      bash "$LANE" --key-gate-off 9 feat/9-tm daniel-ospina/agent-infra ) > "$TMP/lane9.out" 2>&1
  l9rc=$?
  lbgh_clear
  { [ "$l9rc" -eq 0 ] && [ ! -f "$O/state/capacity-refused-9" ]; }; rc=$?
  ck "a lane that RAN clears a stale refusal record (rc=$l9rc, pi invoked=$([ -e "$PI_FUNC_MARK" ] && echo yes || echo no))" $rc
else
  echo "  ⚠️ SKIPPED: the export -f pi override did not reach a bash child, so lane.sh would resolve
              the machine's own pi. Not running a live agent from a regression suite."
fi

# A non-numeric issue id must not be turned into a path — lane.sh is also invoked by hand.
( cd "$LANECWD" && O="$O" MAX_LOAD=0 DISK_MIN_FREE_MB=1 DISK_GATE_PATH="$TMP" \
    bash "$LANE" --key-gate-off '../../escape' 'x' daniel-ospina/agent-infra ) > "$TMP/laneesc.out" 2>&1
esc_rc=$?
{ [ ! -e "$TMP/escape" ] && [ ! -e "$O/state/capacity-refused-../../escape" ]; }; rc=$?
ck "a non-numeric issue id writes no record and no path outside \$O/state (rc=$esc_rc)" $rc

# ═══ §2 THE AWAIT SIDE — `chain-merge.sh` stops waiting and RELEASES the cross-box claim ════════
echo
echo "=== §2 chain-merge.sh ends a wait that cannot succeed, and the claim is really released ==="
# A LOCAL bare repo stands in for the shared origin, so the release is a real fenced push and the
# suite stays hermetic (test-claims.sh talks to the live origin; this one must not need credentials).
git init -q --bare "$TMP/remote.git"
git -C "$TMP" init -q box
git -C "$TMP/box" remote add origin "$TMP/remote.git"
# The DEPLOYED layout: install.sh seeds `$O/claims.sh`, and `chain-merge.sh`'s release trap looks
# for the registry THERE (`CLAIMS_SH` defaults to `$O/claims.sh`) and no-ops when it is absent. A
# suite that acquired through the source path but left $O without the helper would report a
# release that never happened — the exact shape of a check that passes for the wrong reason.
cp "$CLAIMS" "$O/claims.sh"
acquire_claim() { # <issue> -> records the issue claim this "box" just pushed, for the trap to release
  # ⛔ NOT `CLAIM_REPO=… . claims.sh`: under `set -u` that assignment does not reach the sourced file
  # (measured: `CLAIM_REPO: unbound variable` at claims.sh's first `git -C "$CLAIM_REPO"`), so the
  # acquire failed and the release check below would have passed on a claim that never existed.
  (
    cd "$TMP/box" || return 1
    CLAIM_REPO="$TMP/box"; export CLAIM_REPO
    # shellcheck source=/dev/null
    . "$CLAIMS"
    claim_issue_acquire "" "$1" >/dev/null 2>&1
    claim_issue_record "$O" "$1" "${CLAIM_COMMIT:-}" >/dev/null 2>&1
    # The generation THIS box took, pinned at handover time — the value `dispatch-merge.sh` passes to
    # the chain it spawns. See `chain_gen` below for why the chain cannot read it itself.
    claim_issue_record_commit "$O" "$1" > "$TMP/gen-$1" 2>/dev/null
  )
}
# ⛔ THE GENERATION IS HANDED TO THE CHAIN, NEVER READ BY IT (agent-infra#1850's adversarial review,
# merged in from main while this suite existed). A chain that read `state/issueclaim-<N>` at START
# can capture the generation of a RE-ACQUIRE its own loop performed while it waited, and then delete
# the live holder's claim on exit. So `dispatch-merge.sh` passes `CHAIN_CLAIM_COMMIT` on the tmux
# command line — and a caller that does NOT pass it leaves the release a NO-OP (fail-closed, the
# claim runs to its lease). This suite drives the chain the way the DISPATCHER does, which is why
# §2 would otherwise report a release that the production shape performs and this shape skipped.
chain_gen() { cat "$TMP/gen-$1" 2>/dev/null; }
claim_refs() { git -C "$TMP/remote.git" for-each-ref --format='%(refname)' 2>/dev/null; }

# 2a — THE PRODUCTION ORDER, and the reason it is not the obvious one. `dispatch-merge.sh` spawns the
# LANE first and the CHAIN second, so the record is written BEFORE the chain reads its own start: the
# lane's refusal path is ~4 ms while the chain reaches `date +%s` ~8-15 ms after its fork. A record one
# second OLDER than the chain's start is therefore a NORMAL refusal — under load it is the common
# case — and a bare `epoch >= CHAIN_START` discards it and waits the whole timeout while holding the
# claim (round-1 review P1: silent, total, and exactly R8's defect for that dispatch).
acquire_claim 11
[ -n "$(claim_refs)" ]; rc=$?
ck "§2 setup: the issue claim exists on the remote before the chain runs" $rc
NOW="$(date +%s)"; EP=$(( NOW - 1 ))
printf '%s\t%s\t%s\n' "$EP" "$(( EP + 900 ))" "load" > "$O/state/capacity-refused-11"
run_bounded 20 env O="$O" CHAIN_POLLS=6 CHAIN_POLL_SECS=5 PATH="$PATH" \
  CHAIN_CLAIM_COMMIT="$(chain_gen 11)" \
  bash "$CHAIN" "$TMP/box" daniel-ospina/agent-infra 11 feat/11-tm
crc="$BOUNDED_RC"
[ "$crc" -eq 75 ]; rc=$?
ck "a refusal written 1s BEFORE the chain's start is still this dispatch's — exit 75 (got $crc; a bare epoch bound answers 124 here)" $rc
{ [ -z "$(claim_refs)" ]; }; rc=$?
ck "…and the FENCED release really deleted refs/claims/issue-11 from the remote" $rc
grep -q 'capacity transfer' <<<"$(cat "$O/logs/chain-11.log" 2>/dev/null)"; rc=$?
ck "the chain log names the transfer, so the release is attributable" $rc
# The handover is the mechanism the release above depends on, so it is pinned HERE as one claim: the
# dispatcher passes the generation, and it is the value the acquire wrote. Without this, a merge that
# dropped the handoff would leave every check above green on a shape production never uses.
DISPATCH_SH="$HERE/dispatch-merge.sh"
{ grep -q "CHAIN_CLAIM_COMMIT='\$chain_gen'" "$DISPATCH_SH" && [ -n "$(chain_gen 11)" ]; }; rc=$?
ck "dispatch-merge.sh HANDS the chain its claim generation (the release is not a shape only this suite uses)" $rc

# 2a2 — the OTHER half of the race: the chain is already alive when the lane writes the refusal. This
# is the sequence the suite never exercised, and the one an operator actually sees.
acquire_claim 15
[ -n "$(claim_refs)" ]; rc=$?
ck "§2a2 setup: issue 15 is claimed before the chain starts" $rc
rm -f "$O/state/capacity-refused-15"
( env O="$O" CHAIN_POLLS=6 CHAIN_POLL_SECS=5 PATH="$PATH" \
    CHAIN_CLAIM_COMMIT="$(chain_gen 15)" \
    bash "$CHAIN" "$TMP/box" daniel-ospina/agent-infra 15 feat/15-tm ) > /dev/null 2>&1 &
cpid=$!
sleep 1   # the chain has read CHAIN_START; the lane's refusal is now strictly NEWER than it
LIVE_EP="$(date +%s)"
printf '%s\t%s\t%s\n' "$LIVE_EP" "$(( LIVE_EP + 900 ))" "load" > "$O/state/capacity-refused-15"
wait_bounded "$cpid" 20
c15="$BOUNDED_RC"
[ "$c15" -eq 75 ]; rc=$?
ck "a refusal written while the chain is ALREADY waiting ends it with 75 (got $c15)" $rc
{ [ -z "$(claim_refs)" ]; }; rc=$?
ck "  …and issue 15's claim is released, so a peer can take it" $rc

# 2b — a STALE record from an EARLIER run must NOT end a live lane's wait. Releasing here would let a
# peer open a second lane for an issue that is still being worked: duplicate work, R4's failure.
# The slack that makes 2a safe is bounded by the record's OWN yield window, so a record that is older
# than its own stand-down is still rejected — and now SAYS SO, instead of looking like a slow lane.
STALE="$(date +%s)"; STALE_EP=$(( STALE - 3600 ))
printf '%s\t%s\t%s\n' "$STALE_EP" "$(( STALE + 3600 ))" "load" > "$O/state/capacity-refused-12"
BEFORE_S="$(date +%s)"
run_bounded 30 env O="$O" CHAIN_POLLS=2 CHAIN_POLL_SECS=1 PATH="$PATH" \
  bash "$CHAIN" "$TMP/box" daniel-ospina/agent-infra 12 feat/12-tm
c12="$BOUNDED_RC"; ELAPSED=$(( $(date +%s) - BEFORE_S ))
{ [ "$c12" -eq 1 ] && [ "$ELAPSED" -ge 2 ]; }; rc=$?
ck "a STALE refusal record does not end the wait (rc=$c12 after ${ELAPSED}s; the epoch bound holds)" $rc
grep -q 'no PR appeared' <<<"$(cat "$O/logs/chain-12.log" 2>/dev/null)"; rc=$?
ck "  …the log reports the ordinary timeout, not a transfer" $rc
grep -q 'NOT admitted as this dispatch' <<<"$(cat "$O/logs/chain-12.log" 2>/dev/null)"; rc=$?
ck "  …and names the discarded record, so a rejected refusal is not mistaken for a slow lane (the silent miss)" $rc

# 2b2 — the slack is bounded by the RECORD's window, not by the knob: a record whose own stand-down is
# 60s and whose epoch is 900s old is not this dispatch's even though 60s of slack is configured.
OLD_EP=$(( $(date +%s) - 900 ))
printf '%s\t%s\t%s\n' "$OLD_EP" "$(( OLD_EP + 60 ))" "load" > "$O/state/capacity-refused-16"
run_bounded 20 env O="$O" CHAIN_POLLS=2 CHAIN_POLL_SECS=1 PATH="$PATH" \
  bash "$CHAIN" "$TMP/box" daniel-ospina/agent-infra 16 feat/16-tm
c16="$BOUNDED_RC"
[ "$c16" -eq 1 ]; rc=$?
ck "a record older than ITS OWN yield window is not admitted, whatever the slack (rc=$c16)" $rc

# 2b3 — THE BOUNDARY (round-2 review P2). The slack is capped by the record's OWN yield window
# (`win = until - epoch`), and when the KNOB is at least that window the cap returns the window
# itself — `grace == win` — which does not bound the epoch rule, it CANCELS it: this box may not
# legitimately re-dispatch before `until`, so every legitimately-arriving chain has
# `ep <= CHAIN_START - win`, and `ep >= CHAIN_START - grace` then admits the single second
# `ep == CHAIN_START - win` — the record of the PREVIOUS dispatch. Reachable from the documented
# knobs alone (`CAPACITY_YIELD_SECS=60`, a plausible "one minute" tuning, under the default 60s
# slack), so it is not a corruption case. At that boundary the chain exits 75/77 and its EXIT trap
# releases `refs/claims/issue-<N>` while the NEW lane is running.
#
# ⛔ DRIVEN BY EXTRACTION (the §3 idiom), because the boundary is ONE SECOND wide: the chain reads
# its own `date +%s` after its fork, so an end-to-end run cannot place a record exactly on it — it
# would be a flaky check, which is worse than none. The function is `sed`-extracted from the
# SHIPPED `chain-merge.sh` (never re-implemented) and `CHAIN_START` is set explicitly, so the case
# is exact; the mutation control below is what proves the extraction still discriminates.
CG="$(sed -n '/^cap_refusal_gate()/,/^}/p' "$CHAIN")"
{ [ -n "$CG" ] && [ "$(printf '%s' "$CG" | wc -l | tr -d ' ')" -ge 8 ]; }; rc=$?
ck "cap_refusal_gate() is present in the shipped chain-merge.sh (extraction non-empty)" $rc
if [ -z "$CG" ]; then
  echo "  ⚠️ skipping the boundary checks — there is no function to drive"
else
  eval "$CG"
  T0=1000000000   # a FIXED clock: CHAIN_START is supplied by hand, so the boundary is exact
  cg_admits() {   # <issue> <ep> <until> <slack-knob> -> 0 iff admitted as this dispatch's
    printf '%s\t%s\t%s\n' "$2" "$3" "load" > "$O/state/capacity-refused-$1"
    N="$1" CHAIN_START="$T0" CAPACITY_REFUSAL_GRACE_SECS="$4" cap_refusal_gate >/dev/null 2>&1
  }
  # The harmful pairing: knob == the record's own stand-down (60 == 60), record at the first second
  # this box is allowed to re-dispatch (ep == CHAIN_START - 60).
  cg_admits 31 $(( T0 - 60 )) "$T0" 60; c=$?
  { [ "$c" -ne 0 ]; }; rc=$?
  ck "a record at ep == CHAIN_START - win is NOT admitted when the slack knob equals the window (knob 60 / win 60; rc=$c)" $rc
  # NON-VACUITY, built from the LIVE extraction: delete the clamp and the SAME record is admitted —
  # i.e. this check is red on the pre-fix shape, not merely green on the fixed one. A refactor that
  # re-expresses the clamp leaves the mutant identical to the shipped function, and THAT fails here
  # instead of silently greening (the control cannot rot into decoration).
  CGM="$(printf '%s\n' "$CG" | sed '/grace=\$(( win - 1 ))/d')"
  if [ "$CGM" != "$CG" ]; then
    ( eval "$CGM"; cg_admits 32 $(( T0 - 60 )) "$T0" 60; exit $? ); c=$?
    { [ "$c" -eq 0 ]; }; rc=$?
    ck "non-vacuity: WITHOUT the clamp the same record IS admitted (the pre-fix shape, rc=$c)" $rc
  else
    echo "  ❌ non-vacuity control could not be built (clamp line not found in the extraction)"
    FAIL=$((FAIL+1))
  fi
  # …and the clamp must not COST the ordering slack it exists to protect: 59s older than this
  # chain's start, inside its own 60s window, is a NORMAL refusal (§2a's shape).
  cg_admits 33 $(( T0 - 59 )) $(( T0 + 1 )) 60; c=$?
  { [ "$c" -eq 0 ]; }; rc=$?
  ck "  …while a record 1s younger than that boundary is still this dispatch's (the slack survives; rc=$c)" $rc
  # The shipped relation (60 < 900) is the ordinary case and must be untouched by the clamp.
  cg_admits 34 $(( T0 - 60 )) $(( T0 + 840 )) 60; c=$?
  { [ "$c" -eq 0 ]; }; rc=$?
  ck "the SHIPPED relation (slack 60 < win 900) still admits the ordering slack at 60s (rc=$c)" $rc
  # An incoherent pair buys NO slack and the clamp must not turn that into a negative one (which
  # would reject every record, including a genuine refusal at this very second).
  cg_admits 35 $(( T0 - 1 )) $(( T0 - 1 )) 60; c1=$?
  cg_admits 36 "$T0" "$T0" 60; c2=$?
  { [ "$c1" -ne 0 ] && [ "$c2" -eq 0 ]; }; rc=$?
  ck "an incoherent pair (win=0) keeps the strict bound: CHAIN_START-1 rejected, CHAIN_START admitted (rc=$c1/$c2)" $rc
fi

# 2c — fail-open: an UNREADABLE record is not evidence of a refusal.
printf 'not-a-number\tsoon\tload\n' > "$O/state/capacity-refused-13"
run_bounded 30 env O="$O" CHAIN_POLLS=2 CHAIN_POLL_SECS=1 PATH="$PATH" \
  bash "$CHAIN" "$TMP/box" daniel-ospina/agent-infra 13 feat/13-tm
c13="$BOUNDED_RC"
[ "$c13" -eq 1 ]; rc=$?
ck "a GARBLED refusal record is not a refusal (rc=$c13 — the wait runs as before)" $rc

# 2d — the wait's own bounds are validated: a zero/typo value must not collapse the loop into
# "no PR appeared" and release a claim under a lane that is still working. With the value repaired
# to 90 polls the chain is still waiting when the watchdog kills it, which is the correct outcome.
rm -f "$O/state/capacity-refused-14"
run_bounded 20 env O="$O" CHAIN_POLLS=abc CHAIN_POLL_SECS=0 PATH="$PATH" \
  bash "$CHAIN" "$TMP/box" daniel-ospina/agent-infra 14 feat/14-tm
c14="$BOUNDED_RC"
{ [ "$c14" -eq 124 ] && grep -q 'CHAIN_POLLS=.abc. is not a positive integer' <<<"$(cat "$O/logs/chain-14.log" 2>/dev/null)"; }; rc=$?
ck "a non-numeric CHAIN_POLLS is repaired to a real wait instead of collapsing it (rc=$c14 = still waiting)" $rc

# ═══ §3 THE RECLAIM SIDE — the refusing box stands down so a peer can win the CAS ══════════════
echo
echo "=== §3 orch-loop.sh will not re-claim an issue it just yielded to peers ==="
# EXTRACTED from the shipped controller (the test-gates.sh idiom): a re-implementation would pass on
# the pre-change tree, which is the vacuity this section exists to avoid.
ex() { sed -n "/^$1()/,/^}/p" "$ORCH"; }
YL="$(ex capacity_yield_live)"
{ [ -n "$YL" ] && [ "$(printf '%s' "$YL" | wc -l | tr -d ' ')" -ge 5 ]; }; rc=$?
ck "capacity_yield_live() is present in the shipped orch-loop.sh (extraction non-empty)" $rc
if [ -z "$YL" ]; then
  echo "  ⚠️ skipping the behavioural checks — there is no function to drive"
else
  eval "$YL"
  NOW="$(date +%s)"
  yck() { # yck <label> <issue> <expect: yield|dispatch>
    if capacity_yield_live "$2"; then got=yield; else got=dispatch; fi
    if [ "$got" = "$3" ]; then echo "  ✅ $1"; PASS=$((PASS+1))
    else echo "  ❌ $1 — expected $3, got $got (why='${CAPACITY_YIELD_WHY}')"; FAIL=$((FAIL+1)); fi
  }
  printf '%s\t%s\t%s\n' "$NOW" "$(( NOW + 600 ))" "load" > "$O/state/capacity-refused-21"
  yck "a LIVE yield -> this box skips it (a peer wins the CAS)" 21 yield
  { [ -n "$CAPACITY_YIELD_WHY" ] && grep -q 'gate=load' <<<"$CAPACITY_YIELD_WHY"; }; rc=$?
  ck "  …and names the gate for the log line (why='${CAPACITY_YIELD_WHY}')" $rc

  printf '%s\t%s\t%s\n' "$(( NOW - 700 ))" "$(( NOW - 100 ))" "disk" > "$O/state/capacity-refused-22"
  yck "an EXPIRED yield -> dispatch resumes (the box is not parked for ever)" 22 dispatch

  # Fail-open arms: none of these is evidence of a yield, and treating one as a yield would suppress
  # dispatch — the fleet-side idleness R8 removes, reintroduced by a corrupt byte.
  printf 'not-a-number\t%s\tload\n' "$(( NOW + 600 ))" > "$O/state/capacity-refused-23"
  yck "a NON-NUMERIC epoch is not a yield" 23 dispatch
  printf '%s\tnot-a-number\tload\n' "$NOW" > "$O/state/capacity-refused-24"
  yck "a NON-NUMERIC yield_until is not a yield" 24 dispatch
  printf '%s\t%s\tload\n' "$(( NOW + 600 ))" "$(( NOW + 60 ))" > "$O/state/capacity-refused-25"
  yck "an INCOHERENT pair (until <= epoch) is not a yield" 25 dispatch
  : > "$O/state/capacity-refused-26"
  yck "an EMPTY record is not a yield" 26 dispatch
  yck "a record that does not exist is not a yield" 27 dispatch
  yck "a NON-NUMERIC issue id is not a yield" '../../etc' dispatch
fi

# ── §4 the inventory: the three readers/writers exist exactly once ──────────────────────────────
echo
echo "=== §4 one definition of the record's format, named by every party that reads or writes it ==="
n="$(grep -c 'capacity-refused-' "$LANE" "$CHAIN" "$ORCH" 2>/dev/null | awk -F: '{s+=$2} END{print s+0}')"
[ "$n" -ge 3 ]; rc=$?
ck "lane.sh (writer), chain-merge.sh and orch-loop.sh (readers) all name the record ($n references)" $rc
grep -q 'CAPACITY_YIELD_SECS' "$LANE"; rc=$?
ck "the yield length is a named tunable, validated before it is used" $rc
{ grep -q 'capacity_yield_live "\$ISS"' "$ORCH"; }; rc=$?
ck "the controller CALLS the predicate in its dispatch loop (a defined-but-unused guard is inert)" $rc
# ⛔ THE SKIP MUST NOT CONSUME THE ITEM — and the CLAIM is the write that consumes it, not `.batch`.
# The first version of this check compared the yield line against the `dispatched.txt` skip and the
# `.batch` append only; the claim (`claim_issue_acquire`) sits BETWEEN them, so a regression that
# moved the yield block after the claim (claim TAKEN, then `continue`) stayed green while the box held
# `refs/claims/issue-<N>` for an issue it will never dispatch — the fleet-wide idleness R8 removes
# (round-1 review P2). The assertion is a function so it can be proved non-vacuous below.
yield_before_claim() { # <file> -> 0 iff the yield call is after the dispatched.txt skip and BEFORE the claim
  local f="$1" yl disp claim
  yl="$(grep -n 'capacity_yield_live "\$ISS"' "$f" | head -1 | cut -d: -f1)"
  disp="$(grep -n 'grep -qx "\$ISS" "\$O/dispatched.txt"' "$f" | head -1 | cut -d: -f1)"
  claim="$(grep -n 'claim_issue_acquire "" "\$ISS"' "$f" | head -1 | cut -d: -f1)"
  [ -n "$yl" ] && [ -n "$disp" ] && [ -n "$claim" ] && [ "$yl" -gt "$disp" ] && [ "$yl" -lt "$claim" ]
}
yield_before_claim "$ORCH"; rc=$?
ck "the yield check sits BEFORE the claim (not merely before .batch), so a yielded item is never consumed" $rc
# NON-VACUITY: the same assertion must FAIL on a controller where the yield block was moved AFTER the
# claim — the harmful shape. Built from the LIVE script (block location computed, never hardcoded), so
# this control keeps working when the controller is edited.
MUT="$TMP/orch-yield-after-claim.sh"
YL_START="$(grep -n 'if capacity_yield_live "\$ISS"' "$ORCH" | head -1 | cut -d: -f1)"
YL_END="$(awk -v s="$YL_START" 'NR>=s && /^      fi$/ {print NR; exit}' "$ORCH")"
CLAIM_AT="$(grep -n 'claim_issue_acquire "" "\$ISS"' "$ORCH" | head -1 | cut -d: -f1)"
if [ -n "$YL_START" ] && [ -n "$YL_END" ] && [ -n "$CLAIM_AT" ]; then
  awk -v s="$YL_START" -v e="$YL_END" -v c="$CLAIM_AT" '
    NR>=s && NR<=e { blk = blk $0 "\n"; next }
    { print; if (NR==c) printf "%s", blk }
  ' "$ORCH" > "$MUT"
  yield_before_claim "$MUT"; mrc=$?
  { [ "$mrc" -ne 0 ]; }; rc=$?
  ck "non-vacuity: the SAME assertion FAILS on a controller whose yield block sits after the claim ($MUT)" $rc
else
  echo "  ❌ non-vacuity control could not be built (yield block at ${YL_START:-?}..${YL_END:-?}, claim at ${CLAIM_AT:-?})"
  FAIL=$((FAIL+1))
fi

# ═══ §5 THE CYCLE'S OWN SENTENCE — a YIELDED backlog must not read as stillness (round-1 review
# P3, re-resolved against agent-infra#2040). A cycle in which every candidate is inside its yield
# window leaves `.batch` empty, so the controller printed `backlog empty queue=READ(3)` —
# self-contradictory on the one line an operator reads to answer "is there work?", and reachable on
# any loaded box for as long as the yield lasts.
#
# ⛔ THE MERGE WITH #2040 CHANGED THE MECHANISM, NOT THE INVARIANT. `[dispatch] backlog empty` is
# GONE — #2040 measured it printing `backlog empty queue=READ(223)` while 223 candidates had been
# read and every one was filtered away, so the SENTENCE itself was the defect and resurrecting it
# for the yield case would re-open it. The yield fact therefore rides the funnel that replaced it:
# `yields=<n>` on `dispatch_funnel`'s line, ADDITIVE (measured by this loop, never one of the
# refresh's reconciled buckets). §5 asserts the two properties that make that real: the note appears
# exactly when yields>0 (and is byte-absent when they are 0, so no other suite's parsing changes),
# and the loop actually COUNTS into it — a note nobody can make say `yields=1` is inert.
echo
echo "=== §5 the empty-batch funnel tells the truth when the candidates were yielded ==="
DF="$(ex dispatch_funnel)"
{ [ -n "$DF" ] && [ "$(printf '%s' "$DF" | wc -l | tr -d ' ')" -ge 5 ]; }; rc=$?
ck "dispatch_funnel() is present in the shipped orch-loop.sh (extraction non-empty)" $rc
if [ -z "$DF" ]; then
  echo "  ⚠️ skipping the behavioural checks — there is no function to drive"
else
  # Drive the shipped function against a FRESH funnel record, so the decomposition arm (not the
  # UNRECORDED/STALE arms) is the one under test.
  FD="$TMP/funnel-1909"; mkdir -p "$FD/state"
  # `dispatch_funnel` calls `is_num`, so the SHIPPED predicate is extracted too — never re-implemented
  # (a copy would pass on a broken tree, and an undefined one silently takes the STALE arm, which is
  # how the first draft of this section graded the wrong line).
  ISN="$(ex is_num)"
  { [ -n "$ISN" ]; }; rc=$?
  ck "is_num() is extracted from the same file, so the funnel is driven as shipped" $rc
  printf 'listed=3 judged=3 queued=0 collision=0 landed=0 unjudged=0 skipped_checked=0 skipped_dispatched=0 not_reached=3 limit=0 stop=limit reconciled=1 at=%s\n' "$(date +%s)" > "$FD/state/refresh-funnel"
  printf '1\n2\n3\n' > "$FD/candidates.txt"
  funnel() { ( O="$FD"; FUNNEL_MAX_AGE_MIN=30; eval "$DF"; eval "$ISN"; dispatch_funnel "$@" ); }
  BASE="$(funnel 0 'READ(3)')"
  # Negative direction: with no yields the line is UNCHANGED, so every other suite that parses the
  # funnel keeps working and "yields" cannot appear as a constant decoration.
  { [ -n "$BASE" ] && ! grep -q 'yields=' <<<"$BASE"; }; rc=$?
  ck "with NO yields the funnel line is unchanged — no 'yields=' decoration ('$BASE')" $rc
  # Positive direction: the note names the count AND retracts the emptiness reading, in words.
  SOME="$(funnel 0 'READ(3)' '' '' 4)"
  { grep -q 'yields=4' <<<"$SOME" && grep -q 'NOT "the fleet has nothing to do"' <<<"$SOME" && grep -q 'stood down by a GATE refusal' <<<"$SOME"; }; rc=$?
  ck "with yields the funnel line names them and retracts the emptiness reading ('$SOME')" $rc
  # …and it is ADDITIVE: the reconciled decomposition is untouched, so a yields note can never make
  # an UNRECONCILED funnel read as summed (the #2040 property this must not weaken). Driven on a
  # SEPARATE record the writer marked `reconciled=0`, because that is the state the claim is about.
  FD2="$TMP/funnel-1909-unrec"; mkdir -p "$FD2/state"
  printf 'listed=3 judged=3 queued=0 collision=0 landed=0 unjudged=0 skipped_checked=0 skipped_dispatched=0 not_reached=3 limit=0 stop=limit reconciled=0 at=%s\n' "$(date +%s)" > "$FD2/state/refresh-funnel"
  printf '1\n2\n3\n' > "$FD2/candidates.txt"
  UNREC="$( O="$FD2"; FUNNEL_MAX_AGE_MIN=30; eval "$DF"; eval "$ISN"; dispatch_funnel 0 'READ(3)' '' '' 4 )"
  { grep -q '3 candidates -> ' <<<"$UNREC" && grep -q 'UNRECONCILED' <<<"$UNREC" && grep -q 'yields=4' <<<"$UNREC"; }; rc=$?
  ck "  …the yields note is ADDITIVE, so an UNRECONCILED funnel still reads UNRECONCILED ('$UNREC')" $rc
  # A corrupt count must not silently UNDER-report (a `[ '' -gt 0 ]` is FALSE, which would hide real
  # yields — the same fail-open the reader-side cases refuse).
  BADY="$(funnel 0 'READ(3)' '' '' 'x9')"
  { [ -n "$BADY" ] && ! grep -q 'yields=' <<<"$BADY"; }; rc=$?
  ck "a non-numeric yield count is dropped, never rendered as 'yields=x9'" $rc
  # …and the counter is wired: the yield branch must INCREMENT it and hand it to the funnel, or the
  # note can only ever say 0.
  { grep -q 'Y=\$((Y+1))' "$ORCH" && grep -q 'dispatch_funnel 0 "\$(queue_state_token)" "" "" "\${Y:-0}"' "$ORCH"; }; rc=$?
  ck "  …and the dispatch loop counts yields into that line (a note nobody can make say 'yields=1' is inert)" $rc
fi

# ═══ §LB THE CREATION BACK-PRESSURE GATE (agent-infra#2409) ═════════════════════════════════════
# The measured shape this exists for (2026-10-23, REST, trailing 48h): agent-infra opened 73 PRs
# (1.52/h) and merged 25 (0.52/h) — 81 open, ratio 2.9:1 — while tortoise opened 131 and merged 115
# (1.1:1, 19 open). A box with free lane slots in front of that queue reads healthy and opens the
# 82nd PR. So run_agent measures `open` against the repo's OWN landing rate x the lead time we
# accept (Little's law, L = λW) before it starts a CREATION worker — every KIND except `fixer` and
# `reviewer`, a deny-list, so lane.sh and nonblocking-dispatch.sh's KIND=bg are both measured (never the
# fixer, whose product IS a push to an open PR, and never any merge path).
#
# ⛔ THE FOUR CASES BELOW ARE THE CONTRACT: over the ceiling holds; under it allows; an unreadable
# measurement HOLDS (a measurement we cannot read must never be the default that reads as OK); and a
# P0/base-red item is exempt BY EVIDENCE read from GitHub, because it REDUCES the backlog.
echo
echo "=== §LB creation back-pressure: land before you open (#2409) ==="
# Drives the SHIPPED function with a supplied reading (see lbgh_install).
lb_drive() { # <shape-file> <lead-hours> <min-ceiling>
  lbgh_install "$1"
  ( . "$HERE/spawn-gate.sh" >/dev/null 2>&1; land_backlog_verdict daniel-ospina/agent-infra "$2" "$3" )
}
lane_run() { # <shape-file> <issue> -> sets LANE_RC, never spawns a real agent
  lbgh_install "$1"
  ( cd "$LBWT" && O="$O" MAX_LOAD=999999 DISK_MIN_FREE_MB=1 DISK_GATE_PATH="$TMP" \
      CAPACITY_YIELD_SECS=$LANE_YIELD LANE_TIMEOUT=5 bash "$LANE" --key-gate-off "$2" "feat/$2-tm" daniel-ospina/agent-infra ) > "$TMP/lane-$2.out" 2>&1
  LANE_RC=$?
}
: > "$PI_LOG"; rm -f "$O/logs/lane-101.log" "$O/state/capacity-refused-101"
lane_run "$TMP/lbgh-deep" 101
{ [ "$LANE_RC" -eq 74 ] && [ ! -s "$PI_LOG" ]; }; rc=$?
ck "§LB over the ceiling: lane.sh HOLDS creation with exit 74 and spawns no agent (rc=$LANE_RC)" $rc
grep -q 'LAND-BACKLOG 81 open / 0.6 landings per hour' "$O/logs/lane-101.log"; rc=$?
ck "§LB …and the verdict is a NAMED state carrying the two measured numbers (81 open / 0.6 per hour)" $rc
grep -q 'NOT started: LAND-BACKLOG' "$O/logs/lane-101.log"; rc=$?
ck "§LB …and the lane log names it as LAND-BACKLOG, not as a load/disk capacity refusal" $rc
# ⛔ AND THE WRITER MUST NOT CALL IT A CAPACITY TRANSFER (review cycle 3, P2). The record line used to
# read "capacity transfer: yielded to peers" for every gate, so a `land` lane log carried that claim a
# few lines above its own "This is NOT a capacity refusal" — and an operator grepping the phrase found
# the false one first. Both HALVES are asserted: the load path still says it (a peer CAN clear a load
# refusal) and the land path does not.
{ ! grep -q 'capacity transfer' "$O/logs/lane-101.log" && grep -q 'does NOT free the item for a peer' "$O/logs/lane-101.log"; }; rc=$?
ck "§LB …and its stand-down line does NOT claim a capacity transfer (the backlog is repo-wide)" $rc
{ read -r _le _lu lblgate < "$O/state/capacity-refused-101" 2>/dev/null; [ "${lblgate:-}" = "land" ]; }; rc=$?
ck "§LB …and the durable refusal record carries gate='land' (got '${lblgate:-<none>}') so chain-merge stops waiting" $rc
# ⛔ THE YIELD STAYS GATE-INDEPENDENT, AND IT IS PINNED (review cycle 2, P2). A `land` refusal looks
# like it wants a short window (repo-wide: every box measures the same ratio), and that reasoning was
# REFUSED because README §7.2 records the opposite decision — reversing it belongs in that decision's
# own home, not in a lane's commit. This arm makes a future "optimization" of the window visible
# instead of silent. LANE_YIELD is passed in, so this cannot be satisfied by the 900 default.
[ "$(( ${_lu:-0} - ${_le:-0} ))" -eq "$LANE_YIELD" ]; rc=$?
ck "§LB …and its yield is the SAME gate-independent CAPACITY_YIELD_SECS ($LANE_YIELD), not a shortened land window" $rc

: > "$PI_LOG"; rm -f "$O/logs/lane-102.log"
lane_run "$TMP/lbgh-ok" 102
{ [ "$LANE_RC" -eq 0 ] && [ -s "$PI_LOG" ]; }; rc=$?
ck "§LB under the ceiling: the same lane RUNS (rc=$LANE_RC, agent invoked=$([ -s "$PI_LOG" ] && echo yes || echo no))" $rc

: > "$PI_LOG"; rm -f "$O/logs/lane-103.log"
lane_run "$TMP/lbgh-broken" 103
{ [ "$LANE_RC" -eq 74 ] && [ ! -s "$PI_LOG" ]; }; rc=$?
ck "§LB unreadable: HOLDS creation (rc=$LANE_RC) — a failed read never degrades to OK" $rc
grep -q 'REFUSED .*UNREADABLE' "$O/logs/lane-103.log"; rc=$?
ck "§LB …and it says UNREADABLE with the cause, not a silent pass" $rc
LC_ALL=C grep -q 'land-backlog\] OK' "$O/logs/lane-103.log" && rc=1 || rc=0
ck "§LB …and it never prints OK on that path (the state is one of three, never a default)" $rc

: > "$PI_LOG"; rm -f "$O/logs/lane-104.log"
lane_run "$TMP/lbgh-p0" 104
{ [ "$LANE_RC" -eq 0 ] && [ -s "$PI_LOG" ]; }; rc=$?
ck "§LB P0 BYPASS: a P0-blocker issue is started despite the same deep backlog (rc=$LANE_RC)" $rc
grep -q 'EXEMPT .*P0 work' "$O/logs/lane-104.log"; rc=$?
ck "§LB …and the exemption is NAMED in the log, not silent" $rc

: > "$PI_LOG"; rm -f "$O/logs/lane-105.log"
lane_run "$TMP/lbgh-basered" 105
{ [ "$LANE_RC" -eq 0 ] && [ -s "$PI_LOG" ]; }; rc=$?
ck "§LB BASE-RED BYPASS: a base-red repair is started too — landing it drains the queue (rc=$LANE_RC)" $rc

# ⛔ NO AMBIENT SEAM OPENS THE GATE (review cycle 1, P1 reproduced it). A first draft read the
# measuring binary from `LB_GH`; with a stub that printed `0` for the open listing the gate answered
# `OK 0 open / 0.0 landings per hour` on a repo with 82 open PRs. The variable is gone, and setting it
# must change nothing: the reading still comes from the box's REST adapter, which here is BROKEN.
: > "$PI_LOG"; rm -f "$O/logs/lane-107.log"
lbgh_install "$TMP/lbgh-broken"
( cd "$LBWT" && O="$O" MAX_LOAD=999999 DISK_MIN_FREE_MB=1 DISK_GATE_PATH="$TMP" LANE_TIMEOUT=5 \
    LB_GH="$TMP/lbgh-ok" bash "$LANE" --key-gate-off 107 feat/107-tm daniel-ospina/agent-infra ) > "$TMP/lane-107.out" 2>&1
l107rc=$?
{ [ "$l107rc" -eq 74 ] && [ ! -s "$PI_LOG" ]; }; rc=$?
ck "§LB an inherited LB_GH cannot open the gate (rc=$l107rc): the measurement is the box's own gh, and a dead one HOLDS" $rc

# ⛔ A BACKGROUND WORKER IS A CREATION WORKER TOO (review cycle 1, P2). `nonblocking-dispatch.sh`
# exports KIND=bg and calls the SAME run_agent; an allow-list on KIND=lane left it unmeasured.
lbgh_install "$TMP/lbgh-deep"
: > "$PI_LOG"
( O="$O" KIND=bg TAG=107 \
    bash -c '. "$1/spawn-gate.sh" >/dev/null 2>&1; \
             cp "$BRIEF_OK" "$2/bg.txt"; MAX_LOAD=999999 DISK_MIN_FREE_MB=1 DISK_GATE_PATH="$2" \
             run_agent 5 "$2/bg.log" "$2/bg.txt" "bg 107"' _ "$HERE" "$TMP" ) >/dev/null 2>&1
bgrc=$?
{ [ "$bgrc" -eq 74 ] && [ ! -s "$PI_LOG" ]; }; rc=$?
ck "§LB a KIND=bg (nonblocking-dispatch) creator IS gated (rc=$bgrc) - the gate is a deny-list, not KIND=lane" $rc

# ⛔ THE TWO RULES IN THE SIZING FUNCTION ARE MEASURED, NOT ASSERTED IN PROSE (review cycle 1, P3).
# (i) PAGING: 150 open served as 100 + 50 must read as 150. A one-page reader sees 100 and allows.
outpg="$(lb_drive "$TMP/lbgh-paged" 24 5)"; rpg=$?
{ [ "$rpg" -eq 1 ] && grep -q '^LAND-BACKLOG 150 open' <<<"$outpg"; }; rc=$?
ck "§LB the open count is PAGED (150 served as 100+50 reads as 150 open, not 100) ('$outpg')" $rc
# (ii) BEST OF TWO WINDOWS: 10 landings today, 40 yesterday, 30 open -> OK. A latest-window-only
# reader gets ceiling 10, holds, and would tighten the limit every time a bad day lowers throughput.
outpw="$(lb_drive "$TMP/lbgh-prior" 24 5)"; rpw=$?
{ [ "$rpw" -eq 0 ] && grep -q '^OK 30 open' <<<"$outpw"; }; rc=$?
ck "§LB lambda is the BEST of the two 24h windows (10 today / 40 yesterday -> ceiling 40 -> OK, not a hold) ('$outpw')" $rc

# ⛔ A FIXER IS NEVER GATED BY THIS. `fix-one.sh` runs with KIND=fixer and its product IS a push to an
# open PR, i.e. the drain. Driven, not grepped: a broken measurement must not stop it.
: > "$PI_LOG"
lbgh_install "$TMP/lbgh-broken"
( O="$O" KIND=fixer TAG=42 \
    bash -c '. "$1/spawn-gate.sh" >/dev/null 2>&1; \
             cp "$BRIEF_OK" "$2/p.txt"; MAX_LOAD=999999 DISK_MIN_FREE_MB=1 DISK_GATE_PATH="$2" \
             run_agent 5 "$2/fix.log" "$2/p.txt" "fixer 42"' _ "$HERE" "$TMP" ) >/dev/null 2>&1
frc=$?
{ [ "$frc" -eq 0 ] && [ -s "$PI_LOG" ]; }; rc=$?
ck "§LB a FIXER (KIND=fixer) is never held by the creation gate, even on a broken measurement (rc=$frc)" $rc
# …and it is structurally off every LANDING path, so a deep backlog cannot stop the work that drains it.
lb_on_landing=""
for f in orch-loop.sh merge-one.sh fix-one.sh dispatch-merge.sh chain-merge.sh; do
  grep -q 'land_backlog' "$HERE/$f" 2>/dev/null && lb_on_landing="$lb_on_landing $f"
done
[ -z "$lb_on_landing" ]; rc=$?
ck "§LB no landing/merge script references the gate (checked:$([ -n "$lb_on_landing" ] && echo "$lb_on_landing" || echo ' none, as intended'))" $rc
# ⛔ AND THE REPAIR INGRESSES THAT ARE NOT SHELL ARE COVERED TOO (review cycle 2, P1). The grep above
# proves nothing about `pr-doctor.py`, and that is exactly where the gate was refusing the drain: every
# PR repair goes through `nonblocking-dispatch.sh`, whose KIND was hardcoded `bg` — a CREATION label —
# so at the first hold the workers that rebase and fix the open PRs were refused. Assert the halves that
# make it a drain: pr-doctor DECLARES `prfix` on the spawn, and the gate PROVES it from GitHub.
{ grep -q '"prfix"' "$HERE/../pr-doctor.py" && grep -q 'land_backlog_open_pr_evidence' "$HERE/spawn-gate.sh"; }; rc=$?
ck "§LB pr-doctor's repair workers declare prfix, and the gate PROVES it (branch must have an open PR)" $rc
# ⛔ A DECLARED KIND IS NOT EVIDENCE (review cycle 4, P2-1). `prfix` arrives in an argv a LANE can type,
# so exempting it on the caller's word was a one-argument bypass: the reproduction started a worker on a
# repo 5.4x over its ceiling. It is now PROVEN from GitHub, and BOTH RULES ARE EXERCISED SEPARATELY
# (review cycle 5, P2-4: with one answer for every `pr list`, either rule could be broken in silence).
#   a) branch rule with the PR's head == this HEAD        -> EXEMPT, runs over the ceiling
#   b) branch rule whose head is a DIFFERENT sha, no commit match -> NOT exempt -> falls through
#   c) no proof at all, OVER the ceiling                  -> the backlog reason (not "unprovable")
#   d) no proof at all, UNDER the ceiling                 -> RUNS (it is measured, not held)
#   e) DETACHED worktree (a fork PR's shape), commit rule -> EXEMPT
LB2SHA="$(git -C "$LBWT2" rev-parse HEAD 2>/dev/null)"
# a) BRANCH rule: the PR named by this branch whose headRefOid IS this HEAD.
lbgh_shape "$TMP/lbgh-prfix-yes"    81 0 15 0 "bug" "a normal issue" 7 "$LB2SHA" open
# b) a branch NAME alone is not proof: the PR it names is at a DIFFERENT commit, and the listing
#    holds no PR at this HEAD either.
lbgh_shape "$TMP/lbgh-prfix-name"   81 0 15 0 "bug" "a normal issue" 7 "0123456789abcdef0123456789abcdef01234567" open
# a) the branch rule, tied to this HEAD
: > "$PI_LOG"; lbgh_install "$TMP/lbgh-prfix-yes"
( cd "$LBWT2" && O="$O" KIND=prfix TAG=78 \
    bash -c '. "$1/spawn-gate.sh" >/dev/null 2>&1; cp "$BRIEF_OK" "$2/pg.txt"; \
             MAX_LOAD=999999 DISK_MIN_FREE_MB=1 DISK_GATE_PATH="$2" \
             run_agent 5 "$2/pg.log" "$2/pg.txt" "prfix 78"' _ "$HERE" "$TMP" ) >/dev/null 2>&1
pgrc=$?
{ [ "$pgrc" -eq 0 ] && [ -s "$PI_LOG" ]; }; rc=$?
ck "§LB KIND=prfix with this worktree at an OPEN PR's head RUNS over the ceiling (rc=$pgrc) — repair is the drain" $rc
grep -q "EXEMPT.*KIND=prfix and this worktree is OPEN PR #7" "$TMP/pg.log"; rc=$?
ck "§LB …and the exemption NAMES the PR it proved, not a count or a bare 'yes'" $rc
# b) a branch NAME alone is not proof: the PR found by name is at a different commit
: > "$PI_LOG"; lbgh_install "$TMP/lbgh-prfix-name"
( cd "$LBWT2" && O="$O" KIND=prfix TAG=79 \
    bash -c '. "$1/spawn-gate.sh" >/dev/null 2>&1; cp "$BRIEF_OK" "$2/ph.txt"; \
             MAX_LOAD=999999 DISK_MIN_FREE_MB=1 DISK_GATE_PATH="$2" \
             run_agent 5 "$2/ph.log" "$2/ph.txt" "prfix 79"' _ "$HERE" "$TMP" ) >/dev/null 2>&1
phrc=$?
{ [ "$phrc" -eq 74 ] && [ ! -s "$PI_LOG" ]; }; rc=$?
ck "§LB …and a PR whose HEAD is NOT this worktree is not proof (rc=$phrc): the branch NAME alone does not exempt" $rc
grep -q 'KIND=prfix was declared but this worktree is not provably an OPEN PR' "$TMP/ph.log"; rc=$?
ck "§LB …and the log says it was not exempt and that the RATIO decided" $rc
grep -q 'LAND-BACKLOG' "$TMP/ph.log"; rc=$?
ck "§LB …and the reason reported is the BACKLOG, not an unprovable claim (the refusal a reader acts on)" $rc
# d) the same unprovable claim UNDER the ceiling RUNS — an unprovable kind is measured, not held
: > "$PI_LOG"; lbgh_install "$TMP/lbgh-ok"
( cd "$LBWT2" && O="$O" KIND=prfix TAG=80 \
    bash -c '. "$1/spawn-gate.sh" >/dev/null 2>&1; cp "$BRIEF_OK" "$2/pi.txt"; \
             MAX_LOAD=999999 DISK_MIN_FREE_MB=1 DISK_GATE_PATH="$2" \
             run_agent 5 "$2/pi.log" "$2/pi.txt" "prfix 80"' _ "$HERE" "$TMP" ) >/dev/null 2>&1
pirc=$?
# ⛔ THREE ASSERTIONS, not one: the spawn, the NOTE that records the failed proof, and the ABSENCE
# of an exemption. `lbgh-ok`'s listing answers a PR at a DIFFERENT head and its `pr list` names a PR
# whose headRefOid is not this HEAD, so the claim is genuinely unprovable — measured: with a shape
# that happened to prove via the commit rule this arm stayed green even with the fall-through reverted,
# i.e. it pinned nothing (review cycle 6, P2-4).
{ [ "$pirc" -eq 0 ] && [ -s "$PI_LOG" ]; }; rc=$?
ck "§LB …and unprovable prfix UNDER the ceiling RUNS (rc=$pirc) — a proof failure must not halt the drain on a healthy repo" $rc
grep -q 'NOTE.*not provably an OPEN PR' "$TMP/pi.log"; rc=$?
ck "§LB …and the failed proof is RECORDED (NOTE), so it is visible rather than assumed" $rc
{ ! grep -q 'EXEMPT' "$TMP/pi.log"; }; rc=$?
ck "§LB …and it was NOT exempted — it ran because the RATIO allowed it, which is the distinction" $rc
# e) a DETACHED worktree is a FORK PR's shape: only the commit rule can answer, and it must
git -C "$LBWT2" worktree add -q --detach "$TMP/lbdet" HEAD >/dev/null 2>&1
# e) the COMMIT rule: a detached (fork-shape) worktree, where only the listing can answer. The
#    listing's first object IS this head; the branch rule cannot apply (HEAD is detached).
lbgh_shape "$TMP/lbgh-prfix-fork" 81 0 15 0 "bug" "a normal issue" 9 "$(git -C "$LBWT2" rev-parse HEAD 2>/dev/null)" open
# f) …and the SAME listing with that object CLOSED must NOT exempt: dropping the gate's
#    `select(.state=="open")` would let a commit on `main` prove itself via the MERGED PR that
#    introduced it (measured), so this shape is the arm that makes the select load-bearing.
lbgh_shape "$TMP/lbgh-prfix-closed" 81 0 15 0 "bug" "a normal issue" 9 "$(git -C "$LBWT2" rev-parse HEAD 2>/dev/null)" closed
: > "$PI_LOG"; lbgh_install "$TMP/lbgh-prfix-fork"
( cd "$TMP/lbdet" && O="$O" KIND=prfix TAG=81 \
    bash -c '. "$1/spawn-gate.sh" >/dev/null 2>&1; cp "$BRIEF_OK" "$2/pk.txt"; \
             MAX_LOAD=999999 DISK_MIN_FREE_MB=1 DISK_GATE_PATH="$2" \
             run_agent 5 "$2/pk.log" "$2/pk.txt" "prfix 81"' _ "$HERE" "$TMP" ) >/dev/null 2>&1
pkrc=$?
{ [ "$pkrc" -eq 0 ] && [ -s "$PI_LOG" ] && grep -q 'OPEN PR #9' "$TMP/pk.log"; }; rc=$?
ck "§LB …and a DETACHED (fork-shape) worktree is proven by its COMMIT (rc=$pkrc) — the rule that keeps fork repairs running" $rc
# f) the SAME listing, same head sha, but the PR is CLOSED — the gate's `select(.state=="open")` is
#    load-bearing (a commit on `main` otherwise "proves" itself via the MERGED PR that introduced it).
: > "$PI_LOG"; lbgh_install "$TMP/lbgh-prfix-closed"
( cd "$TMP/lbdet" && O="$O" KIND=prfix TAG=82 \
    bash -c '. "$1/spawn-gate.sh" >/dev/null 2>&1; cp "$BRIEF_OK" "$2/pl.txt"; \
             MAX_LOAD=999999 DISK_MIN_FREE_MB=1 DISK_GATE_PATH="$2" \
             run_agent 5 "$2/pl.log" "$2/pl.txt" "prfix 82"' _ "$HERE" "$TMP" ) >/dev/null 2>&1
plrc=$?
{ [ "$plrc" -eq 74 ] && [ ! -s "$PI_LOG" ]; }; rc=$?
ck "§LB …and a CLOSED PR at this head does NOT exempt (rc=$plrc): the state select is load-bearing" $rc
# c) no proof and over the ceiling — the arm that keeps the bypass shut
: > "$PI_LOG"; lbgh_install "$TMP/lbgh-nopr"
( cd "$LBWT2" && O="$O" KIND=prfix TAG=77 \
    bash -c '. "$1/spawn-gate.sh" >/dev/null 2>&1; cp "$BRIEF_OK" "$2/pf.txt"; \
             MAX_LOAD=999999 DISK_MIN_FREE_MB=1 DISK_GATE_PATH="$2" \
             run_agent 5 "$2/pf.log" "$2/pf.txt" "prfix 77"' _ "$HERE" "$TMP" ) >/dev/null 2>&1
pfrc=$?
{ [ "$pfrc" -eq 74 ] && [ ! -s "$PI_LOG" ]; }; rc=$?
ck "§LB KIND=prfix with NO provable open PR and a deep backlog is HELD (rc=$pfrc) — a declared kind cannot switch the gate off" $rc
# …and the declaration reaches the dispatcher as an ARGUMENT, not an ambient `KIND`.
{ grep -q 'str(SPAWN_TIMEOUT_S), "prfix"' "$HERE/../pr-doctor.py"; }; rc=$?
ck "§LB …and it travels as the dispatcher's ARGV (a lane cannot set it), not as an inherited KIND" $rc
# The dispatcher must also REFUSE an invented kind: the exempt set is what the gate switches on, so a
# free-text kind would let a caller name itself out of the gate.
{ grep -q 'bg|prfix)' "$HERE/nonblocking-dispatch.sh" && grep -q 'is not bg or prfix' "$HERE/nonblocking-dispatch.sh"; }; rc=$?
ck "§LB …and nonblocking-dispatch.sh only accepts bg|prfix — an invented kind is a usage error, not an exemption" $rc

# …and the AWAIT side maps `land` to its own exit code and its own words, because the remedy is not a
# capacity transfer: no peer box can clear a repo-wide backlog.
acquire_claim 106
NOW2="$(date +%s)"; EP2=$(( NOW2 - 1 ))
printf '%s\t%s\t%s\n' "$EP2" "$(( EP2 + 900 ))" "land" > "$O/state/capacity-refused-106"
run_bounded 20 env O="$O" CHAIN_POLLS=6 CHAIN_POLL_SECS=5 PATH="$PATH" \
  CHAIN_CLAIM_COMMIT="$(chain_gen 106)" \
  bash "$CHAIN" "$TMP/box" daniel-ospina/agent-infra 106 feat/106-tm
{ [ "$BOUNDED_RC" -eq 74 ]; }; rc=$?
ck "§LB chain-merge.sh maps a 'land' record to exit 74 (got $BOUNDED_RC) — not 75, not a 90-minute wait" $rc
grep -q 'land-backlog: lane-106' "$O/logs/chain-106.log"; rc=$?
ck "§LB …and says it is NOT a capacity transfer (the remedy is to land, not to wait for a peer)" $rc

# ⛔ AND THE KEY REFUSAL HAS ITS OWN CODE AND ITS OWN WORDS (agent-infra#3331, review round 3 P2). The key
# gate refuses BEFORE the agent, so the record is the ONLY thing that stops the chain waiting 90 minutes
# while holding refs/claims/issue-<N> — and an unnamed gate word is folded to `load` by
# `cap_refusal_gate`, so the operator would be told to wait for load on a box whose credential never
# arrives. Driven end to end: a `key` record must exit 82, must NOT read as load, and must name the
# credential remedy. `acquire_claim` at a fresh issue number so the release path is the real one.
acquire_claim 108
NOW3="$(date +%s)"; EP3=$(( NOW3 - 1 ))
printf '%s\t%s\t%s\n' "$EP3" "$(( EP3 + 900 ))" "key" > "$O/state/capacity-refused-108"
run_bounded 20 env O="$O" CHAIN_POLLS=6 CHAIN_POLL_SECS=5 PATH="$PATH" \
  CHAIN_CLAIM_COMMIT="$(chain_gen 108)" \
  bash "$CHAIN" "$TMP/box" daniel-ospina/agent-infra 108 feat/108-tm
{ [ "$BOUNDED_RC" -eq 82 ]; }; rc=$?
ck "§LB chain-merge.sh maps a 'key' record to exit 82 (got $BOUNDED_RC) — not 75, not a 90-minute wait" $rc
grep -q 'credential refusal: lane-108' "$O/logs/chain-108.log"; rc=$?
ck "§LB …and names the CREDENTIAL remedy (not a load wait) — 'credential refusal' present in the chain log" $rc
grep -q 'refused at the load gate' "$O/logs/chain-108.log"; rc=$?
[ "$rc" -ne 0 ]; rc=$?
ck "§LB …and does NOT report it as a load refusal (the two remedies are mutually exclusive)" $rc
KEY_GATE_REFUSED_DECL="$(sed -n 's/^KEY_GATE_REFUSED=//p' "$HERE/key-gate.sh" | head -1)"
[ "${KEY_GATE_REFUSED_DECL:-}" = "82" ]; rc=$?
ck "§LB …and the code the chain reports is the gate's OWN declared constant (key-gate.sh KEY_GATE_REFUSED='${KEY_GATE_REFUSED_DECL:-<none>}')" $rc
# …and a `mem` record (the SPAWN gate's memory refusal, agent-infra#2387) maps to ITS code — 81, not
# 75. This is the arm that catches a `mem` falling through the default: the classification is right
# either way (a memory refusal IS a capacity transfer, unlike `land`), but a `load` label sends the
# operator to watch a 1-min average that will never move while lanes are OOM-killed — the exact
# wrong-cause class the `disk`/`land` arms above exist to remove.
acquire_claim 107
NOW3="$(date +%s)"; EP3=$(( NOW3 - 1 ))
printf '%s\t%s\t%s\n' "$EP3" "$(( EP3 + 900 ))" "mem" > "$O/state/capacity-refused-107"
run_bounded 20 env O="$O" CHAIN_POLLS=6 CHAIN_POLL_SECS=5 PATH="$PATH" \
  CHAIN_CLAIM_COMMIT="$(chain_gen 107)" \
  bash "$CHAIN" "$TMP/box" daniel-ospina/agent-infra 107 feat/107-tm
{ [ "$BOUNDED_RC" -eq "${AGENT_MEM_REFUSED:-81}" ]; }; rc=$?
ck "§LB chain-merge.sh maps a 'mem' record to exit 81 (got $BOUNDED_RC) — not 75, not the load remedy" $rc
grep -q 'refused at the mem gate' "$O/logs/chain-107.log"; rc=$?
ck "§LB …and NAMES the memory gate, not the load one (the load wording is not universal)" $rc

# ── the POST-MERGE-ONE reporting arms (#2387 review P3) ──────────────────────────────────────
# The arms above cover the refusal RECORD (the lane's own path). This one covers the other place a
# refusal reaches an operator: merge-one.sh exits 81 on a memory refusal and 75 on a load one, and
# this block used to test `rc = 75` only — so a memory refusal propagated the right code and said
# NOTHING, on the very path (a chain with no controller running) the line exists to cover.
# $O/merge-one.sh is a stub that exits the code under test; `gh pr list` fabricates a PR so the chain
# reaches the merge step at all.
mkdir -p "$TMP/bin-pr"
cat > "$TMP/bin-pr/gh" <<'STUB'
#!/usr/bin/env bash
case "${1:-} ${2:-}" in "pr list") printf '2591\n' ;; esac
exit 0
STUB
chmod +x "$TMP/bin-pr/gh"
# ⛔ A FRESH ISSUE NUMBER PER ITERATION, AND ITS REFUSAL RECORD CLEARED FIRST (this arm was silently
# short-circuited by main's `key` arm above, which writes `state/capacity-refused-108` for the SAME
# issue): `chain-merge.sh` reads that record, sees `gate=key`, and exits 82 BEFORE ever reaching the
# stubbed merge-one.sh — so both iterations reported `exit 82` and neither drove its subject. Measured
# at BOUNDED_RC=82 for the 81 AND the 75 arm, with "credential refusal: lane-108" as the chain's line.
# The issue number is therefore offset from the `key` arm's 108, and the record removed defensively.
_issue=109
for _pair in "${AGENT_MEM_REFUSED:-81}:MEMORY" "75:load"; do
  _code="${_pair%%:*}"; _word="${_pair##*:}"
  cat > "$O/merge-one.sh" <<STUB
#!/usr/bin/env bash
exit $_code
STUB
  chmod +x "$O/merge-one.sh"
  rm -f "$O/state/capacity-refused-$_issue"
  acquire_claim "$_issue"
  # ⛔ THE TWO WAITS MUST BE PINNED, OR THE ARM NEVER REACHES ITS SUBJECT (measured: BOUNDED_RC=124,
  # both iterations). `chain-merge.sh:300` defaults `LANE_PHASE_GRACE=90` and `LANE_HANDOFF_WAIT=1800`,
  # and this rig writes no merge-phase marker, so the chain sat out the FULL 90s grace waiting for a
  # lane that does not exist while `run_bounded 30` killed it at 30 — the arm reported "the post-merge
  # step does not name the code" over a chain that had never executed the post-merge step. The sibling
  # suite pins both for exactly this reason (`chain-merge-verdict.test.sh:252`).
  run_bounded 30 env O="$O" CHAIN_POLLS=2 CHAIN_POLL_SECS=1 PATH="$TMP/bin-pr:$PATH" \
    LANE_PHASE_GRACE=0 LANE_HANDOFF_WAIT=2 CHAIN_CLAIM_COMMIT="$(chain_gen $_issue)" \
    bash "$CHAIN" "$TMP/box" daniel-ospina/agent-infra "$_issue" feat/$_issue-tm
  { [ "$BOUNDED_RC" -eq "$_code" ] && grep -q "reviewer NOT started (${_word}" "$O/logs/chain-$_issue.log"; }; rc=$?
  ck "§LB a merge-one rc=$_code is NAMED as the $_word gate refusal (exit $BOUNDED_RC) — the post-merge step reports what the code means" $rc
  # ⛔ AND THE MEMORY ARM MUST NOT BORROW THE LOAD REMEDY: a memory floor does not clear when the box
  # quietens, and telling an operator to watch a 1-min average is the false-cause class #2387 exists
  # for. Read from THIS pass's log, before the next iteration overwrites it.
  if [ "$_code" = "${AGENT_MEM_REFUSED:-81}" ]; then
    grep -q 'will NOT clear by waiting for load' "$O/logs/chain-$_issue.log"; rc=$?
    ck "§LB …and the memory line says it will NOT clear by waiting for load (the two remedies differ)" $rc
  fi
  _issue=$(( _issue + 1 ))
done
rm -f "$O/merge-one.sh"

# ── the derivation, driven directly, so the SIZING RULE is a measurement and not a slogan ──
# Little's law in practice: L_max = λW. 40 landings/24h with a 24h lead budget allows 40 open; with a
# 48h budget it allows 80. A fixed count could not tell agent-infra (0.6/h) from tortoise (2.6/h).
lbgh_shape "$TMP/lbgh-40"     40 0 40 0
lbgh_shape "$TMP/lbgh-81of40" 81 0 40 0
out24="$(lb_drive "$TMP/lbgh-40" 24 5)"; rc24=$?
out48="$(lb_drive "$TMP/lbgh-40" 48 5)"; rc48=$?
out41="$(lb_drive "$TMP/lbgh-81of40" 24 5)"; rc41=$?
{ [ "$rc24" -eq 0 ] && [ "$rc48" -eq 0 ] && [ "$rc41" -eq 1 ]; }; rc=$?
ck "§LB sizing is Little's law: 40 open against λ=1.7/h is OK at a 24h and a 48h budget, and 81 is LAND-BACKLOG ('$out24' / '$out41')" $rc
outmin="$(lb_drive "$TMP/lbgh-broken" 24 5)"; rcm=$?
{ [ "$rcm" -eq 2 ] && grep -q '^UNREADABLE' <<<"$outmin"; }; rc=$?
ck "§LB an unreadable ratio returns 2 (hold) and the line STARTS with UNREADABLE — the three states are exhaustive" $rc


# ═══ §SC THE STALE-CHECKOUT REFUSAL IS NOT A CAPACITY REFUSAL (agent-infra#3932) ═════════════
# This change's review, P1-2: the refusal was fixed at the SPAWN GATE (its remedy said "do NOT assume a
# peer is current") and left on code 71 everywhere else — and 71 is the code every reader treats as a
# property of THIS box, i.e. an item a PEER should take (`lane.sh` mints `state/capacity-refused-<N>`
# from it, `orch-loop.sh::capacity_yield_live` stands this box down). In the measured fleet shape —
# EVERY cell 496-7093 commits behind — that is exactly the circulation the PR exists to stop: the item
# travels to peers that refuse identically and is never built. So the lane log read "repair this box's
# pi/extension set or its provider credential ... or dispatch the issue to another box" for a refusal
# whose only remedy is to advance the checkout. Driven end-to-end through the REAL lane.sh with a stub
# probe (the same `CELL_PREFLIGHT_SH` seam `spawn-gate.sh` exposes), so this is the production path.
echo
echo "=== §SC stale checkout: its own code, and no claim a peer can clear it (#3932) ==="
cat > "$TMP/fake-stale-probe.sh" <<'FP'
#!/usr/bin/env bash
printf '[cell-lane-preflight] LANE_CAPABILITY=refused why=stale-code host=x answered_ms=900 attempts=1 bound=45s repo=tortoise behind=542 max_behind=50\n'
exit 3
FP
chmod +x "$TMP/fake-stale-probe.sh"
: > "$PI_LOG"; rm -f "$O/logs/lane-120.log" "$O/state/capacity-refused-120"
lbgh_install "$TMP/lbgh-ok"
( cd "$LBWT" && O="$O" MAX_LOAD=999999 DISK_MIN_FREE_MB=1 DISK_GATE_PATH="$TMP" LANE_TIMEOUT=5 \
    LANE_PREFLIGHT=1 CELL_PREFLIGHT_SH="$TMP/fake-stale-probe.sh" \
    bash "$LANE" --key-gate-off 120 feat/120-tm daniel-ospina/agent-infra ) > "$TMP/lane-120.out" 2>&1
s120rc=$?
{ [ "$s120rc" -eq 85 ] && [ ! -s "$PI_LOG" ]; }; rc=$?
ck "§SC a stale-code refusal exits its OWN code 85 and starts NO agent (rc=$s120rc)" $rc
grep -q 'NOT started: STALE-CODE' "$O/logs/lane-120.log"; rc=$?
ck "§SC …and the lane log names STALE-CODE rather than the capability text" $rc
{ ! grep -q 'or dispatch the issue to another box' "$O/logs/lane-120.log"; }; rc=$?
ck "§SC …and does NOT hand the item to a peer, which is the circulation this PR exists to stop" $rc
# ⛔ AND THE REMEDY FOLLOWS THE ARTIFACT MEASURED, NOT THE PATH THIS READER HAPPENS TO BE (#3932's review,
# P2-4). The probe measures the checkout named by its caller: on the LANE path that is the lane's own base
# worktree, on the FIXER path it is a worktree on the PR BRANCH. Both emit the SAME refusal, so a reader
# that publishes one unconditional instruction is wrong on one of them — and the base instruction ("cut
# the worktree from origin/main") is DESTRUCTIVE on a PR branch. The row above removes the peer hand-off;
# this one removes the re-cut, and requires the branch-shaped remedy to be present so the line cannot
# simply drop the instruction and leave the operator with a number.
grep -q 'merge origin/main' "$O/logs/lane-120.log"; rc=$?
ck "§SC …and its remedy carries the PR-BRANCH shape (integrate origin/main), which is what the fixer path measures" $rc
{ ! grep -q 'then cut the worktree from origin/main' "$O/logs/lane-120.log"; }; rc=$?
ck "§SC …and no longer publishes the unconditional RE-CUT, which discards a fixer's PR (review P2-4)" $rc
{ ! grep -q 'capacity transfer' "$O/logs/lane-120.log" && grep -q 'does NOT free the item for a peer' "$O/logs/lane-120.log"; }; rc=$?
ck "§SC …and its stand-down line does not claim a capacity transfer" $rc
{ read -r _se _su sgate < "$O/state/capacity-refused-120" 2>/dev/null; [ "${sgate:-}" = "stale" ]; }; rc=$?
ck "§SC …and the durable record carries gate='stale' (got '${sgate:-<none>}'), so chain-merge stops waiting and the controller publishes the checkout remedy" $rc
# ⛔ AND THE CHAIN MUST STILL STOP (a PR cannot appear until the checkout is advanced) — under the gate's OWN
# code, so the caller publishing it never has to guess which of two gates refused.
( cd "$TMP" && O="$O" CHAIN_POLLS=1 CHAIN_POLL_SECS=1 \
    bash "$CHAIN" "$LBWT" daniel-ospina/agent-infra 120 fix/120-tm ) >/dev/null 2>&1; schain=$?
[ "$schain" -eq 85 ]; rc=$?
ck "§SC chain-merge stops the wait with the SAME code 85, not a normalised 75/71 (rc=$schain)" $rc
# ⛔ AND THE THIRD READER MUST NAME THE REMEDY TOO (review of 92ec5cd67, P2-1). `cap_refusal_gate`
# gained its `stale` arm while the message dispatcher below it did not, so `gate=stale` took the
# generic `else` and the CHAIN — the reader whose whole job is to report the remedy — told the operator
# "a peer with capacity can claim it": the circulation this change removes everywhere else. The row
# above discards the chain's output, so that mutant was green; these two read the chain's own log.
CLOG="$O/logs/chain-120.log"
grep -q 'stale checkout:' "$CLOG" 2>/dev/null; rc=$?
ck "§SC …and the chain's own message names the stale refusal instead of the generic capacity arm" $rc
{ ! grep -qi 'peer with capacity can claim it' "$CLOG" 2>/dev/null; }; rc=$?
ck "§SC …and the chain does NOT hand the item to a peer either, so all three readers agree" $rc
rm -f "$O/state/capacity-refused-120"

echo
echo "=== §4416 chain-merge.sh narrates all reviewer spawn-gate refusal codes ==="
_cm_case="$(awk '/^case "\$rc" in/{f=1} f{print} f && /^esac$/{exit}' "$CHAIN")"
_cm_ok=1
for _cm_code in 71 73 75 77 78 80 81 83 85 87 127; do
  if ! grep -qE "(^|[[:space:]|])${_cm_code}([[:space:]|)]|$)" <<<"$_cm_case"; then
    _cm_ok=0
    echo "      missing chain-merge.sh narration for reviewer exit code $_cm_code"
  fi
done
ck "§4416 chain-merge.sh narrates reviewer refusal codes 71/73/75/77/78/80/81/83/85/87/127" $([ "$_cm_ok" = "1" ] && echo 0 || echo 1)

echo
echo "───────────────────────────────────────"
echo "  passed: $PASS   failed: $FAIL"
[ "$FAIL" -eq 0 ] || exit 1
exit 0
