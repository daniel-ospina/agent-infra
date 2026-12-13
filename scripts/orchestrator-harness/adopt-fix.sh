#!/bin/bash
# adopt-fix.sh <repo> <owner/repo> <pr> <branch>
# For a PR on an EXTERNAL (other-machine) branch: ensure a local worktree exists, then run the fix chain.
set -u
REPO="$1"; OR="$2"; PR="$3"; BR="$4"
O="${O:-$HOME/orchestrator}"
# ⛔ THE WORK ROOT (#2095, review of #3846 — follow-up P3). The controller exports `O` = its STATE dir
# and `O_WORK` = the harness root, where the fixer this file execs actually lives. This was the LAST
# launcher still building a SCRIPT path from `$O`, so on the exactly-split box this PR introduces the
# spawn 127'd into `logs/adopt-$PR.log` (and `$rc` reported that as the fixer's status) while every
# sibling was converted. `$O/logs` above and below is CORRECT as it stands — logs are state.
_AF_WORK="${O_WORK:-$O}"
export PATH=/opt/homebrew/bin:/usr/local/bin:$PATH
# ⛔ THE gh SHIM MUST STAY FIRST (#1988). The line above prepends the tool dirs, so a REAL gh in
# either of them outranks the seeded `$O_WORK/gh-rest` (Mac REST adapter) / `$O_WORK/gh-limit` (cell
# serialiser) for this launcher AND every gh its adopted fix chain inherits — a shim that is never
# resolved is an INERT layer: it reports protection and provides none. Re-assert both here, adapter
# last so `gh-rest` (which itself calls the same helper) wins where it exists.
# ⛔ THE WORK ROOT, NOT `$O` (#2095/#3846): on a state-dir instance `$O/gh-limit` is a directory that
# can exist without the adapters, so the shims would be dropped SILENTLY — the INERT layer this block
# exists to prevent. Guarded by `-d`, so a box that ships neither is unchanged.
if [ -d "${_AF_WORK:-$O}/gh-limit" ]; then PATH="${_AF_WORK:-$O}/gh-limit:$PATH"; fi
if [ -d "${_AF_WORK:-$O}/gh-rest" ]; then PATH="${_AF_WORK:-$O}/gh-rest:$PATH"; fi
mkdir -p "$O/logs"
cd "$REPO" || exit 1
SELF="$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")" && pwd)"
# ⛔ THE FOURTH CALLER OF THE GATED FIXER (#2762 review, P1/P2). This script built a worktree and
# fetched a branch BEFORE calling fix-one.sh, in whatever checkout `$1` named — so a mismatched pair
# did the wrong-repo work here, one layer above the assertion that was supposed to stop it, and then
# reported only an empty log. Assert the pair first; refuse before touching a branch.
. "$SELF/repo-target.sh" || { echo "[adopt-fix $PR] FATAL: $SELF/repo-target.sh missing (or its repo-slug.sh parser is) — refusing to adopt into a repo that cannot be asserted" >&2; exit 78; }
command -v repo_target_assert >/dev/null 2>&1 || { echo "[adopt-fix $PR] FATAL: $SELF/repo-target.sh is stale (no repo_target_assert) — refusing to adopt into a repo that cannot be asserted" >&2; exit 78; }
REPO_ABS="$(pwd -P)"
ADOPT_ASSERT_LINE="$(repo_target_assert "adopt-fix $PR" "$REPO_ABS" "$OR" "")"; ADOPT_ASSERT_RC=$?
printf '%s\n' "$ADOPT_ASSERT_LINE" >> "$O/logs/adopt-$PR.log"
if [ "$ADOPT_ASSERT_RC" -ne 0 ]; then
  echo "[adopt-fix $PR] fixer NOT started (REPO IDENTITY) — the checkout $REPO_ABS is not $OR; nothing fetched, no worktree built, no attempt consumed" >> "$O/logs/adopt-$PR.log"
  exit "$ADOPT_ASSERT_RC"
