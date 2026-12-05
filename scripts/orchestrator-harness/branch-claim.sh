#!/usr/bin/env bash
# branch-claim.sh — single-owner enforcement for BATCH BRANCHES (agent-infra#3328).
#
# THE LOSS THIS EXISTS TO STOP (measured 2026-11-03). A live peer pushed `f8842dc7e` onto
# `integration/land-batch-2` at 01:48:47Z — 43 minutes after two reviewers signed `004d5afa4`, after
# the 377-test suite ran, and after the record was minted. The push moved the head, so:
#   • the rail correctly HELD ("the reviewed+recorded+suited head is no longer the branch head");
#   • the per-PR `concurrency` group (`cancel-in-progress: true`) CANCELLED run 41557371710 in flight;
#   • ELEVEN jobs that had already gone GREEN were discarded with the run.
# None of that is recoverable by `gh run rerun --failed` — a cancelled run is not a failed one, and a
# QUEUED job may never be "marked" green. So the fix cannot be at the re-run layer; the branch must be
# SINGLE-OWNER, which is what this file enforces.
#
# ⛔ IT EXTENDS `claims.sh`, IT DOES NOT ADD A REGISTRY. The lock is `refs/claims/branch-<slug>` —
# the same atomic push-CAS, the same lease-as-data, the same fencing, the same reaper that every PR,
# head and issue claim already uses. What is new here is only the KEYING (`branch-<slug>`) and the
# PUSH BOUNDARY (the guard below).
#
# THE THREE COMMANDS THAT MATTER
#   acquire <branch> [ttl]   take the branch for this checkout. Writes the fencing token to
#                            $CLAIM_BRANCH_STATE_DIR/branchclaim-branch-<slug>.
#   release <branch>         give it up (fenced: a stale holder cannot release a peer's claim).
#   guard <branch>           rc 0 = PUSH MAY PROCEED, non-zero = REFUSE. This is the boundary; the
#                            pre-push hook calls it, and so may any wrapper.
#
# WHY A PRE-PUSH HOOK AND NOT A WORKFLOW. A `concurrency:` block cannot express "only the owner may
# move this branch" — it can only decide, after the fact, which of two runs to throw away. GitHub has
# no per-branch writer ACL short of rulesets on a paid plan, and the batch branch is written by lanes
# on this fleet. The hook runs BEFORE the object is sent, so the stray push never becomes a head move
# and the green run is never superseded. It is a client-side boundary: honest by construction for our
# own lanes (every push goes through this checkout), and the claim ref is the server-visible record
# that a peer can be told about even if it bypassed the hook.
#
# ⛔ SCOPE IS BY KIND, NOT BY NAME (agent-infra#4260). The gate covers EVERY branch a lane can write;
# what it excludes is the SHARED TRUNK (`main`/`master`), which is not any lane's branch, and tags /
# the claim refs, which never reach this code at all because they are not `refs/heads/*`
# (`cmd_hook_ref` skips any ref that is not a branch).
# ⛔ WHY THE OLD PREFIX ALLOWLIST WAS REMOVED RATHER THAN WIDENED. It defaulted to
# `integration/* fix/* rescue/*`, so a push to `feat/*`, `pr-go/*`, `design/*`, `scope/*` or `…-tm` was
# never inspected — and MEASURED on daniel-ospina/tortoise 2026-11-26/27, **6 of 10 open PRs were on
# prefixes the guard never looked at** (`fix/*` 4, `feat/*` 5, `pr-go/*` 1). There was never a reason a
# `feat/*` branch was safe from two writers and a `fix/*` one was not: lanes write both, with the same
# scripts. Widening the list to the prefixes seen that week would reproduce the defect one new prefix
# later — the list was a record of which branch shapes the FIRST incident happened to use.
# ⛔ SO THE DEFAULT IS NOW INCLUDE-EVERYTHING, AND ONLY AN EXPLICIT EXCLUSION CAN EVADE IT. A prefix
# added after today (a new `…/` shape, a repo-specific convention) is in scope by construction; the
# only way a branch escapes is a line in BRANCH_CLAIM_EXCLUDE_PATTERN, which is reviewable, tiny, and
# holds TRUNK NAMES (a kind), never a lane's prefixes.
# ⛔ AND THE COST IS BOUNDED FOR THE **UNCLAIMED** ARM ONLY — NOT FOR THE FAIL-CLOSED ONES (review F2,
# MEASURED against `claims.sh`). This comment used to say covering a prefix "costs a lane that does not
# claim nothing at all", which its own called function refutes: `claim_branch_guard` refuses on FIVE
# arms that fire BEFORE ownership is ever decided — `registry-unreadable` (rc 2, `ls-remote` failed),
# `claim-unreadable` (rc 2), `clock-unreadable` (rc 2), `lease-unreadable` (rc 1) and
# `claim-expired-unreclaimed` (rc 1) — and the hook refuses on ANY non-zero (`branch-claim-hook.sh`).
# So the honest statement of the blast radius is: **a box whose claim registry cannot be read refuses
# EVERY push to EVERY non-trunk branch on that box** — where the old three-prefix default refused three
# prefixes. Two of the three causes are TRANSIENT and clear on their own (a DNS/network blip, a
# git/`gh` outage). The third is NOT (review P3): `claims.sh` hardcodes the remote name `origin`, so a
# checkout whose remote is named otherwise refuses every such push PERMANENTLY — "until it clears" was
# the wrong bound for it, and the remedy is a one-liner rather than a wait: `git remote rename <name>
# origin`. Fail-closed is the intended polarity and stays; the cost is stated here, in
# `docs/ops/dispatch-inventory.md` §3.1 and in the README, because a change shipped on a sentence its
# own callee contradicts is the false-PASS class this repo keeps paying for.
# ⛔ HOOKS ARE PER REPOSITORY, NOT PER WORKTREE (measured: `git rev-parse --git-path hooks` in a linked
# worktree resolves the COMMON hooks dir; `git-worktree(1)` — "sharing everything except per-worktree
# files such as HEAD, index"). So one `install-hook` arms every worktree of that repo on that box,
# which is why the blast radius above is a BOX-wide statement and not a checkout-local one.
# `BRANCH_CLAIM_PATTERN` is kept as the include seam (default `*`), so a consumer repo that genuinely
# needs a narrower surface can still say so — it just cannot do it by accident.
#
# ⛔ THE SCOPE IS NOT `integration/*` ALONE (agent-infra#3696, P0). #3328 closed this loss for BATCH
# branches; #3696 measured the SAME loss on a PR BRANCH: two lanes wrote tortoise PR #11385 for ~6 h
# and produced **11 superseded heads and zero landings**, because each writer's push invalidated the
# other's head-bound review attestation. The scope below only decides which branches the GUARD looks
# at — a branch nobody claimed still pushes freely (case 1: an unclaimed branch is never refused), so
# covering the PR-branch prefixes costs nothing to a lane that does not claim, and refuses only a
# STRAY push on top of a live owner.
# ⛔ AND THE SCOPE NOW *READS* THE FIXER'S WHOLE TERRITORY, WHICH IS THE POINT (review P2: this block
# used to claim the opposite, and its old sentences were falsified by the default twenty lines above —
# a change shipped on a comment its own callee contradicts is the false-PASS class this repo keeps
# paying for). The fixer/merge loops also work on `design/…`, `scope/…` and `…-tm` / `…-cap` heads, and
# `fix-one.sh` acquires the claim for whatever branch it was handed — the ACQUIRE is
# pattern-independent. With the include-everything default (`*`, minus the trunk) those heads are IN
# scope, so a peer's stray push onto one of them is REFUSED, not waved through (`branch-claim.test.sh`
# case 14 pins `design/4260-scope-arm` and `scope/4260-scope-arm`). That is what makes the acquire being
# pattern-independent correct rather than merely broad: the key and the guard cover the same set.
set -u

SELF_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
# ⛔ THE RUNNING FILE'S OWN PATH, AND IT IS THE SUBJECT OF EVERY GENERATION COMPARE (review P1, MEASURED).
# `SELF_DIR/branch-claim.sh` is a path BESIDE this script, which is the same file only when the script is
# invoked under its shipped name. Run the same bytes as `…/verifier-copy.sh` (a vendored/versioned copy —
# `docs/ops/dispatch-inventory.md` §5 contemplates consumer-repo copies — or an operator's saved copy) and
# that path does not exist, so the compare was SKIPPED and `_crc` kept its initialised `0` — which the
# arms read as "the two files ARE the same". The verdict was `HOOK-OK` at rc 0 over a gate nobody
# compared, and rc 0 is what `install-hook` and `cloud-cell-doctor.sh` take as "this install verified" /
# "hook armed in $REPO". The subject is therefore THIS file, resolved once, by the same rule `SELF_DIR`
# uses (so a relative invocation cannot be re-resolved against a cwd that has since moved).
SELF_FILE="$SELF_DIR/${BASH_SOURCE[0]##*/}"
# The path a HUMAN is told to re-run, which is not always the compare's subject: a verifier run from a
# pipe or a device (`$SELF_FILE` not a regular file) is a legitimate rc-2 ABSTENTION, and a remedy that
# interpolated it would hand the operator a command that BLOCKS (measured: `bash <fifo> install-hook`
# waits on an unwritable FIFO) — the same "a string naming an artifact the reader cannot use" class the
# verdicts below are about, one level down. Regular file → the running copy (right for a renamed tree);
# otherwise the shipped-name path beside this verifier.
# ⛔ THE REMEDY IS A COMMAND ONLY WHEN THERE IS A FILE TO NAME (residual R1 of agent-infra#4325).
# `SELF_HINT` used to fall back to `$SELF_DIR/branch-claim.sh` UNCONDITIONALLY, so a verifier run from a
# pipe or a device over a directory with no shipped-name copy printed `reinstall: bash <a path that does
# not exist> install-hook` — a remedy that fails for the reason the reader was sent to it. And the
# fallback line itself was unpinned: deleting it left every suite green, because the fifo row only ever
# ran with a real `branch-claim.sh` beside it. Two shapes, two answers:
#   a regular running file  -> name it (right for a renamed/vendored tree)
#   else a shipped-name copy beside it -> name that
#   neither                 -> say so in PROSE; a command naming nothing is worse than the instruction
SELF_HINT="$SELF_FILE"
[ -f "$SELF_HINT" ] || SELF_HINT=""
if [ -z "$SELF_HINT" ] && [ -f "$SELF_DIR/branch-claim.sh" ]; then SELF_HINT="$SELF_DIR/branch-claim.sh"; fi
if [ -n "$SELF_HINT" ]; then
  SELF_REMEDY="reinstall: bash $SELF_HINT install-hook"
  SELF_RECHECK="bash $SELF_HINT check-hook"
else
  SELF_REMEDY="reinstall by running install-hook from a checkout that carries this verifier (no readable copy of it was found here to name)"
  SELF_RECHECK="$SELF_REMEDY"
fi
# ⛔ ONE TRANSFORM, TWO CALLERS, AND THEY MUST AGREE BY CONSTRUCTION (agent-infra#4324). `install-hook`
# substitutes this text for the hook template's `@BC@`, and `check_hook_report`'s HOOK-STALE arm renders
# the SAME template with the SAME text — if the two ever disagreed, every CORRECT install would be
# reported HOOK-STALE. So there is one function and no second copy of the rule.
# The value lands inside a SINGLE-QUOTED assignment (`bcz='@BC@'`), a context the shell does not expand.
# The only byte special there is `'`, which CLOSES the string and becomes `'\''`; the result is then
# escaped for the `s|…|…|g` replacement it is delivered through, where `\`, `|` and `&` are special.
# A value the transform cannot express (a newline makes `sed`'s replacement invalid) returns non-zero so
# every caller fails CLOSED and LOUD rather than writing a hook that names a gate nobody can run.
bc_template_escape() { # <path> -> text safe inside bcz='<here>' AND as a sed replacement; rc 1 on failure
  local e
  # ⛔ A NEWLINE IS REFUSED HERE, NOT LEFT TO `sed` (review cycle 2, N1 — MEASURED). The first version
  # relied on the render's `sed` rejecting a multi-line replacement, which is true only for a newline in
  # the MIDDLE of the value: `$( )` strips a TRAILING one, so `…/gate.sh` + `\n` became a shorter, real-
  # looking path, the render SUCCEEDED, and the install replaced an armed hook with one naming a gate the
  # installer never verified — the caller's contract ("fail CLOSED and LOUD") was false for exactly the
  # byte the comment promised. The check is on the VALUE, so every caller inherits it.
  case "${1:-}" in *$'\n'*) return 1 ;; esac
  e="$(printf '%s' "${1:-}" | sed "s/'/'\\\\''/g" 2>/dev/null)" || return 1
  printf '%s' "$e" | sed 's/[\\|&]/\\&/g' 2>/dev/null
}
# shellcheck source=claims.sh
. "$SELF_DIR/claims.sh" || { echo "branch-claim: cannot load claims.sh from $SELF_DIR" >&2; exit 2; }

BRANCH_CLAIM_PATTERN="${BRANCH_CLAIM_PATTERN:-*}"
# The trunk is excluded BY KIND: it is the one branch that is everybody's, so a claim on it would be a
# fleet-wide push block rather than single-ownership. Extend the list in a consumer repo if its trunk is
# named otherwise; never put a LANE's prefix here (that is the defect #4260 removed).
BRANCH_CLAIM_EXCLUDE_PATTERN="${BRANCH_CLAIM_EXCLUDE_PATTERN:-main master}"

die2() { printf 'branch-claim: %s\n' "$*" >&2; exit 2; }

# ── WHICH REPO THE CLAIM LIVES IN ──────────────────────────────────────────────────────────────
# ⛔ THE WORK TREE THE COMMAND RUNS IN WINS, ALWAYS. A batch claim is ownership of a CHECKOUT's push
# rights, so the repo is the one this process is standing in. `CLAIM_REPO` is only a fallback for a
# caller outside any work tree (a controller that has already cd'd home, or a systemd timer).
# Measured, and the reason this ordering is explicit rather than "CLAIM_REPO if set": an ambient
# `CLAIM_REPO` — which the fleet harness exports for the controller's own claims — reached this CLI
# whenever a test or a lane did not override it, so EVERY acquire/release/guard read a different
# registry from the checkout being pushed. That is not a hypothetical: it made this suite's first
# runs report "unclaimed" over a live claim, i.e. the exact bypass the guard exists to prevent.
claim_repo_init() {
  local top
  top="$(git rev-parse --show-toplevel 2>/dev/null)" || top=""
  if [ -z "$top" ]; then top="${CLAIM_REPO:-}"; fi
  [ -n "$top" ] || die2 "not inside a git work tree and CLAIM_REPO is unset — cannot read the claim registry"
  CLAIM_REPO="$top"
  export CLAIM_REPO
}
# ⛔ THE GUARD READS THE CHECKOUT IT IS RUNNING IN, NOT AN INHERITED `CLAIM_REPO`. A pre-push hook
# fires inside the checkout being pushed; `CLAIM_REPO` may name a different repo entirely (the
# harness exports it for the CONTROLLER's claims), and trusting it made every hook in this suite read
# the wrong registry and report "unclaimed" over a live claim — measured. Ownership is a property of
# the checkout doing the push, so that is what is resolved here; CLAIM_REPO is only a fallback for a
# caller outside any work tree.
claim_repo_init_local() {
  local top
  top="$(git rev-parse --show-toplevel 2>/dev/null)" || top=""
  if [ -z "$top" ]; then top="${CLAIM_REPO:-}"; fi
  [ -n "$top" ] || die2 "not inside a git work tree and CLAIM_REPO is unset — cannot read the claim registry"
  CLAIM_REPO="$top"
  export CLAIM_REPO
}

# branch_matches_pattern <branch> [<pattern-list>] — the glob match, in one place.
# ⛔ PATHNAME EXPANSION IS DISABLED FOR THE SPLIT (review P2, MEASURED). `for pat in $VAR` runs
# `$VAR` through word-splitting **and then pathname expansion**, so a checkout that happens to contain a
# top-level `integration/` or `fix/` DIRECTORY rewrote the pattern list into that directory's entries
# (measured: `PAT=[integration/sub]` instead of `integration/*`) — after which the branch matched
# nothing and the gate refused nothing. It fails OPEN, it fails silently, and it fails exactly for the
# branch class the gate exists to refuse. `set -f` is the one-token fix; it is scoped to this function
# so nothing else in the script inherits it.
branch_matches_pattern() {
  # ⛔ AN EXPLICITLY EMPTY LIST MUST MEAN EMPTY, NOT "FALL BACK TO THE INCLUDE LIST" (review P2,
  # verified from the source and unreachable only by accident). With `${2:-…}` a caller passing `""`
  # — an empty `BRANCH_CLAIM_EXCLUDE_PATTERN` someone exported to turn exclusions OFF — fell back to
  # `$BRANCH_CLAIM_PATTERN`, i.e. `*`, which matches EVERY branch: `branch_in_scope` then answered "out
  # of scope" for the whole tree and the gate refused nothing, silently. Today only the `:-` default on
  # `BRANCH_CLAIM_EXCLUDE_PATTERN`'s assignment keeps an empty value from reaching here (cited by NAME,
  # not by line — a line number in this file rots every time an arm above it is added, and this PR moved
  # it twice), so the function must not depend on a caller's defaulting to
  # stay fail-closed: `${2-…}` (`-`, not `:-`) makes an empty argument an empty list.
  local br="${1:-}" list="${2-$BRANCH_CLAIM_PATTERN}" pat _had_f=0
  case "$-" in *f*) _had_f=1 ;; esac
  set -f
  for pat in $list; do
    # shellcheck disable=SC2254  # the glob is the point
    case "$br" in $pat) [ "$_had_f" -eq 0 ] && set +f; return 0 ;; esac
  done
  [ "$_had_f" -eq 0 ] && set +f
  return 1
}