fi
# The worktree lifecycle helper (#2033): a failed `worktree add` here used to leave the branch — and
# for a foreign branch that is the ONE ref the adopt path just fetched, so the residue was durable.
# shellcheck source=/dev/null
. "$SELF/wt-lifecycle.sh" || { echo "[adopt-fix $PR] FATAL: $SELF/wt-lifecycle.sh missing — refusing to adopt without its rollback (#2033)" | tee -a "$O/logs/adopt-$PR.log"; exit 78; }
# ⛔ NAME THE DESTINATION (#3009): a bare `fetch origin "$BR"` leaves FETCH_HEAD and creates
# `refs/remotes/origin/$BR` only when the clone's configured refspec maps that source — true on a
# full clone, FALSE on a cell's single-branch clone (`remote.origin.fetch` = `+refs/heads/main:…`).
# The leading `+` tolerates the force-push a PR branch routinely gets. This fetch is what the
# NEXT block needs (`origin/$BR` must resolve), and what the peer lanes read.
git fetch origin "+refs/heads/$BR:refs/remotes/origin/$BR" --quiet --quiet 2>/dev/null || true
WT=".worktrees/adopt-$PR"
# `wt_provision` creates the worktree OR leaves nothing behind, ATTACHES the existing branch when it
# holds commits (the normal adopt case), and repairs a half-materialised/interrupted record instead of
# trusting it. It replaces the directory-name probe, which tested a NAME rather than a branch (#2033).
wt_provision "$REPO" "$WT" "$BR" "origin/$BR"
_wt_rc=$?
if [ "$_wt_rc" = 4 ]; then
  # ── THE PRE-START DISK REFUSAL (agent-infra#3395): nothing was created, so rc 77 makes this log
  # name the DISK gate rather than a materialisation failure. `worktree add` was never ATTEMPTED —
  # that is the property that makes the refusal free, and the reason it must not read as an add error.
  echo "[adopt-fix $PR] $WT_RESULT" | tee -a "$O/logs/adopt-$PR.log"
  # ⛔ THE REMEDY IS SELECTED FROM THE VERDICT, NOT HARDCODED (review round 5, P2 — MEASURED). BOTH
  # pre-start arms reach rc 4 with `REFUSED-UNKNOWN`: an unreadable `df`, and a half-deployed `$O`
  # missing `spawn-gate.sh` (`wt-lifecycle.sh`'s own arm pins that skew). This line used to tell the
  # operator to "reclaim space; this will NOT clear by waiting" for both — a remedy that CANNOT ARRIVE
  # for a broken probe or a version skew, which is the #2721 wrong-cause class this PR fixes one file
  # over in `fix-one.sh`. `$WT_RESULT` already names which arm refused, so the remedy is read from it.
  case "$WT_RESULT" in
    *REFUSED-UNKNOWN*)
      echo "[adopt-fix $PR] fixer NOT started (DISK admission, agent-infra#3395) — REFUSED-UNKNOWN: nothing was created, and this is NOT a full disk. The free-space probe could not answer, so check that \`df\` is on PATH and that this box's \$O carries spawn-gate.sh AND that the copy it carries DEFINES \`disk_admit\` — a presence check passes on an older copy that still refuses here (a half-deployed or skewed box fails closed here, #2033). Waiting will NOT clear it." | tee -a "$O/logs/adopt-$PR.log" ;;
    *)
      echo "[adopt-fix $PR] fixer NOT started (DISK admission, agent-infra#3395) — REFUSED-DISK: nothing created; reclaim space; this will NOT clear by waiting" | tee -a "$O/logs/adopt-$PR.log" ;;
  esac
  exit 77
fi
if [ "$_wt_rc" != 0 ]; then
  echo "[adopt-fix $PR] $WT_RESULT — cannot adopt $BR" | tee -a "$O/logs/adopt-$PR.log"
  exit 1
fi
echo "[adopt-fix $PR] worktree=$WT branch=$BR ($WT_RESULT) $(date)" >> "$O/logs/adopt-$PR.log"
bash "${_AF_WORK:-$O}/fix-one.sh" "$REPO" "$OR" "$PR" "$BR" >> "$O/logs/adopt-$PR.log" 2>&1
rc=$?
# ⛔ THE DEFERRAL CODE IS ONE NAMED CONSTANT, NOT A LITERAL REPEATED FOUR TIMES (review of PR #3237,
# finding 2). `spawn-gate.test.sh` now proves that no two gates in this deploy unit claim one code —
# and it can only do that for a code it can SEE. Four bare `exit 79`s were a claim no scanner could
# read, which is the same blindness that let 81 be claimed twice: a code nobody can enumerate is a code
# somebody will claim again. The VALUE is unchanged (79, unassigned elsewhere in scripts/).
# ⛔ AND IT IS DEFINED HERE, ABOVE THE `if` CHAIN — not beside the arms it serves. Under `set -u` an
# assignment that sits between one arm's `echo` and the next `elif` is part of THAT arm's body, so it
# is simply never executed on the paths that reach the other three: measured on the first cut of this
# change, `adopt-fix.sh`'s cross-box arm exited 1 ("ADOPT_DEFERRED: unbound variable") instead of 79.
ADOPT_DEFERRED=79
# 75 = the load gate refused to start the fixer (nothing ran, nothing consumed). 77 = the DISK gate
# refused it (#1765). 81 = the MEMORY gate refused it (#2387). 73 = the FORK gate refused it
# (agent-infra#2293). Name ALL FOUR here: the fixer's own line is inside fix-$PR.log, and this is the
# log a manual operator reads (#1720). They are not interchangeable — a load refusal is cleared by the
# box quietening, a memory refusal by resident lanes FINISHING, a disk refusal only by reclaiming
# space, and a fork refusal only by restarting or draining the BOX from outside — so reporting one as
# another sends the operator to wait for a remedy that cannot arrive.
# ⛔ 81, NOT 73 (review of #2591, P1 — the arm this block exists for had it backwards). The renumber
# AGENT_MEM_REFUSED 73→81 was applied in every sibling and not here, so this branch sat on the literal
# 73, which is AGENT_FORK_REFUSED: a box out of PROCESSES was reported as "memory", i.e. WITH THE
# OPPOSITE REMEDY — precisely the false-cause class the comment above says this block prevents — while
# a real memory refusal (81) matched no arm and fell to `exit "$rc"` writing NO LINE AT ALL.
# `fix-one.sh` propagates the gate's own code (`exit "$ar"`), so both codes really do arrive here.
# Read them from the helper's own variables, tolerantly, for the $O-skew reason `fix-one.sh`'s and
# `lane.sh`'s arms give: this script sources no gate today, so the default is what a caller normally
# gets — and if it ever sources one, a pre-#2387 copy defines no AGENT_MEM_REFUSED, where the default
# keeps the arm inert on a tree that can never return 81 instead of aborting under `set -u`.
if [ "$rc" = "${AGENT_MEM_REFUSED:-81}" ]; then
  echo "[adopt-fix $PR] fixer NOT started (MEMORY gate) — available memory is below MEM_MIN_AVAIL_MB. This clears when resident lanes finish, NOT by waiting for load; the reading and the floor are in fix-$PR.log." >> "$O/logs/adopt-$PR.log"
elif [ "$rc" = "${AGENT_FORK_REFUSED:-73}" ]; then
  # ⛔ A FORK REFUSAL IS NAMED, NOT LEFT TO FALL THROUGH (the same P1). It is neither a memory nor a
  # load refusal and its remedy exists nowhere on this box: the box cannot start the retry it is being
  # told to wait for, so the operator must restart or drain it from OUTSIDE. `fix-one.sh` writes its
  # fork line to fix-$PR.log only, so without this arm this log got no line — the silence the
  # capability arm below was added to end.
  echo "[adopt-fix $PR] fixer NOT started (FORK gate) — this box is out of PROCESSES (agent-infra#2293) and cannot start the retry, so waiting will NOT clear it: restart or drain the BOX from outside. Nothing was pushed and no attempt was consumed; the reading is in $O/logs/fix-$PR.log." >> "$O/logs/adopt-$PR.log"
elif [ "$rc" = "75" ]; then
  echo "[adopt-fix $PR] fixer NOT started (load gate) — re-run when 1-min load is below MAX_LOAD" >> "$O/logs/adopt-$PR.log"