# branch_in_scope <branch> — the SCOPE decision, in one place: IN by kind, unless the name is the
# shared trunk. ⛔ `hook-ref` IS THE ONLY CONSUMER (residual R2 of agent-infra#4325, MEASURED): an
# earlier version of this sentence said "the guard and the hook helper share this one predicate", and the
# `guard` verb does NOT consult it — `guard` goes straight to `claim_branch_guard`, so `guard main` refuses
# a CLAIMED trunk while `hook-ref refs/heads/main` allows it. Both behaviours are correct (the guard is
# asked about one explicit branch and does not need to re-decide scope), but the sentence told a reader
# the opposite and invited them to "fix" one of the two into agreement.
# What the predicate DOES guarantee is that the gate a push runs and the gate's own `hook-ref` entry
# cannot disagree about what is gated (a gate whose own helper uses a different rule than the gate is the
# false PASS this repo has shipped before). `check-hook` deliberately does NOT re-decide scope — it
# byte-compares the gate that would run, which is the stronger check (a narrowed scope in that file is a
# byte difference, whatever the predicate says).
branch_in_scope() {
  local br="${1:-}"
  [ -n "$br" ] || return 1
  branch_matches_pattern "$br" "$BRANCH_CLAIM_PATTERN" || return 1
  branch_matches_pattern "$br" "$BRANCH_CLAIM_EXCLUDE_PATTERN" && return 1
  return 0
}

usage() {
  cat <<'EOF'
usage: branch-claim.sh <command> [args]

  acquire <branch> [ttl]   take the branch claim for this checkout (writes the fencing token)
  release <branch>         release this checkout's claim (fenced)
  status <branch>          print "holder<TAB>lease_until"; rc=1 when unclaimed
  guard <branch>           rc 0 = push may proceed; 1 = refused (held by a peer); 2 = registry unreadable
  install-hook [--force]   install the pre-push hook that calls `guard` into this repo's hooks dir, then
                           VERIFY it (the write is not the proof)
  check-hook [<repo>]      verify the hook installed in THIS checkout (or in <repo> when one is named):
                           present, executable, ours, its gate path resolves, it parses, AND both the
                           hook and the gate it would RUN are THIS tree's bytes (a present hook from an
                           older generation is a named fault, not a pass). rc 0 = OK, 1 = a named fault,
                           2 = cannot
                           verify (the compare itself could not run). Prints one verdict line
                           (`HOOK-OK ...` / `HOOK-FAIL ...` / `HOOK-UNVERIFIED ...`), so a clock
                           can run it on every box and a reader can tell WHICH box fails and why
  hook-ref <ref>           (hook helper) guard the branch named by a full refs/heads/... ref

env:
  BRANCH_CLAIM_PATTERN          which branches the guard INSPECTS (default `*` — every branch, by kind)
  BRANCH_CLAIM_EXCLUDE_PATTERN  trunk names the guard SKIPS (default `main master`)
  BRANCH_CLAIM_BIN              explicit path to this script for the hook (the installer bakes one)

PROVING COVERAGE. `check-hook` answers "is the gate armed in THIS checkout?". It is a per-box
question, so the fleet runs it on every cell (`cloud-cell-doctor.sh` hygiene) instead of installing
once and hoping: an unenforced claim is a claim, and a hook present on one box of five is exactly the
state #4260 measured (6 of 10 open PRs outside the gate, no merge landed in 5.2 h).
EOF
}

cmd_acquire() {
  local br="${1:-}" ttl="${2:-}" rc=0
  [ -n "$br" ] || die2 "acquire: branch required"
  claim_repo_init
  claim_branch_acquire "$CLAIM_REPO" "$br" ${ttl:+"$ttl"} || rc=$?
  if [ "$rc" -eq 0 ]; then
    local file
    file="$(claim_branch_record "$(claim_branch_token_path "$br")" "$br" "$CLAIM_COMMIT")" \
      || die2 "acquired $br but could NOT write its fencing token — refuse to push until this is fixed (a push without its token cannot be told apart from a stray one)"
    printf 'HELD branch=%s holder=%s lease_until=%s ref=%s token_file=%s\n' \
      "$br" "${CLAIM_OWNER:-$(claim_owner)}" "$(printf '%s' "$CLAIM_RESULT" | sed -n 's/.*lease_until=\([0-9]*\).*/\1/p')" "$CLAIM_REF" "$file"
    return 0
  fi
  printf 'REFUSED %s\n' "$CLAIM_RESULT"
  return "$rc"
}

cmd_release() {
  local br="${1:-}" own file
  [ -n "$br" ] || die2 "release: branch required"
  claim_repo_init
  file="$(claim_branch_token_path "$br")"
  local tok rec
  tok="$(claim_branch_token "$file")" || tok=""
  rec="${tok%%$'\t'*}"; own="${tok##*$'\t'}"
  [ "$rec" = "$br" ] || own=""
  if [ -z "$own" ]; then
    printf 'REFUSED no fencing token for %s in %s — this checkout does not hold that claim\n' "$br" "$file"
    return 1
  fi
  if claim_branch_release "$CLAIM_REPO" "$br" "$own"; then
    claim_branch_forget "$file"
    printf 'RELEASED branch=%s (%s)\n' "$br" "$CLAIM_RESULT"
    return 0
  fi
  printf 'REFUSED %s\n' "$CLAIM_RESULT"
  return 1
}

cmd_status() {
  local br="${1:-}" out
  [ -n "$br" ] || die2 "status: branch required"
  claim_repo_init
  if out="$(claim_branch_status "$CLAIM_REPO" "$br")"; then
    printf '%s\n' "$out"; return 0
  fi
  printf 'UNCLAIMED branch=%s\n' "$br"; return 1
}

cmd_guard() {
  local br="${1:-}" rc
  [ -n "$br" ] || die2 "guard: branch required"
  claim_repo_init_local
  # ⛔ `rc=$?` AFTER AN `if` IS ALWAYS 0 — the `fi` of an `if` with no `else` returns the status of
  # the last executed command, and when the condition fails that is the empty `then` branch. Measured
  # here: the guard printed a correct REFUSED line and exited 0, so the hook would have let the push
  # through with a scary message on stderr. `|| rc=$?` cannot be swallowed that way.
  rc=0
  # `claim_branch_guard` already echoes CLAIM_RESULT on stdout; only a refusal is echoed to stderr
  # here, so a hook's message appears once (measured: it was printed twice, once per stream).
  claim_branch_guard "$br" >/dev/null || rc=$?
  [ "$rc" -eq 0 ] || printf '%s\n' "$CLAIM_RESULT" >&2
  return "$rc"
}

cmd_hook_ref() {
  local ref="${1:-}" br
  br="${ref#refs/heads/}"
  # Not a branch, or outside the declared scope: nothing to say, push proceeds.
  [ "$br" != "$ref" ] || return 0
  branch_in_scope "$br" || return 0
  cmd_guard "$br"
}