elif [ "$rc" = "71" ]; then
  # ⛔ THE CAPABILITY REFUSAL (#2935) IS THE ONE THIS SCRIPT COULD NOT NAME AT ALL (review of #2991,
  # P1): `fix-one.sh` propagates the gate's own code, so 71 reached the manual operator's log as NO
  # LINE — a run that did nothing, silently. Waiting does not clear it, so it must not be folded into
  # the load arm above.
  echo "[adopt-fix $PR] fixer NOT started (CAPABILITY gate) — this box could not complete one model call and RETURN (#2935); see the [capability-gate] REFUSED line in $O/logs/fix-$PR.log for which reading refused. Waiting will not clear it: repair the box (installed pi/extension set, provider credential) or dispatch the PR elsewhere." >> "$O/logs/adopt-$PR.log"
elif [ "$rc" = "72" ]; then
  # A worktree that exists but is the wrong repo (or a branch the target repo does not have) is
  # refused by fix-one.sh with 72. Name it in the log the manual operator reads (#1720/#2694).
  echo "[adopt-fix $PR] fixer NOT started (REPO IDENTITY) — the worktree/branch is not $OR; nothing pushed, no attempt consumed. See $O/logs/fix-$PR.log." >> "$O/logs/adopt-$PR.log"
elif [ "$rc" = "77" ]; then
  # ⛔ CODE 77 IS THREE CONDITIONS, AND THIS ARM NAMED TWO (review round 6, P2 — MEASURED). The third
  # arrived with agent-infra#3395: `fix-one.sh` now refuses BEFORE creating a worktree, and its log
  # carries `[disk-admit] REFUSED-DISK(...)` / `REFUSED-UNKNOWN` — there is NO `[disk-gate] REFUSED`
  # line on that path, so the old sentence sent the operator to grep a string that is absent, which is
  # the same wrong-cause class the round-1 fix above this one exists for (#2721).
  # Round 1 (P2) established the first two: below the floor, and above it without the headroom for one
  # lane's tree (`DISK-NOHEADROOM`, agent-infra#2721). Naming only the floor told the operator a full
  # filesystem was the cause when it was not.
  echo "[adopt-fix $PR] fixer NOT started (DISK gate) — one of THREE: (a) the filesystem is below DISK_MIN_FREE_MB, (b) it has no headroom for one lane's dependency tree (DISK-NOHEADROOM), or (c) the worktree was refused BEFORE it was created (agent-infra#3395 — nothing was attempted, no worktree and no branch). The spawn log names which: '[disk-gate] REFUSED' for (a)/(b), '[disk-admit] REFUSED-DISK' or 'REFUSED-UNKNOWN' for (c). " >> "$O/logs/adopt-$PR.log"
  # ⛔ THE REMEDY FOLLOWS THE CAUSE ON THIS LINE TOO (review cycle 10, P2 — MEASURED). The summary
  # above names REFUSED-UNKNOWN as one of THREE causes, but the sentence below it used to prescribe
  # ONE remedy — "Reclaim space (…prune --caches, and --scratch for /tmp); waiting will NOT clear it" —
  # for all three. For the UNKNOWN cause that remedy CANNOT ARRIVE: the probe could not answer, or
  # `spawn-gate.sh` is missing, and no amount of pruning fixes either. That is the #2721 wrong-cause
  # class the three rc-4 arms were fixed for, left standing in the one line this file's own comments
  # call "the log a manual operator reads (#1720)". The `_c77` arm in disk-admission.test.sh PINNED
  # the conflation rather than noticing it, so it is extended to assert the distinction.
  echo "[adopt-fix $PR] remedy follows the cause, not this line: for (a), (b) and 'REFUSED-DISK' it is space -- run 'cloud-cell-supervisor.sh prune --caches' (and --scratch to clear /tmp). For 'REFUSED-UNKNOWN' it is NOT a full disk -- the free-space probe could not answer, or this box's \$O is missing spawn-gate.sh or carries a copy that predates \`disk_admit\` (a half-deployed or skewed box fails closed, #2033) -- so pruning will NOT clear it and the fix is to check that \`df\` is on PATH and that \$O carries spawn-gate.sh WITH \`disk_admit\` defined in it. Waiting clears none of them." >> "$O/logs/adopt-$PR.log"
# ⛔ THE STALE-CHECKOUT REFUSAL (85) IS NAMED HERE FOR THE REASON THE 71 ARM BELOW RECORDS (#3932's
# review, P2). `fix-one.sh` propagates the gate's own code, so 85 reached the manual operator's log as
# NO LINE — a run that did nothing, silently — exactly the defect this file's 71 arm was added to end.
# ⛔ AND THE REMEDY NAMES THE ARTIFACT THE READING WAS TAKEN IN (#3932's review, P2-4). `spawn-gate.sh`
# names `WIP_PATH` here, and on THIS path `WIP_PATH` is the FIXER'S WORKTREE — a worktree on the PR
# BRANCH, not a base cut from `origin/main`. The base-path remedy ("cut the worktree from origin/main")
# is DESTRUCTIVE on that artifact: it discards the very PR the fixer was dispatched to repair, and a PR
# branch >MAX_BEHIND behind is precisely the state that gets a fixer dispatched. So the sentence below
# says merge, never re-cut. Tolerant default for the same $O-skew reason as the arms above.
elif [ "$rc" = "${AGENT_STALE_CODE_REFUSED:-85}" ]; then
  # ⛔ AND ONLY A BASE CAN REACH THIS (review of 38f24c074, P1 — fixed in `cell-lane-preflight.sh`). The
  # probe now classifies the tree it measured and refuses ONLY `role=base`; a worktree that already
  # carries commits of its own (`role=branch` — the NORMAL shape on this path, since `$WT` is checked out
  # on the PR branch) is reported as `stale_base=1` and ADMITTED, because integrating `origin/main` is
  # the work the fixer was dispatched to do and a refusal there could never clear itself. So a line here
  # means the reading said `role=base`: nothing has been built in that worktree yet. The remedy is still
  # never a re-cut — a re-cut discards anything the fixer left uncommitted, and nothing about this
  # refusal requires it.
  echo "[adopt-fix $PR] fixer NOT started (STALE-CODE gate) — this box completed the model call but the checkout it measured is a BASE more than CELL_PREFLIGHT_MAX_BEHIND commits behind origin/main (#3932), so work done from it produces a plausible log and a WRONG diff. The repo, the distance AND the role are on the [capability-gate] REFUSED line in $O/logs/fix-$PR.log, and `role=base` there is why it refused at all: a worktree that already carries commits of its own (a PR branch — the normal shape on this path) is REPORTED as `stale_base=1` and ADMITTED instead, because merging main is the fixer's assigned work. Waiting will NOT clear it and, in the measured fleet state (every cell hundreds of commits behind), a PEER will not either — so do NOT dispatch the PR elsewhere. Bring that worktree up to date with 'git -C <that worktree> merge origin/main' (a fast-forward when it carries no commits of its own), push and re-run. Do NOT re-cut the worktree from origin/main — that discards any uncommitted work the fixer left behind. Nothing was consumed." >> "$O/logs/adopt-$PR.log"
# ⛔ THE HARNESS/MISMATCH REFUSAL (83) IS THE OTHER CODE THIS FILE DROPPED SILENTLY (#3932's review, P2
# measured 83 to have the same pre-existing gap; closed here rather than filed, because it is one `elif`
# in the shape of its neighbours and the operator's log is the artifact the gap costs). `fix-one.sh`
# classes 83 as a HARNESS defect — a caller/deployed-helper disagreement, or an unresolvable capacity.sh —
# and its remedy is a verified redeploy, which is neither a box repair nor a peer hand-off.
elif [ "$rc" = "${AGENT_HARNESS_SKEW_REFUSED:-83}" ]; then
  echo "[adopt-fix $PR] fixer NOT started (HARNESS/MISMATCH gate) — this fixer's caller and the deployed cell-lane-preflight.sh do not agree (usage/version skew, or a corrupt copy), so no measurement was possible (agent-infra#2991), OR the spawn gate could not resolve capacity.sh at all. This is a HARNESS defect on every box that runs the pair, not a property of this box and not a finding about this PR: do NOT dispatch the PR elsewhere. Sync the helper pair with a VERIFIED redeploy — bash scripts/orchestrator-harness/deploy-harness.sh --repo . --o \$O — and re-run. Nothing was consumed; see $O/logs/fix-$PR.log." >> "$O/logs/adopt-$PR.log"