# ⛔ THE HOOK IS THE BOUNDARY, SO ITS INSTALLATION REFUSES TO DESTROY A PEER'S HOOK. An existing
# pre-push hook that is not ours is CHAINED (ours runs first, then theirs), because silently
# replacing a repo's hook is a change nobody asked for and the usual outcome is that the hook is
# removed wholesale the first time it surprises someone.
cmd_install_hook() {
  local force=0 dir hook _bake _vrc=0 _chain=0 _tmp
  [ "${1:-}" = "--force" ] && force=1
  claim_repo_init
  dir="$(cd "$CLAIM_REPO" && git rev-parse --git-path hooks 2>/dev/null)" || die2 "cannot resolve the hooks dir"
  case "$dir" in /*) ;; *) dir="$CLAIM_REPO/$dir" ;; esac
  mkdir -p "$dir" || die2 "cannot create $dir"
  hook="$dir/pre-push"
  local marker="# agent-infra#3328 branch-claim hook"
  if [ -e "$hook" ] && ! grep -qF "$marker" "$hook" 2>/dev/null; then
    if [ "$force" -ne 1 ]; then
      die2 "$hook exists and is not ours — refusing to overwrite. Re-run with --force to chain it (this script keeps the previous hook as pre-push.chain and calls it after its own check)."
    fi
    # ⛔ THE EXISTING HOOK IS NOT DISTURBED UNTIL THE REPLACEMENT IS RENDERED (agent-infra#4324). This
    # block used to MOVE the peer hook aside and only then write ours, with `sed … > "$hook"` — a
    # redirect that TRUNCATES the destination before `sed` knows whether it can render at all. A path the
    # template cannot express (a newline: `unterminated 's' command`, measured) therefore left a
    # half-written or empty `pre-push` AND the peer hook stranded at `.chain`: an install that FAILED had
    # silently left the box ungated. The render now goes to a temp beside the hook and is moved in whole.
    _chain=1
  fi
  # ⛔ THE HOOK IS A REAL FILE, NOT A HEREDOC (agent-infra#3329 cycle-2 review, F2). The generated
  # artifact is the program that decides whether a push proceeds; a heredoc cannot be syntax-checked or
  # reviewed as what it becomes, and the first heredoc version shipped an unbalanced command
  # substitution — every push from an installed checkout would have failed. The template is
  # `branch-claim-hook.sh` beside this script; only the gate's own path is substituted.
  tmpl="$SELF_DIR/branch-claim-hook.sh"
  [ -r "$tmpl" ] || die2 "cannot read the hook template at $tmpl"
  # ⛔ THE BAKED GATE IS THE VERIFIER THAT INSTALLS IT, NOT A PATH BESIDE IT (review P2, MEASURED). The
  # substitution was `$SELF_DIR/branch-claim.sh`, which is the same file only when this script is invoked
  # under its SHIPPED name. Install from `…/verifier-copy.sh` — a vendored/versioned copy (the shape §5 of
  # `docs/ops/dispatch-inventory.md` contemplates) or an operator's saved copy — and the hook was baked
  # with a path nothing lives at: `INSTALLED`, then `GATE-ABSENT` rc 2, "the push is NOT gated by this
  # install", and the remedy printed inside that fault is the same command, which reproduces the failure.
  # A loop with no way out, on exactly the invocation this change makes the compare's SUBJECT. Baking
  # `$SELF_FILE` makes the installer's subject and the verifier's subject one file by construction; for a
  # shipped-name run it bakes the identical path as before.
  # ⛔ AND IT IS BAKED INTO A NON-EXPANDING CONTEXT (agent-infra#4324, MEASURED FALSE PASS). Escaping the
  # value was NOT enough and could never be: the template put it inside a double-quoted `${…:-@BC@}`, so
  # `$`/backtick expanded at PUSH time while `check-hook` read the line back literally and compared it to
  # the file that exists — identical bytes, `HOOK-OK` rc 0, and every push refused. The template now bakes
  # into `bcz='@BC@'`, and `bc_template_escape` is the single transform that makes it safe there.
  _bake="$(bc_template_escape "$SELF_FILE")" || _bake=""
  [ -n "$_bake" ] || die2 "cannot escape '${SELF_FILE:-<empty>}' for the hook template — refusing to write a hook that would name a gate nobody can run"
  # ⛔ RENDER TO A TEMP AND MOVE IT IN WHOLE (agent-infra#4324): the destination is the artifact that
  # decides pushes, and a `> "$hook"` redirect destroys the previous one before the render has succeeded.
  _tmp="$hook.$$.tmp"
  if ! sed "s|@BC@|$_bake|g" "$tmpl" > "$_tmp" 2>/dev/null; then
    rm -f "$_tmp"
    die2 "cannot render '$tmpl' for ${SELF_FILE:-<empty>} — the existing hook at $hook was left untouched (a path the template cannot carry is refused, not half-written)"
  fi
  if ! chmod +x "$_tmp"; then rm -f "$_tmp"; die2 "cannot chmod $_tmp"; fi
  if [ "$_chain" -eq 1 ]; then
    # ⛔ NEVER OVERWRITE AN EXISTING CHAIN FILE: a second install over a user-replaced hook would
    # destroy the peer hook that was chained first, with no backup and no message.
    [ -e "$hook.chain" ] && mv "$hook.chain" "$hook.chain.$(date +%s)" 2>/dev/null
    mv "$hook" "$hook.chain" || { rm -f "$_tmp"; die2 "could not move the existing hook aside"; }
  fi
  mv -f "$_tmp" "$hook" || { rm -f "$_tmp"; die2 "cannot install $hook"; }
  printf 'INSTALLED %s\n' "$hook"
  # ⛔ THE INSTALL IS NOT THE PROOF (agent-infra#4260 §3b: the hook was present, executable and
  # resolvable on one cell of five, and NOBODY KNEW about the other four). Verify what was just
  # written, in the same breath, and fail the install if the artifact does not answer.
  # ⛔ AND THE VERIFIER'S SUBJECT IS THE INSTALLER'S SUBJECT (review F3, MEASURED). `claim_repo_init`
  # above resolves `$CLAIM_REPO` — cwd, else the documented fallback — but `check_hook_report` resolved
  # its own subject from the PROCESS CWD. For a caller outside any work tree (a controller that has
  # cd'd home, a systemd timer) those are different checkouts: the install wrote a CORRECT hook into
  # `$CLAIM_REPO/.git/hooks/pre-push`, printed INSTALLED, and then died rc 2 claiming "the push is NOT
  # gated by this install" — telling the operator the opposite of the state on disk, and aborting a
  # bootstrap that had actually succeeded. The subject is passed in, so the two can never disagree.
  # ⛔ AND AN ABSTENTION IS NOT A FAULT (review P2, MEASURED). rc 2 is this verifier's word for "I could
  # not answer" — no `grep`/`cmp` on PATH, a disk-full `TMPDIR`, a hook template that is not readable —
  # and the vocabulary exists precisely so that answer is never read as a fact. Collapsing 1 and 2 into
  # one `die2` told the operator "the push is NOT gated by this install" over a hook that was present,
  # executable, this tree's template, correctly baked, and `HOOK-OK` on the very next command, and then
  # told them to "fix the fault above" over a line that says "this is no answer" (both measured).
  check_hook_report "$CLAIM_REPO" || _vrc=$?
  case "$_vrc" in
    0) : ;;
    2) die2 "the hook WAS written to $hook but could NOT BE VERIFIED — the line above is a REASON, not a fault in the hook, and the hook is on disk; re-run the check when it can answer: $SELF_RECHECK" ;;
    *) die2 "the hook was written to $hook but does not VERIFY — the push is NOT gated by this install; fix the fault above (the refusal names it) and re-run" ;;
  esac
}

# ── check-hook: IS THE GATE ARMED IN THIS CHECKOUT? (agent-infra#4260 §4.2) ────────────────────
# ⛔ THE QUESTION IS PER BOX, NOT PER REPO. A pre-push hook lives in a git dir; a fleet of five cells
# has five of them, and #4260 measured the gate armed on ONE. So "we installed it" is not an answer
# anybody can check later, while "HOOK-OK" / "HOOK-FAIL <fault>" is. The verdict is ONE line on
# stdout, the fault is NAMED (never a bare rc), and the rc vocabulary matches every other instrument in
# this tree: 0 = OK, 1 = a fault I can name, 2 = CANNOT VERIFY (not in a work tree, hooks dir
# unresolvable, `bash`/`grep`/`sed`/`cmp` absent, no readable hook template beside this script, no
# writable temp dir for the generation compare) — never a pass, because an instrument that cannot
# answer must not read clean.
# ⛔ THE GATE PATH IS CHECKED FOR EXISTENCE *AND* EXECUTABILITY, because the hook is installed by
# SUBSTITUTING an absolute path into a template (`install-hook`). A cell whose harness moved, or whose
# worktree was reaped, then holds a hook that names a path nothing lives at — and the hook's own
# fail-closed branch (`bc` unresolved -> exit 1) would refuse EVERY push on that box. That is not a
# gate, it is an outage, and it is the one shape a present-and-executable check would call green.
# ⛔ AND PRESENT + EXECUTABLE + RESOLVABLE IS STILL NOT "THE CURRENT GENERATION" (review P1, MEASURED
# FROM THE SOURCE). Those four arms all pass on a hook installed from a PIN directory, from a consumer
# repo's vendored copy, or from any tree older than #4260 — and such a copy carries
# `BRANCH_CLAIM_PATTERN="${BRANCH_CLAIM_PATTERN:-integration/* fix/* rescue/*}"`, i.e. exactly the
# narrow scope #4260 exists to remove. So the verifier answered `HOOK-OK ... gate=/<old>/branch-claim.sh`
# and the fleet read "this box is fixed" about a box whose `feat/*` pushes are still ungated: the
# measured defect's second half, reported GREEN by the instrument that is this PR's own acceptance
# evidence. The same door admits a pre-#3329 TEMPLATE, which buffered no stdin and therefore validated
# NO ref while being present, executable, ours-by-marker and syntax-clean — the "inert while LOOKING
# installed" class this block already names for NOT-EXECUTABLE, reached a different way.
# So the last two arms are BYTE COMPARISONS against this tree, which is what "current" actually means:
#   GATE-STALE  the gate the hook would RUN is not the verifier that is RUNNING (this file)
#   HOOK-STALE  the hook itself is not what this tree's template installs
# A byte compare, not a path compare: a byte-identical copy at another path (a consumer repo's
# vendored tree, a synced `$O` reached by a different root) IS current and must not be flagged, and
# a same-path file whose CONTENT is an older scope is not. It is also local and offline, so the
# doctor's clock can run it on a cell with no network.
# ⛔ AND THE SUBJECT IS THE RUNNING FILE, NOT A PATH BESIDE IT (review P1, MEASURED — the fifth skip of
# this class). Every compare above used to be guarded by `[ -f "$SELF_DIR/branch-claim.sh" ]`, which is
# the same file only when this script is invoked under its SHIPPED name. Run the same bytes as
# `…/verifier-copy.sh` (a vendored/versioned copy — `docs/ops/dispatch-inventory.md` §5 contemplates
# consumer-repo copies — or an operator's saved copy) and that path is absent, so the compare was SKIPPED
# and `_crc` kept its initialised `0`, which the arms read as "the two files ARE the same": `fault`
# stayed empty and the function returned `HOOK-OK` at rc 0 over a deliberately one-generation-stale gate.
# rc 0 is exactly what `install-hook` and `cloud-cell-doctor.sh` read as "the install verified" / "hook
# armed in $REPO", so the fleet recorded the defect #4260 exists to fix as repaired, using this PR's own
# acceptance instrument. The subject is now `SELF_FILE` (the running file, resolved once beside
# `SELF_DIR`), and an unreadable subject is the vocabulary's third answer (rc 2, `HOOK-UNVERIFIED` naming
# the copy it could not read) — never equality, and never a claimed difference.
#
# ⛔ THE SUBJECT IS THE GATE THAT ACTUALLY RUNS, NOT THE STRING THAT IS BAKED (review finding 1,
# MEASURED FALSE). The arms above used to stop at the baked path: a hook naming a gate that is gone or
# non-executable was reported `GATE-ABSENT` / `GATE-NOT-EXECUTABLE` with the consequence "the hook will
# refuse EVERY push on this box" — and the SHIPPED hook refutes that sentence. Its `bc` resolution is
# `[ -x "$bc" ] || bc=""` followed by a THREE-CANDIDATE fallback (`$AGENT_INFRA_PATH/scripts/…`,
# `$here/../../scripts/…`, `$here/../../../scripts/…`), so with a dead baked path a push still
# SUCCEEDS (reproduced: `PUSH rc=0` on a non-trunk branch). Two consequences, both fail-open:
#   (i)  a behaviourally HEALTHY box is reported as an outage on every scheduled pass — the
#        trained-to-be-ignored alarm this row is kept non-fatal to avoid; and
#   (ii) the state is WORSE than reported: pushes run under a gate this verifier never inspected and
#        never byte-compared, so the "current generation" guarantee covers a file that is not
#        necessarily the one executing.
# So the resolution below answers "which gate would this hook RUN?" by replaying the hook's own
# resolution order, and the byte compare is applied to THAT path. Every claim left in the text is then
# one this verifier has measured: `…refuses EVERY push` is printed only when the fallback finds no gate
# either (the hook's `[ -n "$bc" ] || exit 1` branch), and a fallback that resolves to a DIFFERENT gate
# is named `GATE-STALE` instead of hiding behind "absent".
# ⛔ ONE BOUNDED ANSWER, NOT A SECOND REAPER: this adds no new state and no new caller — it makes the
# existing verifier's answer true (recorded decision #2034: extend the instrument, never add one).
hook_effective_gate() { # <hooks-dir> <baked-gate> -> "<class>??<path>", '' when nothing resolves
  # ⛔ THE SUBJECT IS THE CHECKOUT'S OWN GATE. THE ENV SEAMS ARE A REPORT, NEVER A PASS (review cycles
  # 2 and 3, each MEASURED against a real push). Two of the hook's four candidates are env seams
  # (`BRANCH_CLAIM_BIN`, `$AGENT_INFRA_PATH`); the hook resolves them inside the PUSHING process, and
  # this verifier cannot know that environment. So a verdict that AWARDS anything because a seam
  # resolved is a claim about a stranger's shell — measured both ways:
  #   * a green from an env-free fallback while the pusher's shell had a bad BRANCH_CLAIM_BIN, which
  #     sent the hook PAST the baked gate it actually runs (verifier rc 0, push rc 1); and
  #   * a green from `$AGENT_INFRA_PATH` for a checkout whose pushes without it are refused (and the
  #     mirror: GATE-ABSENT from the launchd-driven doctor over a box whose lanes export the variable).
  # The checkout's own property is what it resolves WITHOUT any seam — the baked path, then the two
  # candidates derived from the hooks dir. That is what this returns as class 0, and it is the only
  # class any verdict may treat as "gated". A gate reachable only through a seam is class 1: a fact
  # worth naming (it is what a lane shell runs) and never a reason to call the checkout armed.
  # Order inside each class is the hook's own, so a resolution here can never prefer a candidate the
  # hook would pass over.
  local here c baked="${2:-}" cand="" cls=0
  here="$( cd -- "${1:-}" 2>/dev/null && pwd )" || here="${1:-}"
  for c in "$baked" \
           "$here/../../scripts/orchestrator-harness/branch-claim.sh" \
           "$here/../../../scripts/orchestrator-harness/branch-claim.sh"; do
    [ -n "$c" ] && [ -x "$c" ] || continue
    cand="$c"; cls=0; break
  done
  if [ -z "$cand" ]; then
    for c in "${BRANCH_CLAIM_BIN:-}" "${AGENT_INFRA_PATH:-}/scripts/orchestrator-harness/branch-claim.sh"; do
      # ⛔ A DIRECTORY IS `-x` AND IS NOT A GATE (review cycle 5, MEASURED): the hook would exec it and
      # die with "Is a directory", so naming it as "the only gate reachable here" was a claim about a
      # path nothing can run. Runnable means an executable FILE.
      [ -n "$c" ] && [ -f "$c" ] && [ -x "$c" ] || continue
      cand="$c"; cls=1; break
    done
  fi
  [ -n "$cand" ] && printf '%s??%s\n' "$cls" "$cand"
  return 0
}

check_hook_report() { # [<repo>] -> 0 OK / 1 FAULT / 2 CANNOT-VERIFY; one line on stdout, one on stderr
  # ⛔ THE SUBJECT IS AN ARGUMENT, DEFAULTING TO THE CWD (review F3). The hook question is about a
  # CHECKOUT, and the two callers resolve a checkout differently on purpose: `check-hook` is asked by
  # whoever is standing in it (so cwd is right), while `install-hook` has already resolved one through
  # `claim_repo_init` — which falls back to `CLAIM_REPO` precisely when the cwd is NOT a work tree.
  # Resolving from cwd here made the verifier answer about a different checkout than the one the
  # installer just wrote to. The argument form also keeps the ONE source of the not-a-work-tree verdict
  # (rc 2 below) for both callers, which is why the caller does not pre-check it.
  local repo dir hook gate fault="" rc=0 tmpl _stale_gate _stale_a _tool _host _eff _baked _res _cls _seamnote _seamfall _remedy _self _baked_src _brc=0
  # ⛔ `_baked_src`/`_brc` JOIN THE LOCALS FOR THE REASON STATED THREE LINES DOWN (review cycle 2, N4):
  # the caller `cmd_install_hook` runs this function in the SAME shell, and an un-local scratch name is
  # the class that makes a verifier answer about the previous question. They are the read's intermediates.
  # ⛔ THE COMPARE'S SUBJECT (`SELF_FILE`), not a path that only happens to exist when this script was
  # invoked under its shipped name — see the assignment's comment at the top of the file.
  _self="$SELF_FILE"
  # ⛔ `_crc`/`_src` ARE LOCALS (review cycle 4): both arms reset them, so no stale read today, but an
  # un-local temp leaks into `cmd_install_hook`'s scope in the same shell — the class that makes a
  # verifier answer about the previous question.
  local _crc=0 _src=0 _ain_note=""
  _host="${HOSTNAME:-$(hostname 2>/dev/null || uname -n 2>/dev/null || printf 'this-box')}"
  # ⛔ NO `bash` ON PATH IS CANNOT-VERIFY, NOT A SYNTAX FAULT (review round 1, finding 8 — the
  # documented rc vocabulary above already claimed this arm and the code did not have it). Without it
  # the `bash -n` arm below is "command not found", the `!` inverts that into a pass, and the box is
  # reported `SYNTAX` at rc 1: an instrument asserting a fact about an artifact it never read. It is
  # asked FIRST because every arm below runs a program; when there is no interpreter, there is no
  # answer, and rc 2 is the vocabulary's word for that.
  if ! command -v bash >/dev/null 2>&1; then
    printf 'HOOK-UNVERIFIED %s: no bash on PATH — cannot read or parse the hook, so this is no answer\n' \
      "$_host"
    return 2
  fi
  # ⛔ AND THE SAME POLARITY FOR THE OTHER THREE PROGRAMS THE ARMS BELOW RUN (review P1, path (c)).
  # `grep` decides FOREIGN/SYNTAX, `sed` resolves the baked gate path, `cmp` runs the generation test;
  # with any of them absent each of those arms degrades into a FAULT or a PASS it did not measure. The
  # programs are asked for by name so the verdict names what is missing rather than blaming the hook.
  for _tool in grep sed cmp; do
    command -v "$_tool" >/dev/null 2>&1 && continue
    printf 'HOOK-UNVERIFIED %s: no %s on PATH — cannot read or compare the hook, so this is no answer\n' \
      "$_host" "$_tool"
    return 2
  done
  if [ -n "${1:-}" ]; then
    repo="$( cd "$1" 2>/dev/null && git rev-parse --show-toplevel 2>/dev/null )" || repo=""
  else
    repo="$(git rev-parse --show-toplevel 2>/dev/null)" || repo=""
  fi
  if [ -z "$repo" ]; then
    printf 'HOOK-UNVERIFIED not a git work tree — cannot say whether the push gate is armed here\n'
    return 2
  fi
  dir="$(cd "$repo" && git rev-parse --git-path hooks 2>/dev/null)" || dir=""
  [ -n "$dir" ] || { printf 'HOOK-UNVERIFIED %s: git cannot resolve a hooks dir\n' "$repo"; return 2; }
  case "$dir" in /*) ;; *) dir="$repo/$dir" ;; esac
  hook="$dir/pre-push"
  if [ ! -e "$hook" ]; then
    fault="MISSING (no $hook — every push from this checkout is ungated; $SELF_REMEDY)"
  elif [ ! -f "$hook" ]; then
    fault="NOT-A-FILE ($hook is not a regular file)"
  elif [ ! -x "$hook" ]; then
    fault="NOT-EXECUTABLE ($hook — git runs no non-executable hook, so the gate is inert while LOOKING installed)"
  elif ! grep -qF 'agent-infra#3328 branch-claim hook' "$hook" 2>/dev/null; then
    fault="FOREIGN ($hook is not the branch-claim hook — this checkout's pushes are ungated)"
  elif ! bash -n "$hook" 2>/dev/null; then
    fault="SYNTAX ($hook does not parse — every push from this checkout FAILS until it is reinstalled)"
  else
    _remedy="$SELF_REMEDY"
    # ⛔ READ WHAT THE HOOK PRODUCES, NOT WHAT THE HOOK SAYS (agent-infra#4324 — a MEASURED FALSE PASS).
    # This used to be a regex over the hook's TEXT (`sed -n 's/^bc="\${BRANCH_CLAIM_BIN:-//; s/}"$//p'`),
    # which returns the LITERAL characters between the quotes. For an expanding line that is not the value
    # the hook will use: with `bc="${BRANCH_CLAIM_BIN:-…/ver$ifier.sh}"` the hook expands `$ifier` (and
    # dies under `set -u` at push time), while the regex returned `…/ver$ifier.sh` — a real file, so `cmp`
    # said "the same", `fault` stayed empty, and the verdict was `HOOK-OK` rc 0 over a hook that REFUSED
    # EVERY PUSH. A literal read can only certify a string; the question is about the VALUE the shell
    # produces, so the value is what is read: the hook's own baked assignment, evaluated by the same bash
    # that will run it, with the seam unset so only the baked literal can answer. That read is also the
    # round-trip proof — any path `install-hook` cannot reproduce byte-for-byte shows up here as a fault.
    # ⛔ AND NO BAKED LINE IS NOT "NO GATE": it is a hook that is not what this tree installs (a pre-#4324
    # generation carries its path in the expanding `bc=` line, which cannot be read the same way). That is
    # NAMED rather than guessed — the alternative is asserting a gate path this verifier did not obtain.
    _baked_src="$(grep -m1 '^bcz=' "$hook" 2>/dev/null)" || _baked_src=""
    gate=""; _brc=0
    if [ -n "$_baked_src" ]; then
      gate="$(bash -c 'set -u; unset BRANCH_CLAIM_BIN; eval "$1" || exit 3; printf %s "${bcz-}"' _ "$_baked_src" 2>/dev/null)" || _brc=$?
    fi
    if [ "$_brc" -ne 0 ]; then
      printf 'HOOK-UNVERIFIED %s: cannot evaluate the baked gate this hook carries (%s) — the assignment does not run, so "which gate would a push run?" is unanswered\n' \
        "$_host" "$hook"
      return 2
    fi
    if [ -z "$_baked_src" ]; then
      # Not a guess about a path: the sentence says only that the line this verifier reads is absent.
      fault="GATE-UNREADABLE ($hook carries no non-expanding baked-gate line, so this verifier cannot read which gate a push would RUN — the hook is not the template this tree installs, most likely because it predates agent-infra#4324; $_remedy)"
    fi
  fi
  # ⛔ THE RESOLUTION RUNS ONLY WHEN THE BAKED LINE WAS ACTUALLY READ. With `GATE-UNREADABLE` above there
  # is no `$gate` to replay the hook's fallbacks from, and asking "is the gate current?" about a path
  # nobody obtained is the same class as answering it about a path nobody compared.
  if [ -z "$fault" ]; then
    # `_baked` keeps what the hook NAMES, so a green verdict can say the baked path is unusable.
    _baked="$gate"
    # ⛔ THE HOOK MAY RESOLVE A GATE THE BAKED LINE DOES NOT NAME — so ask what it would RUN. `_eff`
    # is empty only when the hook's own fail-closed branch fires (`[ -n "$bc" ] || exit 1`), which is
    # the ONLY state in which "refuses EVERY push" is a measured consequence rather than an assertion.
    # `_cls` is 0 when the gate resolves from the CHECKOUT alone, 1 when only an env seam reaches one.
    _res="$(hook_effective_gate "$dir" "$gate")"
    _cls=""; _eff=""
    if [ -n "$_res" ]; then
      _cls="${_res%%\?\?*}"; _eff="${_res#*\?\?}"
    fi
    if [ -z "$_eff" ]; then
      # ⛔ EACH ARM NAMES THE CAUSE IT ACTUALLY READ (review cycle 2, MEASURED). `_eff` is empty for
      # three different reasons and the first version of this block blamed the baked gate's `-x` bit
      # for all of them — it printed "X is not executable" over a file `test -x` passes, because the
      # real cause was `BRANCH_CLAIM_BIN` shadowing it. An instrument asserting a fact about an
      # artifact it never read is the class this PR exists to remove, so the arms are in cause order.
      if [ -z "$gate" ]; then
        fault="GATE-UNRESOLVED ($hook names no gate path, AND neither the checkout's own fallbacks ($dir/../../scripts/orchestrator-harness/branch-claim.sh, $dir/../../../scripts/orchestrator-harness/branch-claim.sh) nor the env seams find one — so the hook cannot find its gate and refuses EVERY push from an environment without a seam; $_remedy)"
      elif [ ! -f "$gate" ]; then
        fault="GATE-ABSENT ($hook names $gate, which does not exist, AND neither the checkout's own fallbacks nor the env seams find a gate — so every push from an environment without a seam is REFUSED until the hook is reinstalled; $_remedy)"
      elif [ ! -x "$gate" ]; then
        fault="GATE-NOT-EXECUTABLE ($gate is not executable, AND neither the checkout's own fallbacks nor the env seams find an executable gate — so every push from an environment without a seam is REFUSED until the hook is reinstalled; $_remedy)"
      fi
    elif [ "$_cls" = "1" ]; then
      # ⛔ NO GREEN FROM A SEAM (review cycle 3, MEASURED): the checkout itself carries no gate, so a
      # push from an environment WITHOUT that variable is REFUSED. The seam's path is named because it
      # is what a lane shell runs — and byte-compared, because it is also what that shell ENFORCES.
      gate="$_eff"
      # ⛔ `cmp` IS THREE-VALUED AND rc 2 IS NOT "THEY DIFFER" (review cycle 3, MEASURED): 1 is
      # "differ", 2 is "could not compare" — a directory candidate (the hook would exec it and die), or
      # an executable-but-unreadable file. Collapsing 2 into 1 made the fault below assert a byte
      # comparison that never ran, and the hook's behaviour there is the OPPOSITE of "enforces that
      # copy": it enforces nothing and REFUSES. So 2 is the file's own CANNOT-VERIFY answer.
      # ⛔ AND AN ABSENT SUBJECT IS rc 2, NOT EQUALITY (review P1, MEASURED — the row this file's own
      # capitals rule already claimed). The guard below used to be `[ -f "$SELF_DIR/branch-claim.sh" ]`,
      # so a verifier run under a second name skipped the whole arm and fell to the `IS current` branch
      # of the fault: a green CLAIM inside a fault, over a comparison that never ran.
      _crc=0
      if [ ! -f "$_self" ]; then
        printf 'HOOK-UNVERIFIED %s: no readable copy of this verifier at %s — the only gate this checkout can reach (%s) was never compared with it, so "is it the current generation?" is unanswered\n' \
          "$_host" "$_self" "$gate"
        return 2
      fi
      cmp -s "$gate" "$_self" || _crc=$?
      # ⛔ POLARITY, NOT VOCABULARY: 0 (same) and 1 (differ) are the ONLY answers this arm knows how
      # to read. ANY other rc — 2 today, anything cmp grows tomorrow — is CANNOT-VERIFY, never a
      # green and never a claimed difference. Measured: handling 1 and 2 with an open `if` left rc 3
      # falling through to HOOK-OK, a false PASS over a gate nobody compared.
      case "$_crc" in
        0|1) : ;;
        *)
          printf 'HOOK-UNVERIFIED %s: cannot compare %s with %s (cmp rc %s — not "same" and not "different", so the hook cannot run it either) — no generation answer\n' \
            "$_host" "$gate" "$_self" "$_crc"
          return 2
          ;;
      esac
      if [ "$_crc" = 1 ]; then
        fault="GATE-FALLBACK-ENV (this checkout carries NO gate of its own: $hook's baked gate does not resolve and neither of its hooks-dir fallbacks is an executable gate, so a push from an environment without a seam is REFUSED. The only gate reachable here is $gate, through a variable in THIS process's environment (BRANCH_CLAIM_BIN or AGENT_INFRA_PATH) — and it is NOT the current generation ($_self), so a push that exports that variable enforces THAT copy's scope; bake the gate instead; $_remedy)"
      else
        fault="GATE-FALLBACK-ENV (this checkout carries NO gate of its own: $hook's baked gate does not resolve and neither of its hooks-dir fallbacks is an executable gate, so a push from an environment without a seam is REFUSED. A push from an environment that exports BRANCH_CLAIM_BIN or AGENT_INFRA_PATH runs $gate, which IS current — name the seam, not the checkout: the branch is gated only for a pusher that carries it; $_remedy)"
      fi
    else
      # From here `$_eff` resolves from the CHECKOUT alone (baked, or a hooks-dir fallback) — no seam.
      # Byte-compare THAT: a fallback copy carrying an older scope is exactly as stale as a baked one,
      # and before this arm it was reported as "absent" and never read.
      # ⛔ AND `cmp -s` ANSWERS ONE QUESTION — DO THE BYTES DIFFER — SO THE FAULT REPORTS THAT AS THE
      # MEASURED FACT AND MARKS THE CAUSE UNCLASSIFIED (review residual, same class as the "refuses
      # EVERY push" sentence this PR removed). And rc 2 is NOT "they differ" (review cycle 3): a
      # candidate the comparison could not read is reported CANNOT-VERIFY, not as a generation fault.
      # The sentence
      # used to name a CAUSE: it said the copy "can be the pre-#4260 three-prefix default" over a test
      # that had classified nothing, so a copy differing by one unrelated comment drew a claim about
      # SCOPE the verifier never read — an instrument asserting a fact about an artifact it did not
      # measure. The difference is now explicitly reported as unclassified, and the row is unchanged in
      # polarity: a differing gate is still a fault, still rc 1, still names the path that executes.
      # ⛔ AND THE CLAUSE IS QUALIFIED OVER THE PUSHER'S ENVIRONMENT (review cycle 3): `$_eff` is the
      # ENV-FREE resolution, while the hook prefers `BRANCH_CLAIM_BIN`/`$AGENT_INFRA_PATH` FIRST, so a
      # pusher exporting either runs someone else's copy. `GATE-FALLBACK-ENV` already said "a push from
      # an environment without a seam"; this row, the one most likely to be read as "this box's gate is
      # X", now says it too.
      gate="$_eff"
      # ⛔ THE SUBJECT IS THE RUNNING FILE, AND AN ABSENT SUBJECT IS rc 2 (review P1, MEASURED — this is
      # the site the finding reproduced: with `$SELF_DIR/branch-claim.sh` as the subject, the same bytes
      # run under a second name skipped the compare, `_crc` stayed at its initialised 0, `fault` stayed
      # empty and the function returned `HOOK-OK` + rc 0 over a deliberately one-generation-stale gate).
      _crc=0
      if [ ! -f "$_self" ]; then
        printf 'HOOK-UNVERIFIED %s: no readable copy of this verifier at %s — the gate the hook would RUN (%s) was never compared with it, so "is it the current generation?" is unanswered\n' \
          "$_host" "$_self" "$gate"
        return 2
      fi
      cmp -s "$gate" "$_self" || _crc=$?
      # ⛔ POLARITY, NOT VOCABULARY: 0 (same) and 1 (differ) are the ONLY answers this arm knows how
      # to read. ANY other rc — 2 today, anything cmp grows tomorrow — is CANNOT-VERIFY, never a
      # green and never a claimed difference. Measured: handling 1 and 2 with an open `if` left rc 3
      # falling through to HOOK-OK, a false PASS over a gate nobody compared.
      case "$_crc" in
        0|1) : ;;
        *)
          printf 'HOOK-UNVERIFIED %s: cannot compare %s with %s (cmp rc %s — not "same" and not "different", so the hook cannot run it either) — no generation answer\n' \
            "$_host" "$gate" "$_self" "$_crc"
          return 2
          ;;
      esac
      if [ "$_crc" = 1 ]; then
        fault="GATE-STALE ($gate is not the gate this verifier ships ($_self) — the two files DIFFER byte for byte, so a push from an environment without a seam runs THAT copy's rules rather than the ones this verdict implies; the difference was NOT classified (an older scope and an unrelated edit are indistinguishable to a byte test), so treat this box as enforcing an unknown variant of the gate; $_remedy)"
      fi
    fi
  fi
  # ⛔ AND THE HOOK ITSELF MUST BE THIS TREE'S TEMPLATE, not merely present and parseable (review P1).
  # The installer runs ONE transform — `sed "s|@BC@|<escapable gate>|g"` over the template — so the
  # generation test is that same transform applied to this tree's template with the gate path the hook
  # actually carries, compared byte for byte. A pre-#3329 template (which consumed its ref lines and
  # replayed none, so a chained hook validated nothing) is byte-different and gets named.
  # ⛔ THE ESCAPING IS `bc_template_escape`, THE INSTALLER'S OWN FUNCTION (agent-infra#4324). It used to
  # be a second, hand-copied expression here; two copies of "how the value is encoded" is how a correct
  # install starts reading as HOOK-STALE the day one of them is adjusted. One function, both callers.
  # ⛔ AND TRYING TO ESCAPE THE VALUE IS NOT THE SAME AS THE VALUE BEING SAFE: the old template put it in
  # an EXPANDING double-quoted context, where `$` and backtick could not be escaped into correctness at
  # all (they would have to be un-escaped when read back). The template now bakes into `bcz='@BC@'`, a
  # non-expanding context, so this transform only has to handle `'` (and sed's own three bytes).
  # ⛔ AND A COMPARISON THAT COULD NOT RUN IS CANNOT-VERIFY, NEVER `HOOK-OK` (review P1, MEASURED FROM
  # THE SOURCE). This block used to SKIP itself on three paths — no readable template beside the
  # verifier (exactly the partial-`$O` this PR's own `install.sh` change exists to detect), `mktemp`
  # failing (a disk-full box: the state `cloud-cell-doctor` exists to manage), and `sed` failing to
  # render the template — and every one of them fell through to `HOOK-OK` + rc 0, because `fault` is
  # the ONLY channel that can produce a non-OK verdict. The old comment justified that as "a check that
  # cannot answer must not manufacture a fault", which is an argument for not saying FAULT — not for
  # saying OK. Those are different answers and the vocabulary above already has the third one (rc 2,
  # "never a pass, because an instrument that cannot answer must not read clean"), which is what these
  # arms now return. The consequence was not theoretical: `cloud-cell-doctor.sh` maps rc 0 to the pass
  # record line `branch-claim hook armed in $REPO`, and `cmd_install_hook` treats rc 0 as "the install
  # verified" — so a disk-full cell, precisely the one whose hook may be a pre-#4260 generation, read
  # `armed`.
  if [ -z "$fault" ]; then
    tmpl="$SELF_DIR/branch-claim-hook.sh"
    if [ ! -r "$tmpl" ]; then
      printf 'HOOK-UNVERIFIED %s: no readable hook template at %s — the installed hook was never compared against this tree, so "is it the current generation?" is unanswered\n' \
        "$_host" "$tmpl"
      return 2
    fi
    # ⛔ THE TEMPLATE RENDER USES `_baked`, NOT `$gate` — they differ exactly when the fallback is what
    # resolves, and the hook's BYTES carry the baked path. Rendering with the fallback path reddened
    # `HOOK-STALE` on a hook that IS this tree's template (measured on the new fallback fixtures), i.e.
    # the newest arm would have manufactured a fault about the artifact it was not comparing.
    # ⛔ AND A FAILED ESCAPE IS CANNOT-VERIFY, NOT AN EMPTY SUBSTITUTION (agent-infra#4324): the shared
    # transform refuses a value it cannot express (a newline breaks sed's replacement), and rendering
    # with an empty one would compare the hook against a template that names no gate at all.
    _stale_gate="$(bc_template_escape "$_baked")" || {
      printf 'HOOK-UNVERIFIED %s: cannot encode %s for the template render — the generation compare could not run\n' \
        "$_host" "$_baked"
      return 2
    }
    _stale_a="$(mktemp "${TMPDIR:-/tmp}/branch-claim-stale.XXXXXX" 2>/dev/null)" || _stale_a=""
    if [ -z "$_stale_a" ]; then
      printf 'HOOK-UNVERIFIED %s: cannot create a temp file under %s — the generation compare could not run\n' \
        "$_host" "${TMPDIR:-/tmp}"
      return 2
    fi
    if ! sed "s|@BC@|$_stale_gate|g" "$tmpl" > "$_stale_a" 2>/dev/null; then
      rm -f "$_stale_a"
      printf 'HOOK-UNVERIFIED %s: cannot render %s — the generation compare could not run\n' \
        "$_host" "$tmpl"
      return 2
    fi
    # ⛔ SAME POLARITY AS GATE-STALE, AND FOR THE SAME REASON (review cycle 4, MEASURED): `cmp` says the
    # bytes DIFFER and nothing more. The sentence used to name the cause — "an older generation … can
    # validate NO ref" — over a hook that differed by one appended operator comment, which is the class
    # this change exists to remove. The pre-#3329 failure stays named as the MEASURED instance it is,
    # not as a claim about this hook. 0 and 1 are the only answers this arm reads.
    # ⛔ NO GUARD AROUND THE COMPARE, BECAUSE A GUARD IS A SKIP (review P1, MEASURED — the same shape as
    # the gate arm above): the old `if [ -f "$_stale_a" ]; then` skipped the compare when its subject was
    # not a regular file, and `_crc` then kept the initialised `0` — the value that means "identical" —
    # so the rendered template was never read and the verdict still said HOOK-OK. `cmp` already
    # distinguishes those three answers for us (0 same, 1 differ, anything else could-not-compare), and
    # the `*)` arm below returns the vocabulary's CANNOT-VERIFY for the third. A guard here could only
    # convert "could not answer" back into "no difference found".
    _crc=0
    cmp -s "$hook" "$_stale_a" || _crc=$?
    case "$_crc" in
      0) : ;;
      1) fault="HOOK-STALE ($hook is not what $tmpl installs — the two files DIFFER byte for byte, so this hook is not this tree's template; the difference was NOT classified (an older generation, an operator edit and a foreign hook are indistinguishable to a byte test), and the generation measured before — a pre-#3329 template that buffered no stdin — can validate NO ref while looking installed; $_remedy)" ;;
      *) rm -f "$_stale_a"
         printf 'HOOK-UNVERIFIED %s: cannot compare %s with the rendered template (cmp rc %s) — no generation answer\n' "$_host" "$hook" "$_crc"
         return 2 ;;
    esac
    rm -f "$_stale_a"
  fi
  if [ -z "$fault" ]; then
    # ⛔ AND WHEN THE FALLBACK IS WHAT RESOLVES, SAY SO — the gate is current (byte-identical, the
    # compare above passed) so the box is ARMED, but its BAKED path is unusable and the next move of the
    # harness would turn that into the outage the arm above describes. This is a note on a green
    # verdict, not a second fault: reporting it as FAIL is the can-never-clear alarm this change exists
    # to remove, and a green verdict that hides the latent re-break is the other error.
    # ⛔ THE NOTE MEASURES THE SEAM VALUE INSTEAD OF ASSERTING ONE CONSEQUENCE (review cycle 4,
    # MEASURED). It used to say "a push that exports it is REFUSED" for any non-`-x` value — false in
    # this repo's own layout, where the hook's `$here/../../scripts/…` fallback resolves and the push
    # SUCCEEDS; and `-x` is not "the hook can run it", so a DIRECTORY seam was silent while the hook
    # refused it (`Is a directory`), and an executable-but-different seam — the worse one, a stale
    # scope a push really does enforce — was not reported at all. Both shapes are now named, and each
    # note states only what this process read: the hook REPLACES its baked path with the seam value,
    # so the gate named above is not necessarily the one such a push runs.
    # ⛔ FOUR SHAPES, AND THE HOOK TREATS THEM DIFFERENTLY (review cycles 4-5, all MEASURED): the hook's
    # `[ -x "$bc" ]` is the ONLY gate on the fallthrough, so what happens next depends on it —
    #   executable file, different bytes -> the hook RUNS it (a stale scope that shell really enforces)
    #   non-executable FILE              -> `-x` fails -> falls through to the hooks-dir fallbacks
    #   MISSING path                     -> `-x` fails -> falls through, identically
    #   exists but is not a regular file -> `-x` is TRUE for a directory, so the hook EXECs it and dies
    # The earlier versions of this note merged 2 and 3, then merged 3 into 4; each merge made a false
    # statement about one of them ("Is a directory" versus the fallback gate's own refusal, side by side).
    _seamnote=""
    # ⛔ WHICH FALLBACKS, MEASURED, NOT ASSUMED (review P3, MEASURED): the hook tries `$AGENT_INFRA_PATH`
    # FIRST in the same loop that holds the two hooks-dir candidates (`branch-claim-hook.sh:21-29`), so
    # "falls through to its own hooks-dir fallbacks" was false whenever that variable is exported — the
    # next thing a pusher's hook does. The note below names the order it actually takes.
    _seamfall="its own hooks-dir fallbacks"
    [ -n "${AGENT_INFRA_PATH:-}" ] && _seamfall="AGENT_INFRA_PATH first, then its hooks-dir fallbacks"
    if [ -n "${BRANCH_CLAIM_BIN:-}" ]; then
      if [ -f "$BRANCH_CLAIM_BIN" ] && [ -x "$BRANCH_CLAIM_BIN" ]; then
        # ⛔ rc 2 IS NOT "DIFFERS" HERE EITHER (review cycle 4, MEASURED): an exec-only file (mode 111)
        # passes `-f` and `-x`, so `cmp` cannot read it and returns 2 — and the note then said the hook
        # would RUN it and "enforce THAT copy's scope", while the hook's own exec of it fails (126,
        # permission denied). The unreadable shape gets its own sentence.
        # ⛔ THE SAME SUBJECT AS THE ARMS ABOVE (review P1, MEASURED): with `$SELF_DIR/branch-claim.sh` the
        # compare was skipped whenever this verifier ran under a second name, `_src` kept its initialised
        # `0`, and the note was omitted ENTIRELY — so the worse seam (an executable copy whose scope a
        # push from that shell really enforces) got less reporting than the missing one. `$_self` is
        # readable by the time this block runs (the armed path returned rc 2 above otherwise), and the
        # `*)` arm still carries cmp's third answer.
        _src=0
        cmp -s "$BRANCH_CLAIM_BIN" "$_self" || _src=$?
        case "$_src" in
          0) : ;;
          1) _seamnote="; NOTE BRANCH_CLAIM_BIN=$BRANCH_CLAIM_BIN in THIS process IS an executable gate but is NOT this tree's gate - the hook REPLACES its baked path with it, so a push that exports it enforces THAT copy's scope" ;;
          *) _seamnote="; NOTE BRANCH_CLAIM_BIN=$BRANCH_CLAIM_BIN in THIS process cannot be READ by this verifier (cmp rc $_src) - the hook still REPLACES its baked path with it, so a push that exports it runs a copy this verifier could NOT verify, and an unreadable-for-cmp file is often one the hook cannot exec either" ;;
        esac
      elif [ -e "$BRANCH_CLAIM_BIN" ] && [ ! -f "$BRANCH_CLAIM_BIN" ]; then
        if [ -x "$BRANCH_CLAIM_BIN" ]; then
          _seamnote="; NOTE BRANCH_CLAIM_BIN=$BRANCH_CLAIM_BIN in THIS process exists but is not a regular file, so the hook's executable test PASSES and it tries to EXEC it - a push that exports it fails outright (measured: 'Is a directory') and never reaches the gate named above"
        else
          _seamnote="; NOTE BRANCH_CLAIM_BIN=$BRANCH_CLAIM_BIN in THIS process exists but is not an executable regular file, so the hook falls through to $_seamfall and a push that exports it does not run the gate named above"
        fi
      else
        _seamnote="; NOTE BRANCH_CLAIM_BIN=$BRANCH_CLAIM_BIN in THIS process is missing or non-executable, so the hook falls through to $_seamfall and a push that exports it does not run the gate named above"
      fi
    fi
    # ⛔ AND THE SEAM NOTE MUST COVER BOTH SEAMS, NOT ONE (review cycle 4, MEASURED): the hook ranks
    # `$AGENT_INFRA_PATH` ABOVE both hooks-dir fallbacks, while this verifier ranks the checkout first
    # (deliberately — a lane shell without the variable runs the fallback). So with a different
    # `$AGENT_INFRA_PATH` exported, a green said `IS this tree's gate` about a box whose pushes run
    # ANOTHER copy. The claim is now scoped to "a push that exports neither seam", and the other seam is
    # named when it would change the answer.
    # ⛔ THE AGENT_SEAM NOTE IS ONLY TRUE IN THE FALLBACK BRANCH (review P2, MEASURED). The hook tries
    # `BRANCH_CLAIM_BIN`/the BAKED path FIRST and reaches `$AGENT_INFRA_PATH` only when that candidate is
    # not executable (`branch-claim-hook.sh`) — and a class-0 green means the baked path IS executable, so
    # the hook's fallback loop is NEVER ENTERED and a push never consults the seam. That is a STATIC
    # consequence of the two `if`s, not an experiment: emitting the note there claimed a push "runs <seam>,
    # which this verdict did not compare" about a box whose push provably ran the byte-compared baked
    # gate — a definitive false statement printed on a GREEN verdict, and on the fleet's NORMAL state,
    # since AGENTS.md exports the variable. (Residual R6 of agent-infra#4325: an earlier version of this
    # comment cited a one-off "marker-appending seam tree" run. The proof is the branch condition, which a
    # reader can re-derive from the code, so the un-reproducible citation is gone; the suite pins the
    # VERDICT TEXT of both branches, which is the durable half.)
    # When the fallback is what resolves, the baked path does NOT resolve, so the seam really does outrank
    # the hooks-dir candidates and the note is true: that is the branch it now belongs to.
    if [ "$gate" != "$_baked" ]; then
      if [ -n "${AGENT_INFRA_PATH:-}" ]; then
        _ain_note="; NOTE AGENT_INFRA_PATH=$AGENT_INFRA_PATH is exported in THIS process and the hook tries it BEFORE its hooks-dir fallbacks, so a push that exports it may run $AGENT_INFRA_PATH/scripts/orchestrator-harness/branch-claim.sh, which this verdict did not compare"
      fi
      printf 'HOOK-OK %s gate=%s (fallback: the baked %s does not resolve; a push that exports neither BRANCH_CLAIM_BIN nor AGENT_INFRA_PATH runs the copy above, which IS this tree\047s gate%s%s; %s)\n' \
        "$hook" "$gate" "$_baked" "$_seamnote" "$_ain_note" "$_remedy"
    else
      printf 'HOOK-OK %s gate=%s%s\n' "$hook" "$gate" "$_seamnote"
    fi
    return 0
  fi
  printf 'HOOK-FAIL %s %s\n' "$_host" "$fault"
  printf 'branch-claim: hook check FAILED — %s\n' "$fault" >&2
  return 1
}

cmd_check_hook() { check_hook_report "${1:-}"; }

main() {
  local cmd="${1:-}"; [ $# -gt 0 ] && shift
  case "$cmd" in
    acquire)      cmd_acquire "${1:-}" "${2:-}" ;;
    release)      cmd_release "${1:-}" ;;
    status)       cmd_status "${1:-}" ;;
    guard)        cmd_guard "${1:-}" ;;
    hook-ref)     cmd_hook_ref "${1:-}" ;;
    check-hook)   cmd_check_hook "${1:-}" ;;
    install-hook) cmd_install_hook "${1:-}" ;;
    ''|-h|--help|help) usage; [ -n "$cmd" ] || return 2 ;;
    *) usage >&2; die2 "unknown command: $cmd" ;;
  esac
}

main "$@"