# ⛔ AND THE BRIEF REFUSAL (80) — THE SAME SILENCE, THE SAME FILE, FOUND BY THE CENSUS ARM THIS CHANGE ADDS
# (`spawn-gate.test.sh`: every code the FIXER classifies must have an ARM here). It is a harness defect in
# the brief's own build, so its remedy is neither a box repair nor a peer hand-off — and without this arm
# the operator's log got no line for it either.
elif [ "$rc" = "${AGENT_BRIEF_REFUSED:-80}" ]; then
  echo "[adopt-fix $PR] fixer NOT started (BRIEF gate) — the generated fixer brief failed brief-gate.sh: a HARNESS defect in the brief's own build (missing research contract / previous-work block), NOT a capacity refusal and NOT a finding about this PR. The [brief-gate] block in $O/logs/fix-$PR.log names every missing element. Do NOT dispatch the PR elsewhere and do not repair the box — fix the brief's build and re-run. Nothing was consumed." >> "$O/logs/adopt-$PR.log"
# ⛔ THE DISPATCH DEFECT (86) — THE SAME SILENCE, ONE MORE CODE (agent-infra#4182 arm 3, measured
# 2026-11-21, the refusal repaired for #4190 review F1). `fix-one.sh` refuses before any work when the
# PR number it was handed is not a pull request in this repo — TWO reads, and the refusal rests on the
# SECOND one DENYING that the number is an issue: the PR read consumed the number and produced nothing,
# and the issue projection came back as an ISSUE (`…/issues/<N>`). Without this arm a manual
# `adopt-fix <PR>` on such a number exited 86 with NO LINE in the log the manual operator reads
# (#1720) — and its remedy is neither a box repair nor a redeploy, which is why it is not folded into
# 83 or 78: it is a RE-DISPATCH with a real PR number.
elif [ "$rc" = "${AGENT_NOT_A_PR_REFUSED:-86}" ]; then
  echo "[adopt-fix $PR] fixer NOT started (NOT-A-PR) — $OR has no pull request numbered $PR: the PR read produced no resource for it AND the number's issue projection is an ISSUE (…/issues/$PR), not a pull request. This is a DISPATCH defect — an ISSUE number routed to the PR fixer, not a repair and not a property of this box, so nothing was consumed and no fixer ran. Re-dispatch with a real PR number (gh pr list --repo $OR --search ...), or route the number to the ISSUE path; see $O/logs/fix-$PR.log. A pure typo is deliberately NOT refused (an unreadable read is not an absence), so this arm never fires for one." >> "$O/logs/adopt-$PR.log"
elif [ "$rc" = "${AGENT_NETWORK_REFUSED:-87}" ]; then
  echo "[adopt-fix $PR] fixer NOT started (NETWORK gate) — preflight proved unanimous deterministic DNS/TLS failure on this box (agent-infra#2833). Waiting will NOT clear a broken resolver: run 'bash scripts/lib/cell-dns-diag.sh' on this box, or dispatch the PR to a healthy peer. Nothing was consumed; see $O/logs/fix-$PR.log." >> "$O/logs/adopt-$PR.log"
# ⛔ NO `pi` ON PATH (127) — THE SAME SILENCE, ONE MORE CODE (agent-infra#4416). `fix-one.sh` now names
# this refusal, and without an arm here a manual `adopt-fix <PR>` would print NO line into the log this
# script exists to fill (#1720) for a run that did nothing. It is a LITERAL, not a `*_REFUSED`
# constant: 127 is the SHELL's exec status rather than a harness refusal, which is also why the census
# that requires every `${AGENT_*_REFUSED:-…}` the fixer classifies to have a row here does not see it.
# The remedy is neither a box repair nor a redeploy of the helper pair — it is the PATH.
elif [ "$rc" = "127" ]; then
  echo "[adopt-fix $PR] fixer NOT started (NO pi ON PATH, rc 127) — the exec itself failed, so no agent ran and nothing was pushed. This is a CONFIG break, not capacity and not a finding about this PR: fix PATH (or re-run the farm/install.sh) rather than waiting, then re-run. Nothing was consumed; see $O/logs/fix-$PR.log." >> "$O/logs/adopt-$PR.log"
# ⛔ THE 79 DEFERRALS ARE NAMED IN THE LOG THE OPERATOR READS (#2333 cycle 6 review, P2).
# `fix-one.sh` exits 0 for each of them ON PURPOSE — a deferral is not an error the controller should
# retry, and the controller books the refund through the bail marker — so `adopt-fix <PR>` would return
# SUCCESS with nothing pushed, and the only line saying why sits in `fix-$PR.log`, which is NOT the log
# a manual operator reads (#1720). Nothing in the controller reads this script's status.
# ⛔ The code is 79, NOT 76: 76 is `PI_GATE_REFUSED` (spawn-gate.sh:318) — the SPAWN POINT's load
# refusal, which callers translate to 75. Reusing it here would make an operator who applies the
# repo's documented 76 mapping wait for load to fall while the real cause is a PR-owner LOCK, which no
# amount of waiting for the box to quieten will clear — the exact wrong-cause class this block exists
# to fix (#2333 review). 79 is claimed by no other gate in this deploy unit — `spawn-gate.test.sh`
# proves that across every shipped helper, which is why the code is a NAMED constant here (`ADOPT_DEFERRED`)
# rather than a literal a scanner cannot enumerate.
# ⛔ AND THERE IS NO CI-QUEUE ARM ANY MORE (#2927, and #2928's review): `fix-one.sh` no longer reads
# the CI queue, so it can never write `DEFERRED by the CI-queue gate`. The arm that used to sit here
# was UNREACHABLE — and worse than dead, because its message told a manual operator to "re-run when
# the queue drains" for a refusal that no longer exists, while a real deferral fell through to the
# `… && next` branch it was meant to stop. A reader that outlives its writer is the failure mode; the
# census that catches the next one is in `ci-queue.test.sh` (j4).
# ⛔ AND THE PR-OWNER LOCK IS THE THIRD, NAMED FOR THE SAME REASON (review of PR #2576, P2).
# `fix-one.sh` now defers — also rc=0, also nothing pushed — when a LANDER holds
# `mergeclaim-<PR>.lock`, because a push there would move the head out from under the attestation the
# lander is landing. Without this arm an operator reading `adopt-$PR.log` (the log THIS script exists
# to fill, #1720) saw no line at all and got SUCCESS for a run that did nothing, and a `… && next`
# chain took the wrong branch. It is 79: a deferral stops the chain, and a deferral that will clear by
# itself is exactly what 79 says.
# The token is `DEFERRED: the LANDER` — `fix-one.sh`'s deferred line is `[fix <PR>] DEFERRED: <why>`, so
# this matches the CAUSE, never a substring shared with the `DEFERRED: the PR-owner lock` arm below.
elif [ "$rc" = "0" ] && grep -q 'DEFERRED: the LANDER' "$O/logs/fix-$PR.log" 2>/dev/null; then
  echo "[adopt-fix $PR] fixer NOT started (PR-OWNER lock) — a lander owns this PR right now (review/record/merge in flight), so nothing was pushed and no attempt was consumed; the holder and the reason are in $O/logs/fix-$PR.log. Re-run once the lander finishes (it lands the PR, or refuses and releases)." >> "$O/logs/adopt-$PR.log"
  exit "$ADOPT_DEFERRED"
elif [ "$rc" = "0" ] && grep -q 'DEFERRED: the PR-owner lock' "$O/logs/fix-$PR.log" 2>/dev/null; then
  # ⛔ THE REPAIR IS NAMED (review of PR #2576, cycle 2 — P2). A STALE claim is now TAKEN OVER by
  # `fix-one.sh` itself (#2574 (b)), so this arm is reached only when the takeover lost a race with a
  # peer that reclaimed it first, or when the record's content could not be proven dead (empty — a
  # lander mid-claim — or unparseable). Neither is a state `adopt-fix` can fix by retrying blindly, and
  # the reclaim the older wording promised (the controller's next dispatch) never comes on this
  # surface, because this script exists for the case where nothing is dispatching the PR.
  echo "[adopt-fix $PR] fixer NOT started (PR-OWNER lock, not reclaimable) — the lock's holder could not be proven dead (empty/unparseable content, so it is treated as LIVE), or the takeover displaced a peer's claim and could not restore it; nothing was pushed and no attempt was consumed. If this persists and NO worker is live, REPAIR: confirm none is running (pgrep -af 'fix-one.sh|merge-one.sh|cloud-cell-doctor.sh' — a live FIXER also holds this lock, for the whole agent run), then rm -f \"$O/state/mergeclaim-$PR.lock\" and re-run. The exact line is in $O/logs/fix-$PR.log." >> "$O/logs/adopt-$PR.log"
  exit "$ADOPT_DEFERRED"
# ... and a REFUSAL that can never clear by itself is named here too, with its own repair. It is NOT
# refundable in fix-one.sh (a re-dispatch cannot change a lock path that is not a lock file, or an
# unwritable state dir), so an operator who only sees "success" would re-run it for ever.
# ⛔ BUT DO NOT PROMISE A PARK THIS SURFACE CANNOT PRODUCE (review of PR #2576, P3): `adopt-fix` calls
# fix-one positionally, so `CTRL=0` — no attempt was booked here, and no controller is dispatching (that
# is this script's premise). The consequence exists on the CONTROLLER path only, and the operator must
# not wait for a park that cannot arrive.
elif [ "$rc" = "0" ] && grep -q 'REFUSED (NOT refundable' "$O/logs/fix-$PR.log" 2>/dev/null; then
  echo "[adopt-fix $PR] fixer NOT started (PR-OWNER lock, UNUSABLE) — the lock path cannot be read or created, which no re-dispatch can change, so fix-one.sh does NOT refund it (a CONTROLLER-dispatched run would consume an attempt and park the PR for a human; this manual run booked nothing, so nothing was consumed here). Nothing was pushed. The repair command is in $O/logs/fix-$PR.log." >> "$O/logs/adopt-$PR.log"
  exit "$ADOPT_DEFERRED"
# ⛔ THE CROSS-BOX REFUSAL IS THE FOURTH, AND IT WAS THE ONE STILL REPORTING SUCCESS (review of PR
# #2576, P3). `fix-one.sh` refuses — also rc=0, also nothing pushed — when another BOX already holds
# `refs/claims/<PR>-<head12>`, and its line is `cross-box fixer claim REFUSED: …`, with no `DEFERRED`
# token of its own. Without this arm the operator's log got no line and the exit status said
# SUCCESS for a run that did nothing — the same class the two arms above were added to close.
elif [ "$rc" = "0" ] && grep -q 'cross-box fixer claim REFUSED' "$O/logs/fix-$PR.log" 2>/dev/null; then
  echo "[adopt-fix $PR] fixer NOT started (CROSS-BOX claim) — another box is already fixing this head, so nothing was pushed and no attempt was consumed; re-run once that worker finishes or its lease expires. The holder and the head are in $O/logs/fix-$PR.log." >> "$O/logs/adopt-$PR.log"
  exit "$ADOPT_DEFERRED"
fi
# ⛔ Exit with the FIXER's status, EXPLICITLY. `origin/main` ended on the fixer invocation above, so
# `$?` was already the fixer's. The reporting block ABOVE was added by this change, and an `if` with
# a false condition and no `else` returns 0 — measured: `if [ "$rc" = "75" ]; then echo x; fi`
# returns 0 for BOTH `rc=0` and `rc=75`. So the reporting line, made the last command, would have
# reported the load refusal it exists to NAME as a SUCCESS: a wrapper doing `adopt-fix.sh … && next`
# then takes the wrong branch and the exit code says the opposite of the log (#1720 review).
# `exit "$rc"` restores the contract rather than relying on the last command's status.
exit "$rc"
