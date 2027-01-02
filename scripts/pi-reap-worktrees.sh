#!/usr/bin/env bash
# pi-reap-worktrees.sh — reap provably-reclaimable git worktree checkouts (#1095).
#
# Why this exists: on 2026-09-15 the `tortoise` repo had 407 worktrees and
# `.worktrees/` was 179 GB against ~2 GB of repo content; the working tree held
# 2,363,772 files and `find . -type f | wc -l` took 188 s. A manual sweep
# removed 163 worktrees with zero data loss — but nothing prevented
# regeneration. This is the reclamation mechanism.
#
# POLICY CONTRACT (per issue #1095). A worktree is removed ONLY when ALL hold:
#   * clean        — `git status --porcelain --ignored=traditional -unormal` is
#                    empty except declared-EPHEMERAL root entries
#   * unreferenced — no live process holds the path (ps argv + a bounded lsof
#                    cwd probe) and the branch is not an open PR head ref
#   * reachable    — the commits survive the checkout's deletion: merged to
#                    main, OR on a NAMED BRANCH (`git worktree remove` deletes
#                    the checkout, NEVER the branch), OR a detached HEAD whose
#                    SHA is held by a `refs/heads/*` ref. A detached SHA on no
#                    such ref would be ORPHANED => preserve — including when the
#                    checkout's directory is already gone, because the admin
#                    record's HEAD is the last thing holding that commit.
#                    A holder OUTSIDE refs/heads/* is PRESERVE: the claim would
#                    be revocable (F3 / #1104) — `fetch --prune` drops
#                    refs/remotes/*, `fetch --prune --prune-tags` drops a
#                    local-only tag, `stash drop` refs/stash, `bisect reset`
#                    refs/bisect/*. Reason is `remote-only-ref` for
#                    refs/remotes/* and `revocable-ref` otherwise, and the ref
#                    is NAMED in both.
#                    ⛔ EXCEPT WHEN THE REMOTE ITSELF STILL HOLDS THE HEAD (#3041).
#                    `refs/remotes/<remote>/<branch>` is a FETCH CACHE — it proves
#                    `<branch>` existed at the last fetch, in neither direction. The
#                    question a removal actually asks is "can this commit still be
#                    recovered after the checkout is gone?", and one bounded
#                    `git ls-remote --heads <remote> <branch>` answers it directly: when
#                    the remote's own `refs/heads/<branch>` IS the worktree's HEAD sha,
#                    `git fetch <remote> <branch>` restores everything, so the row is
#                    REMOVE-eligible with reason `remote-holds:<remote>/<branch>`.
#                    MEASURED 2026-10-29 on pi-cell-4: `examined=52 classified=52
#                    remove=0 preserved=52`, every row held only by a remote-tracking
#                    ref, and the box then reached 0 bytes free — no cell could
#                    dispatch a worker. An operator reclaimed 62 of those checkouts by
#                    hand (7.7 GB, zero lost commits). The probe is FAIL-CLOSED: any
#                    failure, timeout, empty output, or sha MISMATCH falls through to
#                    `remote-only-ref` => PRESERVE. A local tracking ref that disagrees
#                    with the remote is the stale-cache case, and it preserves.
#   * aged         — HEAD commit strictly older than REAP_WT_AGED_DAYS (7),
#                    EXCEPT when HEAD is MERGED (refs=merged) or
#                    PATCH-EQUIVALENT: those are the proofs the work landed,
#                    so the age floor has nothing left to protect and such a
#                    checkout can be reclaimed the same day.
#                    REAP_WT_MERGED_AGE_DAYS (0) is the floor for both. A lane
#                    SCRATCH checkout (`wt-*` / `cell-wt-*`, #2354) has its floor
#                    CAPPED at REAP_WT_SCRATCH_AGE_DAYS (1) when that is lower: a
#                    dead lane's scratch dir is not a week's worth of review
#                    surface. The cap only ever LOWERS — a value above the floor in
#                    force has no effect (so 14 does not mean "keep longer"), and a
#                    merged/patch-equivalent scratch row keeps the merged floor.
#   * DISPOSABLE-CLEAN (RULE D, ARMED BY ENV, DEFAULT OFF) — the 7-day dial is an
#                    abandonment PROXY, and on a CLEAN checkout the property it stands in for is
#                    already proved:
#                    rule 2 refuses uncommitted work, rule 1 / rule 7 / live-cwd /
#                    live-claim refuse a live holder, rule=P refuses an open PR, and
#                    `refs=` proves the commits survive the checkout. So a clean,
#                    holder-free, non-open-PR checkout has its floor CAPPED at
#                    REAP_WT_DISPOSABLE_AGE_MINUTES when that is armed (0 = off, the
#                    default; 720 = 12 h is the recommended arm). ⛔ ITS SCOPE IS NARROWER
#                    THAN "A CLEAN CHECKOUT": it applies only where the AGED floor is the
#                    one in force. A MERGED or PATCH-EQUIVALENT head keeps its own
#                    (0-day) floor — a separate, deliberate decision this rule does not
#                    revisit — and a LANE SCRATCH checkout (`wt-*` / `cell-wt-*`, #2354)
#                    keeps REAP_WT_SCRATCH_AGE_DAYS (1 d), because that cap already
#                    lowered its floor and this rule never RE-decides a floor another rule
#                    set. ⛔ THAT EXEMPTION CARRIES A CONDITION, and it is the code's, not
#                    this paragraph's: `floor_src=scratch` is set only where the scratch cap
#                    actually LOWERED the floor, i.e. `REAP_WT_SCRATCH_AGE_DAYS` <
#                    `REAP_WT_AGED_DAYS`. With the two dials EQUAL — a legal pairing, e.g.
#                    `--aged-days 1` against the 1-day default — no cap was applied, the
#                    row's floor came from the AGED dial, and an armed RULE D lowers it like
#                    any other aged row (still clean-gated, still marked `floor=…m(ruleD)`).
#                    It only ever LOWERS a floor —
#                    and a floor already at 0 (`REAP_WT_AGED_DAYS=0`, a box that reaps
#                    clean rows immediately) STAYS 0, so the rule is INERT there rather
#                    than quietly raising a 12 h cooldown onto the most aggressive age
#                    setting. `0` disables it and restores the pre-rule behaviour exactly.
#                    Every row DECIDED BY THE AGE FLOOR prints `floor=<n>m(<rule>)` so the
#                    policy that decided it is legible after the fact (a row that never
#                    consulted a floor — an open PR, a dirty tree, a live holder — prints
#                    none).
#
# LANE RESIDUE (agent-infra#2033) — THE CLASS THIS REAPER USED TO KEEP FOR EVER
# ---------------------------------------------------------------------------
# A failed or aborted LANE leaves a worktree and/or a branch behind, and the
# collision pre-flight infers "in flight" from exactly those two surfaces — so
# the residue makes a FREE issue permanently undispatchable, on every box:
#
#   #8090 -> VERDICT: COLLISION
#     [local branches]  refs/heads/feat/8090-tm — matched issue-number (8090) — 0 commit(s) ahead
#     [local worktrees] …/.worktrees/tm-8090 [refs/heads/feat/8090-tm] (age=2.4h)
#
# ZERO commits ahead — the branch holds no work at all. Three shapes were
# MEASURED on 2026-10-18, and before this change EVERY one of them was PRESERVEd
# for ever by the gates above (which were right about the datum and wrong about
# the meaning — that is why they are not weakened, they are joined by evidence):
#
#   ghost            clean, 0 commits ahead, branch `feat/<N>-tm`. Reclaimable
#                    already under the merged floor — but the reaper "never
#                    deletes branch refs", so it removed the checkout and LEFT
#                    THE BRANCH, which is the surface the pre-flight reads. The
#                    block survived the reap. That is the defect (#2033).
#   interrupted-add  `git worktree add` killed mid-checkout: the record is
#                    LOCKED with the reason `initializing` (git removes that
#                    lock when the checkout completes), the directory is a
#                    PARTIAL materialisation, and every not-yet-written file
#                    reads as `D` in `git status`. So it classified `dirty`
#                    (or `worktree-locked` once the lock was noticed) and was
#                    preserved for ever — while `dispatch-merge.sh`'s old
#                    directory probe saw a registered record and spawned the
#                    lane INTO it. The lock's `initializing` reason is positive
#                    evidence that no work can exist there: the add never
#                    returned.
#   abandoned-wip    0 commits ahead and a DIRTY tree — the lane never
#                    committed. 24 of these were measured in one repo. Reaping
#                    one means destroying the only copy of uncommitted work, so
#                    it is NOT part of the ordinary pass: it needs the verified
#                    backup below AND an explicit `--reap-abandoned-wip`.
#
# The lane-residue classes are recognised by the branch name the harness itself
# creates (`REAP_WT_LANE_BRANCH_RE`, default `^refs/heads/feat/[0-9]+-tm$`).
# That narrowness is deliberate: a general "0 commits ahead" rule would collide
# with `cleanup-stale-branches.sh --scope local`, which owns branch-only
# cleanup and classifies it from GitHub PR state — a signal this script does
# not have. A record whose branch does not match is handled exactly as before.
#
# LIVE CLAIMS (the veto that makes the branch delete safe). Every record whose
# branch names an issue number (the digits in `feat/8090-tm`, or any digits
# after the last `/`) is checked against the fleet's cross-box claim registry,
# `refs/claims/issue-<N>` on origin — `claims.sh` is the reference
# implementation of the lease, and the polarity here is ITS polarity (an
# absent, zero, non-numeric or 19+-digit lease is LIVE, never free). A LIVE
# claim PRESERVEs the record: the issue is in flight, and a worktree created
# seconds ago by a dispatch is clean, 0 commits ahead and merged — exactly this
# class. The registry is unverifiable (no network)? Then the lane-residue
# classes are PRESERVED (`claim-unverified`), never removed on a guess.
#
# BRANCH DELETION — AND THE DEPARTURE IT IS. The policy above says this script
# "never runs `git branch -D`", and that stays true: the branch half of a
# lane-residue record is removed with `git update-ref -d <ref> <expected-oid>`
# (the atomic compare-and-delete `branch_reaper.py` uses), and ONLY when the
# ref is PROVEN to be 0 commits ahead of the main ref — i.e. it holds no commit
# that main does not have, so the delete cannot lose work, and a ref that MOVED
# is refused. What the old rule protected was the commits; a 0-ahead branch
# holds none. LEFT ALONE: everything that is not lane residue — a merged
# feature branch, a closed PR's tip, a branch held by an open PR — keeps its
# ref, which is why this is not a general branch reaper.
# OVERRIDES: "a worktree reaper never deletes a branch ref" — the retained
# branch IS the residue the pre-flight counts (#2033), so the 0-ahead
# lane-owned ref is deleted with the checkout, by CAS, only after the commits
# are proven to survive on the main ref.
# Anything failing clean / reachable / unreferenced is SURFACED with its
# deciding reason and NEVER auto-removed.
#
# ── STALLED REVIEW LIST AND THE BOUND (agent-infra#2179) ──────────────────────────────────────
# A release that never happens is not a preserve, it is a BLOCK: a lane-residue record that holds a
# branch naming an issue keeps that issue un-dispatchable on every box, and the pass that leaves it
# in place must say so. #2179 fixes both halves — a short, per-class floor for the 0-commits class
# (done by #2033's ghost/abandoned-wip classes above) and a REVIEW LIST for what the floors do not
# reach.
#
# THE BOUND, STATED: a lane-residue record must resolve — completed, released, or explicitly parked
# with an owner — within ITS CLASS FLOOR PLUS ONE SWEEP. The pass ASSERTS it in the only direction it
# can be asserted from here: a record it RELEASES is removed AND its 0-ahead lane ref deleted, so the
# issue it named is dispatchable again on the next pre-flight; a record it does NOT release is either
# inside its floor (nothing to assert yet — the next sweep acts) or on the STALLED list, NAMED with
# its class, its age, the class floor it is at or past, and the reason no later pass will move it —
# plus the ISSUE whose branch it holds, except where the branch carries no issue number at all
# (`issue=?`; reachable under a `REAP_WT_LANE_BRANCH_RE` override, stated at the token and in the
# legend, so this sentence must not promise more than the row prints).
#
# WHAT PUTS A RECORD ON THE LIST — only 0-commits-ahead lane residue (`refs=merged`, i.e. the branch
# holds no commit the main ref does not), PAST its class floor, and only when this pass could not
# release it:
#   * `--reap-abandoned-wip` unarmed and a dirty tree past the WIP floor => why=opt-in-off
#   * the STASH abstention withheld it, past the floor                      => why=withheld-by-abstention
#     ⛔ ONLY THE STASH ARM EARNS THAT TOKEN, and the header said "stash / unpushed" for ten rounds
#     (review round 12, PR #3881). `abstain_gate` appends the token in its stash arm alone (`:3493`);
#     its unpushed arms deliberately carry none — `unpushed-unverifiable` abstains without one, and the
#     readable `unpushed=N` arm "decides nothing" and returns 1, so the row is released. Naming the
#     unpushed arm here described a `why=` value no code path can produce.
#   * the tree holds NON-REGENERABLE IGNORED data, past the WIP floor    => why=ignored-data-held
#     (no flag moves that class at all — `--reap-abandoned-wip` only enters the DIRTY case — so it is
#     the same "blocked for ever" shape, and `ignored-artifact` was measured as the largest preserve
#     bucket in a real pass: `reasons=ignored-artifact:70`, 20,557 MB, `:876-880`)
#   * an INTERRUPTED ADD whose stash entry outlived it — class `interrupted-add`, and the same
#     `why=withheld-by-abstention` (review round 7, PR #3881). ⛔ ONLY ITS `refs=merged` HALF: that
#     arm also admits `branch-retained:*`, whose branch still HOLDS commits and is therefore not
#     0-ahead residue at all. A stash entry is released by nothing (`stranded_stash_for` re-reads the
#     same register on every later pass), so a `merged` interrupted add withheld by it blocked its
#     issue for ever while the pass printed `stalled=0`.
# `floor=` is the class floor that record is AT OR PAST, so every emitted value is a real, APPLIED
# floor from `--help`'s operator-settable vocabulary — all three of them, which is why the third had
# to be added there — never a bound that could not be applied (review round 2, PR #3881: an earlier
# revision printed hour floors for records whose age could not be read).
# ⛔ "AT OR PAST", NOT "PAST" (review round 8, PR #3881): the hour floors are compared strictly
# (`> floor`, `<= floor` returns early) and printed CEILINGED, so a row there is always past its
# floor; the interrupted-add arm's own gate is `-ge` on the class's seconds, so a record at exactly
# 1800 s IS listed and reads `age=1800s floor=1800s` — a header that said "past" would deny a row
# this file prints. The distinction is invisible to an operator and load-bearing to a reader.
# ⛔ THE ONE SUB-HOUR FLOOR IS STATED IN SECONDS (`floor=1800s`): the interrupted-add floor is
# `REAP_WT_STALE_INIT_SECONDS` (1800), and rounding it into hours would print `age=1h floor=1h` for
# every record in (1800s, 3600s] — the exact "at its floor" ambiguity `age_h_ceil` exists to remove.
# `age=` always carries the unit its own row's floor is stated in, so the two are comparable — and
# the legend printed directly UNDER the rows states that unit too, because the row and its legend are
# ONE contract read together (round 8: the legend said `floor=<n>h` under a `floor=1800s` row).
#
# ⛔ FOUR STATES ARE DELIBERATELY NOT STALLED, each for a stated reason:
#   * a LIVE CLAIM — the issue is held by a lease, and leases expire;
#   * a record INSIDE its floor — the next sweep resolves it, i.e. the bound is holding;
#   * `claim-unverified` / `unreadable-worktree-age` — both are evaluated BEFORE the class-floor test,
#     and `claims_load` re-reads the registry at the TOP OF EVERY PASS, so neither is a state "no
#     later pass can resolve". Listing them published records that were inside their floor (round 2);
#   * a SELECTED REMOVAL THAT FAILED — see below.
#
# ⛔ AND A SELECTED REMOVAL THAT FAILED IS NOT ON IT EITHER (`backup-unverified`,
# `removal-time-recheck`). It is past its floor and unremoved, so it belongs in spirit; it is kept off
# because those records are counted in `remove=`, and folding them in would make `stalled` NOT a
# subset of `preserved` — a tally whose meaning silently depended on `failed=`/`late_preserved=` (review,
# PR #3881). Those failures are already unmissable: `FAILED=` + exit 4, and `BACKUP-UNVERIFIED-KEEP` /
# `PRESERVED-LATE` on the pass log. So the invariant stays exact: `stalled` ⊆ `preserved`.
# The list is `log_line` output on stdout, so it reaches whoever ran the pass; the tally travels as
# `stalled=<n>` on the SUMMARY line and `STALLED=<n>` on the footer.
#
# T3 OWNERSHIP POLICY (#4906): T3 Code worktrees live under `~/.t3/worktrees/<repo>/t3-<id>` and
# are ordinary registered git worktrees of the scanned repo, so this reaper owns them under the same
# safety gates — there is no path exclusion. T3's own cleanup ships off by default; excluding the
# root would leave those checkouts un-reaped indefinitely. A T3 worktree whose lane evidence cannot
# be walked is PRESERVED (fail-closed, `evidence-unreadable`), never deleted unarchived; a capture
# failure (archive root/tar/manifest) still exits 4 RED (G2z).
#
# ── SEVEN-RULE DECISION TABLE (#2721) — every row PRINTS the rule and its proof.
# A KEEP whose reason does not name the evidence it used is indistinguishable from
# a bug, and three of the classes below were unprovable for days because the tool
# could only say "no upstream — cannot prove it is pushed":
#
#   1 live holder — a process whose argv names the path, or whose cwd is the path
#                  or ANY path INSIDE IT (PREFIX, never equality: an exact-match
#                  test deleted a live lane's checkout while the lane stood in a
#                  subdirectory of it — #2721, measured)                        => KEEP
#   2 dirty       — the clean gate: tracked changes, operator data, or a probe
#                  that cannot be evaluated                                 => KEEP
#   3 ancestor    — clean + HEAD is an ancestor of `origin/main`: a commit already
#                  in main cannot be lost (measured: 31 trees, +4.4 GB on cell-1) => REMOVE
#   4 pr-merged   — clean + a PR for THIS HEAD is `MERGED`, any merge strategy
#                  (merge / squash / rebase): after a squash the branch head is
#                  NOT an ancestor of main, and PR state is the only durable
#                  record that the work landed                                 => REMOVE
#   5 pr-closed   — clean + PR `CLOSED` without a merge + head not an ancestor.
#                  Nobody can tell whether that work should land; it is NAMED so a
#                  human can decide                                              => KEEP
#   6 no-pr       — clean + no PR matches this head at all: nothing proves the work
#                  landed ("no PR — cannot prove it is landed"). Past
#                  REAP_WT_AGED_DAYS the pre-existing #1095 aged rule still
#                  governs a checkout whose commits survive on a branch            => KEEP
#   7 too-young   — nothing younger than REAP_WT_MIN_AGE_MINUTES (45) is removable
#                  by rules 3-4. A lane dispatched minutes ago is detached at
#                  main and clean FOR EXACTLY THE SAME REASON an abandoned
#                  checkout is; only time separates them, and the age is the
#                  YOUNGER of HEAD's commit date and the checkout's own ctime
#                  (a checkout made minutes ago from an hours-old main has an
#                  hours-old HEAD — the commit date alone would not have saved
#                  the 4-minute-old lane this floor exists for)                  => KEEP
#
# `rule=P` marks the PRE-EXISTING structural gates that are not one of the seven
# and keep their own semantics: main checkout, self checkout, `worktree lock`,
# unreadable path, bare repo, an OPEN PR head, a commit held only by a revocable
# ref (`refs/remotes/*`, a tag, stash, bisect) — unless the REMOTE still holds it
# (#3041, see POLICY CONTRACT) — a detached HEAD on no ref, and
# the two gates added by #2541:
#
#   P-a NO UNPUSHED  `git rev-list --count HEAD --not --remotes` is REPORTED, and it
#                    KEEPS nothing. The scope of this gate is a recorded decision and
#                    it is worth stating in full, because it looks weaker than it is:
#                      • an UNREADABLE probe is `unpushed-unverifiable` KEEP — a
#                        question that cannot be answered is not a clear answer.
#                      • a READABLE count > 0 is carried on the row as `unpushed=N`
#                        and decides NOTHING. The #1095 policy this file implements
#                        removes a clean, holder-free, non-open-PR checkout whose
#                        commits SURVIVE the removal, and it names `refs/heads/*` as
#                        a survival mechanism ("`git worktree remove` deletes the
#                        CHECKOUT, never a ref"). An unpushed head's commits are held
#                        by exactly such a ref, so vetoing them would silently void
#                        the `branch-retained` class — the measured #1095 aged class,
#                        re-pinned on main by the seven-rule table (rule 6 keeps the
#                        row inside its window; past the floor the aged rule still
#                        governs: "an unmerged head is NOT exempt: there the age floor
#                        still separates a stale scratch checkout from work in
#                        progress"). Voiding that is a REOPEN of #1095, not a
#                        merge-time change, so the number is evidence and not a veto.
#                      • `landing-proved=1` (ancestry to MAIN_REF, or a MERGED PR whose
#                        headRefOid IS this commit) skips the probe AND the note: the
#                        proof already says the commits are held,
#   P-b NO STASH     the repo-global stash register names no entry for this
#                    branch. Read as a REGISTER (one bounded read per pass),
#                    never with `git stash`, because a bare `git stash` mutates
#                    the stack every lane in the repo shares. An entry whose
#                    subject names this branch is parked work ⇒ KEEP; an
#                    UNREADABLE register is `stranded-stash-unverifiable` KEEP
#                    (a register we cannot read is not a clear register).
#                    The repo's lane-stash procedure pins to
#                    `refs/lane/<branch>/stash/<nonce>` and drops the shared
#                    entry, so gate P-b is a signal, not a proof: the PIN is what
#                    preserves that work, and `git worktree remove` never touches
#                    any ref.
#
# ⛔ THE TWO PROOFS ARE DIFFERENT CLAIMS. "This tree holds no work" (rules 3-4)
# is git/PR state. "Nothing is using this tree" (rules 1 and 7) is the process
# table and time. The rule that deleted a live lane satisfied the first and
# assumed the second; both are now required, and a read that cannot be
# established is a KEEP.
#
# ⛔ WHAT "FINISHED" MEANS (the durable rule — #1095, #2354, #3041). A worktree is
# finished ONLY when evidence proves the work survives it: its tree is CLEAN (no
# work that exists only here), its commits SURVIVE the checkout (`refs/heads/*`,
# an ancestor of MAIN_REF, a MERGED PR at this head, or — #3041 — the REMOTE still
# advertising this head on its own branch, proved by a bounded `ls-remote`), NO
# live process holds the path, and NO open PR names the branch. ⛔ PATCH-ID
# EQUIVALENCE TO MAIN_REF IS *NOT*
# A REACHABILITY PROOF and must never be used as one: `git cherry` reports that an
# equal patch appeared SOMEWHERE in main's history, so a change main has since
# reverted still shows `-`, patch-id ignores whitespace, and a DETACHED head whose
# commits all have twins is still on no ref — treating it as "in the base" removes
# a checkout and orphans that commit. Patch equivalence only lifts the AGE FLOOR
# (patch_equivalent()); the survival decision stays with ancestry and ref-holding,
# which is why a squashed lane is reclaimed as `branch-retained:<name>`. The
# branch is never deleted, so "reachable" is a property of the REF, not of the
# checkout: `git worktree remove` removes the directory and nothing else.
# ⛔ TWO THINGS THIS TOOL MUST NEVER DO:
#   1. touch a PRIMARY checkout — the main worktree, or the reaper's own cwd;
#      the gate is `main-checkout` / `self-checkout`, decided by git's own
#      FIRST `worktree list` entry and by canonicalised path containment (a
#      nested lane worktree must never be mistaken for the hub it sits under);
#   2. judge "finished" from a BRANCH NAME — a name is not evidence. `merged`
#      is an ancestor test, never a "looks landed" test, and a branch whose
#      name says fix/ or chore/ is treated exactly like any other.
#
# ⛔ THE OPEN-PR SURFACE IS A VETO — AND AN UNREADABLE VETO IS NOT A PASS (#2354)
# The veto is a PRECONDITION: a worktree whose branch an open PR names must never
# be touched, so a pass that CANNOT read the open-PR list must not remove
# anything it cannot clear. That is why an unreadable `gh` still aborts the class
# (exit 3, nothing removed) — a wrong reap costs a night, an orphan costs disk.
# What #2354 changed is the SURFACE, not the rule: the scheduled wrapper hands
# this script the REAL gh for its read-only query, because routing a bounded
# hourly sweep through the interactive pacing shim meant a wedged shim (a
# self-recursive `AGENT_GH_REAL`, fixed in agent-infra #2266/#2295) made every
# pass reclaim zero while `systemctl` showed it green. A veto that cannot answer
# is a deployment defect to fix, never a licence to skip the veto.
#
# WHY THE MERGED EXEMPTION IS SAFE. The floors protect two different things:
# `clean` protects uncommitted work, `reachable` protects commits, and the
# live-process/live-cwd gates protect a lane that is using the checkout. Age is
# the only blunt one — a proxy for "someone may still be reviewing this" — and
# for a MERGED head that review is over. MEASURED 2026-10-18 on cell-3: the
# single biggest reclaimable checkout (/tmp/cell-t3/.worktrees/dispatch-scout,
# 5.7 GB) was merged, clean and holder-free, and the 7-day floor kept it while
# the box sat at 87% used. An unmerged head is NOT exempt: there the age floor
# still separates "a stale scratch checkout" from "work in progress".
#
# `merged` is now BINDING in ONE direction only — as a FINISHED PROOF that
# exempts a worktree from the age floor (see the DURABLE RULE above). It is
# still NOT a requirement: the issue's own measured sweep removed 48
# "stale-unmerged, no open PR" worktrees with the branch retained, and its
# never-auto-remove list names only clean/reachable/unreferenced. See
# docs/scoping/2026-09-15-issue-1095-worktree-reaper.md §2 for the derivation.
#
# EPHEMERAL ALLOWLIST — the measured sweep treated a per-worktree `.venv` as
# disposable (14 worktrees removed on that basis). The allowlist is the ONLY
# dirt the clean gate tolerates, and it is deliberately narrow: a
# reproducible-from-manifest artifact at the worktree ROOT. Ignored
# (`!! path`) entries are tolerated ONE STEP FURTHER and only for the named
# regenerable-cache classes (IGNORED_REGENERABLE) plus the two entries the FLEET ITSELF requires every
# checkout to carry (lane evidence + the agent-infra pointer, IGNORED_LANE_EVIDENCE — those two are
# ARCHIVED before removal, never silently dropped); everything else ignored is
# `ignored-artifact` => PRESERVE. This matters because
# `git worktree remove` does NOT refuse ignored files (verified): without the
# ignored half of the gate, a worktree holding only a gitignored `.env` or
# experiment output would look "clean" and be silently destroyed. The
# regenerable half exists because that protection, applied to `__pycache__`,
# held 212 worktrees on the live estate forever (measured 2026-10-11).
#   Allowlisted UNTRACKED (`??`) entries are deleted explicitly before removal
# because git WILL refuse on them; a refusal is reported, never swallowed.
#   `--force` is never passed and `git branch -D` is never called.
#
# DISK-SAVINGS HONESTY: there is NO single apparent-to-real ratio, because the gap
# is a SHARING property of the filesystem, not of worktrees. Measured 2026-10-16
# (#1851), three regimes: (a) APFS with the uv cache on the SAME volume shares
# blocks by copy-on-write (`clonefile`) — one venv `du` 22.0 MB vs a `df` used
# delta of +0.6 MB, nlink=1 throughout, and a `--link-mode=hardlink` control at
# nlink=2 proving the flag is honoured; (b) hardlinks into the cache (nlink>1)
# make a venv`s marginal cost the CACHE`s — `du` 5,704 MB vs 186 MB actually
# released on a Linux cell; (c) neither (Linux/overlayfs, a cache on another
# mount, `--link-mode=copy`) leaves the venv REAL — 75 worktrees at `du`
# 5,647 MiB vs `df` 5.90 GB released, ratio 1.004. So this script NEVER calls
# `du` and NEVER claims a byte saving: a `du` figure is an upper bound whose
# error is machine-specific and unmeasured. The real, portable win is FILE
# COUNT — the amplification that produced the 10-18 minute repo-wide searches.
# Real bytes are measured per machine, on the machine that removes, by
# scripts/worktree-disk-probe.sh (a `df` used delta), never inferred from `du`.
#
# BOUNDEDNESS (a reaper that hangs the fleet is worse than no reaper):
#   * enumeration is `git worktree list --porcelain [-z]` (admin files only) —
#     never `find .worktrees`, never a directory walk
#   * the clean gate uses --untracked-files=normal, so an untracked dir
#     (`.venv/`, `node_modules/`) collapses to ONE entry — git never recurses
#     into it (verified: 60 files under an ignored node_modules = one line)
#   * EVERY subprocess that can block runs under a watchdog (list / status /
#     ps / lsof / gh / rm / df / git worktree remove / git worktree prune /
#     merge-base / for-each-ref / log / symbolic-ref / rev-parse / remote /
#     ls-remote / remote get-url) — ONE watchdog, resolved by the shared helper
#     `scripts/lib/bounded.sh` as `timeout` -> `gtimeout` -> an internal
#     background watchdog. macOS has no GNU `timeout` (#2046), so the fallback
#     is what runs there; the status contract is identical (124 == timeout).
#     The three PROPERTY PROBES per record (merge-base, for-each-ref, log) are
#     in that list deliberately: the global budget is only checked BETWEEN
#     records, so an unwatched probe that hangs inside one record hung the whole
#     pass — the exact failure this tool exists to prevent. Each takes the
#     preserving arm on a timeout, so failure is fail-closed, never a pass.
#     `prune` is in the list because it is the ACTUAL removal for every
#     `prunable` row and runs after the loop, i.e. outside the budget's reach.
#     `rm` is in that list because the allowlisted-ephemeral pre-delete
#     (remove_one) is a recursive filesystem delete over a checkout the operator
#     does not control: a huge or NFS-locked `.venv` can block it exactly as it
#     can block `git worktree remove`, and it is the LAST fork on that path.
#   * a GLOBAL wall-clock budget (REAP_WT_BUDGET_SECONDS, 300) bounds the
#     per-worktree work (classification AND removal); unprocessed worktrees are
#     reported `deferred` and preserved. The budget deliberately does NOT start
#     until the per-worktree loop begins: enumeration/ps/lsof already have their
#     own watchdogs, and charging their latency to the budget made a slow host
#     defer EVERY worktree on every pass — a reaper that silently never reaps.
#   * `git ls-remote` (#3041) is the ONE probe that can cross a network. THREE cost models, and they
#     no longer coincide: the ADVERTISEMENT (`ls-remote --heads <remote>`) runs at most ONCE PER
#     REMOTE PER PASS since #3371 and is CLASSIFICATION evidence only; and `remote_holds_recheck` pays
#     a TARGETED `ls-remote --heads <remote> refs/heads/<branch>` TWICE for a row that REACHES THE
#     FORK — once at classification, once at the fork; a row preserved earlier (`clean_gate` #1/#2,
#     gate (b), the evidence ladder, re-check #0's `holder_recheck`) pays the classification probe only
#     (measured on cmux/cell-3, 2026-11-07: 12 targeted probes = 7.54 s wall (0.63 s each), versus
#     0.56 s for the remote's whole 2,111-head advertisement). ⛔ SO THE `remote-holds` HALF IS PER-ROW
#     IN THE CLASSIFICATION PHASE, and per-row in the removal phase only for rows that get that far —
#     an earlier version of this bullet said "only the destructive act pays the old per-REMOVAL
#     price", which is false: the classification-time targeted probe is paid by rows that
#     are later preserved and never become destructive. What #3371 did buy is
#     that the `remote-only-ref` half is free, and that the whole remote need not be re-advertised per
#     candidate. A TRANSPORT
#     failure is remembered per remote for the rest of the pass (a dead remote must not spend the
#     whole budget on N candidates) and collapses to ONE timeout. ⛔ IT IS STILL CHARGED TO THE
#     BUDGET, so it is NOT free: a remote that answers slowly can DEFER the rest of the listing —
#     and a deferred pass removed nothing, which is exactly what the pass verdict judges
#     (`reap-ineffective` counts EXAMINED records, not decided ones, so a deferral-heavy pass on a
#     full box cannot read as `idle`). The population that reaches the probe is small by
#     construction (only records whose sole holder is a remote-tracking ref).
#   * no `find`, `rg -r`, `du`, `lsof +D`, or recursive glob is executed
#   * the removal path re-runs the clean gate TWICE (remove_one): both runs are
#     `status` probes bounded by REAP_WT_STATUS_TIMEOUT, so the TOCTOU re-check
#     cannot itself become the unbounded fork it exists to prevent — and a
#     re-check that cannot be evaluated takes the PRESERVE arm, never a pass.
#
# FAIL-CLOSED: a probe that cannot be evaluated never counts as a pass. Lock
# held / git enumeration failed / ps failed or empty / gh unavailable with
# candidates / log unwritable on an armed pass => exit 3 with nothing removed.
#
# Usage:
#   pi-reap-worktrees.sh [--dry-run] [--apply] [--repo PATH] [--aged-days N]
#                        [--main REF] [--list] [--help]
#
#   (no mode flag)  dry-run: classify + report, remove NOTHING (default)
#   --dry-run       explicit dry-run
#   --apply         armed one-shot pass (or env REAP_WT_DRY_RUN=0)
#   --repo PATH     repo whose worktrees are reaped (REQUIRED: --repo, or $REPO from the box —
#                   there is NO $PWD default; under launchd $PWD is /, a real directory that is not
#                   a repo, so the pass died later as "not a git repository: /")
#   --aged-days N   age threshold (default 7; strict >)
#   --main REF      main ref for the merged check (default: auto-detect)
#   --list          print worktrees and exit (no gh / ps / lock / log)
#   --help          this text
#
# Gate order (first failure decides) — keep in sync with classify_one():
#   unparseable-path (poisoned record) > bare > main-checkout > self-checkout >
#   worktree-locked (an `initializing` lock older than REAP_WT_STALE_INIT_SECONDS is DETECTED here
#   and the interrupted-add class stays pending) > unreadable-path | prunable > live-process >
#   live-cwd > pin-tree | pin-tree-shape (#10114 — a HARNESS PIN TREE is a holder /proc cannot
#   show, so it outranks EVERY removal rule that can fire on a tree that still EXISTS — rule 3, rule 4,
#   the lane-residue gates and the rule=P aged floor, all of which sit BELOW it. This is not an
#   enumeration to maintain: the removal gates are `grep -n -F "printf 'remove\t"` on this file with
#   comments filtered out (`| grep -v ':#'`, which also drops the line quoting this pattern) — the
#   plain `grep "printf 'remove"` additionally lists the summary COUNTERS `printf 'remove=%s` and
#   `printf 'removed=%s`. The only `remove` ABOVE
#   it is the `prunable` arm, which fires only when the directory is already absent, and
#   `unreadable-path` is a PRESERVE — so neither can destroy a pin tree. Rule 5 is a KEEP) >
#   live-claim > claim-unverified >
#   interrupted-add[-unreachable] >
#   dirty | ignored-artifact | status-timeout | status-error > abandoned-wip >
#   detached-unreachable > open-pr > too-recent | ghost-zero-ahead > too-young >
#   stranded-stash-unverifiable | stranded-stash > unpushed-unverifiable > reclaimable
#
# ⛔ THIS LIST IS THE MERGE OF TWO INDEPENDENT ORDERS, so it names every token EITHER side can emit
# and says which side contributed it — a reader must be able to tell a lane-residue class from a
# pre-existing safety gate without archaeology (#2033 met #2541/#3041 here):
#   #2033 (this branch, lane residue)  live-claim · claim-unverified · interrupted-add ·
#                                     interrupted-add-unreachable · abandoned-wip ·
#                                     ghost-zero-ahead · unreadable-worktree-age
#   #2541/#3041 (origin/main)         too-young · stranded-stash · stranded-stash-unverifiable ·
#                                     unpushed-unverifiable · main-proof-vanished ·
#                                     remote-holds:<remote>/<branch>
#   #10114 (this branch, pin tree)     pin-tree · pin-tree-shape
#   pre-existing (both sides)         bare · main-checkout · self-checkout · worktree-locked ·
#                                     unreadable-path · prunable · live-process · live-cwd · dirty ·
#                                     ignored-artifact · status-timeout · status-error ·
#                                     detached-unreachable · remote-only-ref · revocable-ref ·
#                                     open-pr · too-recent · no-pr · pr-closed-unmerged ·
#                                     unreadable-head · unparseable-path · reclaimable
#   pass state, not a classify reason  deferred (the budget ran out — UNCLASSIFIED)
#
# ⛔ EVERY TOKEN ABOVE IS ONE THE CODE CAN EMIT (agent-infra#2541 review), and the order is the order
# `abstain_gate` actually runs: the STASH arm first, then the unpushed arm. There is deliberately NO
# `unpushed-commits` reason: a readable `rev-list --count HEAD --not --remotes` above zero KEEPS
# nothing — it is carried on the removal row as `unpushed=N` (gate P-a). Advertising it here as a
# preserve reason told a reader the gate vetoed a shape it in fact reclaims.
#
# ⛔ THE INTERRUPTED-ADD **REMOVAL** IS EMITTED AFTER THE LIVENESS GATES, NOT WITH THE LOCK TEST
# (agent-infra#2102 review §P2-2). Only the lock DETECTION sits up here — it has to run before the
# `prunable` branch, because git refuses to prune a locked record. The decision that DESTROYS the
# checkout is emitted after live-process, live-cwd and the live-claim veto, and that is the correct
# order: the previous wording of this line claimed an interrupted add outranks a live process/cwd
# holder, so anyone "restoring" the documented order would have run a forced removal and its backup
# against a checkout a process still holds — the exact class live-cwd exists to prevent.
# ⛔ AND #2541's ABSTENTION PAIR IS THE LAST GATE BEFORE **EVERY** REMOVAL ROW, the lane-residue
# classes included: `abstain_gate` is called immediately before `reclaimable`, `ghost-zero-ahead`,
# `abandoned-wip` and `interrupted-add` are emitted, never after. That is the merge's one new
# ordering rule, and it is the direction both sides already stated (a lane-residue class may never
# remove a checkout that a safety gate would preserve; a stash the register names is parked work).
#
# PRESERVE reasons and why each one is not a bug:
#   main-checkout          the shared checkout
#   self-checkout          contains the reaper's own cwd
#   bare                   the record is the BARE repository itself — `git worktree list`
#                          says so, and there is no checkout to reclaim
#   unreadable-path        cannot be resolved (perm/unmount) — NOT prunable;
#                          deregistering it would drop a LIVE record. A failed
#                          LEAF stat is not proof of absence: an unresolvable
#                          PARENT preserves too, because with an untraversable
#                          ancestor `[ -e ]`/`[ -L ]` are false for a checkout
#                          that is still on disk
#   prunable               checkout directory already gone, commits survive
#   worktree-locked        `git worktree lock` is set
#   detached-unreachable   deleting the checkout (or pruning the record) would
#                          leave the HEAD commit on no ref at all
#   remote-only-ref        the only ref holding the HEAD is refs/remotes/*,
#                          which `git fetch --prune` can revoke — i.e. the
#                          survival claim would not be permanent. The revocable
#                          ref is NAMED so the operator can decide
#   revocable-ref          the only ref holding the HEAD is outside
#                          refs/heads/* and is revocable (`fetch --prune
#                          --prune-tags` for a local-only tag, `stash drop`,
#                          `bisect reset`). Same argument as remote-only-ref,
#                          and the ref is NAMED. Neither reason blocks the
#                          end-of-pass prune by REASON: the commit is held by a
#                          REF, so for a present-directory record deregistering
#                          the admin record cannot orphan it. A GONE-directory
#                          record is different and still blocks — the admin
#                          HEAD is a gc reachability root, i.e. its last DURABLE
#                          handle — and that is caught by the `prunable` flag
#                          test in the classify loop, not by the reason
#   ⛔ `remote-holds:<remote>/<branch>` is the ONE addition to that list, and it is
#   REMOVE-eligible (#3041): the only holder is a remote-tracking ref AND a bounded
#   `git ls-remote --heads` says the REMOTE still points its own `refs/heads/<branch>`
#   at this HEAD. It is a REMOVE reason, so it appears on a removal row (`reason=`)
#   and, as `refs=remote-holds:…`, on the preserve rows the age floor still keeps.
#   ⛔ IT DOES **NOT** BLOCK THE END-OF-PASS PRUNE, exactly like `remote-only-ref`
#   (F7/A23) — and the distinction is the point, so it is pinned from both sides
#   (A26c). A `remote-holds` row is reached ONLY when `commits_survive` found the
#   commit held by `refs/remotes/<r>/<b>` (the probe runs on that very ref), so the
#   admin HEAD is NOT the commit's last durable handle — the tracking ref still
#   holds it and the remote is a second handle. The F17 window (a record that
#   becomes prunable mid-pass, after a snapshot that saw it present) is closed for
#   EVERY reason by the reason-independent pre-prune RE-READ, not by a reason list;
#   blocking on the reason instead would disable the whole `prunable` reclaim path
#   for as long as one PRESERVE row lives — `no-pr`/`too-recent`/`too-young` rows
#   carry `refs=remote-holds:` too, and they live up to the aged-days floor. That is
#   precisely the F7 defect one reason class over.
#   unparseable-path       the record could not be framed safely (tab/newline)
#   live-process/live-cwd  a process holds the path
#   dirty                  tracked/unparseable changes
#   ignored-artifact       gitignored data that `git worktree remove` will NOT
#                          refuse to delete
#                          ⛔ EXCEPT the two entries the FLEET ITSELF MANDATES: the
#                          lane report (`.worktree-report/`, `WORKTREE-REPORT.md`,
#                          owner ruling #10220) and the agent-infra `scripts` SYMLINK
#                          (#9475). Those are ARCHIVED into REAP_WT_PRESERVE_DIR and the
#                          row continues to the ordinary merge/liveness gates — see
#                          `preserve_before_removal` and IGNORED_LANE_EVIDENCE. Measured:
#                          vetoing them held 70 worktrees / 20,557 MB on one cell while
#                          the pass reclaimed ONE per hour (#10220 met #1932).
#   status-*               the clean gate could not be evaluated => fail-closed
#   open-pr                an open PR head branch
#   main-proof-vanished    the ancestry proof that put this row in the removal
#                          path did not reproduce on the re-take => fail-closed
#   unpushed-unverifiable  the unpushed probe could not be read => fail-closed.
#                          NOTE: there is no `unpushed-commits` reason — a READ
#                          count above zero is a row note (`unpushed=N`), not a
#                          keep (see gate P-a and the gate-order block)
#   stranded-stash         the stash register names an entry for this branch —
#                          the lane may still have work parked for it
#   stranded-stash-unverifiable
#                          the stash register could not be read => fail-closed
#                          (a register we cannot read is not a clear register)
#   too-recent             HEAD commit not strictly older than --aged-days AND
#                          the branch is NOT merged (a merged head is exempt)
#   unreadable-head        HEAD could not be dated
#   too-young              nothing younger than REAP_WT_MIN_AGE_MINUTES (45) is
#                          removable by ANY removal class — rule 7's floor, and it
#                          is applied to the lane-residue classes too (origin/main,
#                          #2721/#2541; the age is the YOUNGER of HEAD's commit date
#                          and the checkout's own ctime)
#   no-pr                  clean + NO PR matches this head at all, inside the age
#                          floor in force — rule 6's KEEP, printed as itself so the
#                          window between "not merged" and "abandoned" is legible
#                          (origin/main)
#   pr-closed-unmerged     clean + PR `CLOSED` without a merge and head not an
#                          ancestor — rule 5's KEEP; nobody can tell whether that
#                          work should land, so it is NAMED for a human (origin/main)
#   ghost-zero-ahead       a LANE-owned branch (feat/<N>-tm) with 0 commits
#                          ahead, clean, no live claim — the residue class
#                          above; its own floor is REAP_WT_GHOST_AGE_HOURS (2),
#                          NOT the 7-day one (a ghost is provably dead as soon
#                          as nothing holds it). ⛔ BOTH hour floors are
#                          measured on the CHECKOUT RECORD's age
#                          (`wt_created_ts`: the admin record's birth/ctime),
#                          NEVER on the HEAD commit's date: these classes
#                          require refs=merged, so the tip IS the base commit
#                          and a commit-date floor is main's tip age — it could
#                          never fire on this repo (#2102 review §4)
#   interrupted-add        a record locked with reason `initializing` — an add
#                          that never returned, so it cannot hold work; removed
#                          only after REAP_WT_STALE_INIT_SECONDS (1800) and only
#                          when no process holds the path
#   interrupted-add-unreachable
#                          a record locked `initializing` whose HEAD is NOT provably
#                          on main (`merged` / `branch-retained:*`) — the class is
#                          DETECTED, but the commits would not survive the removal,
#                          so it is kept (this branch, #2033)
#   unreadable-worktree-age
#                          the checkout RECORD's age could not be read, so a lane-
#                          residue hour floor cannot be applied — abstain rather than
#                          reap on the base commit's date (this branch, #2033)
#   abandoned-wip          0 commits ahead, DIRTY, lane-owned, aged past
#                          REAP_WT_WIP_AGE_HOURS (24) — reaped ONLY under
#                          --reap-abandoned-wip, and only after a VERIFIED backup
#                          (`format-patch` + working-tree diff + a tarball of the
#                          untracked AND ignored-but-non-regenerable files — the
#                          latter matters because `worktree remove --force` deletes
#                          them, and `clean_gate` DISCARDS its ignored list once the
#                          tree is dirty; #2102 review §2) lands under
#                          REAP_WT_BACKUP_DIR
#   live-claim             an issue named by the branch is claimed live on
#                          origin (refs/claims/issue-<N>) — the issue is in
#                          flight; see the LANE RESIDUE section above
#   pin-tree               the checkout is a HARNESS PIN TREE — a tree a
#                          `.harness-path` record names as the code this box
#                          EXECUTES. It is a git worktree whose HEAD is main's
#                          tip by construction, so rule 3 convicts it on every
#                          pass; #10114 measured a reaper deleting it and the
#                          box then exiting 23 cannot-verify for 2h17m
#   pin-tree-shape         the same, matched on SHAPE (`<root>/harness[/<sha12>]`,
#                          `harness-next`) because a pin record in another HOME
#                          is unreadable from here — a silent miss deletes the
#                          tree, so this probe can only PRESERVE
#   claim-unverified       the claim registry could not be read; the lane-residue
#                          classes abstain (a claim that cannot be read is LIVE)
#   backup-unverified      the dirty-tree backup did not verify — NOTHING was
#                          removed (fail-closed, counted as a failure). ⛔ emitted as
#                          the `BACKUP-UNVERIFIED-KEEP` log line + the out-loud
#                          `PRESERVED — the backup did NOT verify` line, NOT as a
#                          `reason=` field: the row keeps the reason it classified as,
#                          because the backup failed AFTER classification decided it
#   deferred               the pass budget ran out; the record is UNCLASSIFIED,
#                          so it also blocks the end-of-pass prune (an
#                          unclassified record may be prunable)
#
# ⛔ THE PASS'S OWN VERDICT (#3041) — a SUMMARY LINE IS NOT A VERDICT. MEASURED
# 2026-10-29 on pi-cell-4: a full armed pass printed `examined=52 classified=52
# remove=0 preserved=52` and read as healthy. It was not: every one of the 52 was
# preserved for a reason that was WRONG, the box reached 0 bytes free, and BOTH
# repair loops dropped to `cap: 0`, so no cell on the fleet could dispatch a
# worker for ~13 hours. An armed pass that decides many records, removes NONE,
# and sits under a disk-pressure floor now RECORDS a verdict — the file
# $STATE_DIR/reap-ineffective.<repo>, plus a `verdict=` field on the SUMMARY —
# instead of printing a tally the reader has to interpret. ⛔ ONLY A PASS THAT
# REACHED THE VERDICT IS ENTITLED TO CHANGE THE FILE: a pass that held the
# condition writes it, and a pass that EVALUATED the condition and did not hold it
# REMOVES it (as does `unmeasured` — a disk we could not read is not a disk we
# proved healthy, and presence must keep meaning "the condition holds now").
#
# ⛔ TWO WAYS THAT RULE IS NARROWER THAN IT LOOKS, both of them review findings
# because getting either wrong restores the silence this file exists to end:
#   * ONE RECORD PER REPO, not one per state dir. `disk-reaper.sh` runs this
#     script ONCE PER REPO with the same `REAP_WT_STATE_DIR`
#     (`run_class bash "$WORKTREE_REAPER_PATH" … --repo "$repo"`), so a single
#     fixed filename is last-writer-wins ACROSS REPOS: an ineffective repo
#     followed by any repo with room had its alarm erased by a pass that never
#     looked at it. The path is therefore keyed by the repo (see
#     reap_verdict_path), and each record is owned by that repo's own pass.
#     Presence means "THIS repo's condition holds, as of its `epoch=`".
#   * A DRY RUN NEVER TOUCHES THE FILE. It removes nothing by construction, so it
#     has evaluated none of the live condition. `disk-reaper.sh` DEFAULTS to
#     DRY_RUN=1 (`DISK_REAPER_DRY_RUN:-1`), so a "delete on any pass that is not
#     reap-ineffective" rule let a routine dry run on a full cell erase the armed
#     pass's alarm — the alarm destroyed by the entry point's own default mode.
#
# A FAIL-CLOSED ABORT evaluated nothing, so it writes NOTHING and deletes NOTHING.
# ⚠️ NOT EVERY ABORT PRINTS A FOOTER: the `wt_list_load` failure, the empty-list
# refusal, the unwritable-log refusal and the lock-held refusal exit 3 from before
# `print_footer` is reachable (the unwritable-log one cannot log anything at all),
# while the `gh` and `ps` aborts do print one. Where a footer IS printed it carries
# `VERDICT=?`, never an empty field — an absent value is not a verdict either.
# Exit codes are unchanged: the condition is a diagnosis, not a failure of the pass.
#
# OPERATOR NOTE — this script's git target is resolved at runtime, so the
# main-worktree-guard extension's static script-content walker (#1484) blocks
# executing it from a session whose working directory is the shared main
# checkout (its own test suite included). Run it from a session ROOTED IN A
# WORKTREE, from a terminal, or from launchd.
#
# Env seams: GIT_BIN GH_BIN PS_BIN LSOF_BIN RM_BIN DF_BIN REAP_WT_LOG REAP_WT_DRY_RUN
#   REAP_WT_AGED_DAYS REAP_WT_MERGED_AGE_DAYS REAP_WT_MIN_AGE_MINUTES REAP_WT_MAX_DAYS
#   REAP_WT_DISPOSABLE_AGE_MINUTES (RULE D: the cooldown floor for a clean, holder-free, non-open-PR
#     checkout — the 7-day dial is an abandonment PROXY and the clean gate + census are the safety
#     property. DEFAULT 0 = OFF, because rule 6's 7-day window is a recorded+tested decision; a box
#     ARMS this deliberately (#1678 shape). 720 = 12 h is the recommended value and the one cell-3
#     was measured with. It only lowers an AGED floor: a merged/patch-equivalent head and a lane
#     SCRATCH checkout keep their own, and `REAP_WT_AGED_DAYS=0` keeps NO floor rather than gaining
#     one. Validated as 0..REAP_WT_MAX_DAYS*1440 minutes — an unbounded digit string overflows
#     `minutes * 60`, and a NEGATIVE floor makes every `-gt 0` gate false, i.e. the floor silently
#     disappears)
#   REAP_WT_MAIN_REF REAP_WT_NOW_EPOCH
#   REAP_WT_LIST_TIMEOUT REAP_WT_STATUS_TIMEOUT REAP_WT_PS_TIMEOUT
#   REAP_WT_CWD_TIMEOUT REAP_WT_GH_TIMEOUT REAP_WT_REMOVE_TIMEOUT
#   REAP_WT_PAYLOAD_STAMP_MAX_BYTES (positive total per forced-removal stamp, default 128 MiB)
#   REAP_WT_GIT_TIMEOUT REAP_WT_DF_TIMEOUT
#   REAP_WT_BUDGET_SECONDS REAP_WT_ROTATE REAP_WT_STATE_DIR REAP_WT_LOCK_STALE_SECONDS
#   REAP_WT_REPO_SLUG REAP_WT_OPEN_PR_LIMIT (REAP_WT_PR_LIMIT is DEPRECATED: validated, then
#     ignored — see the PR STATE block)
#   REAP_WT_LANE_BRANCH_RE REAP_WT_GHOST_AGE_HOURS REAP_WT_STALE_INIT_SECONDS
#   REAP_WT_WIP REAP_WT_WIP_AGE_HOURS REAP_WT_BACKUP_DIR REAP_WT_CLAIM_NS REAP_WT_CLAIM_TMP_NS
#   REAP_WT_IGNORED_EVIDENCE REAP_WT_IGNORED_POINTER REAP_WT_PRESERVE REAP_WT_PRESERVE_DIR
#   REAP_WT_PRESERVE_FALLBACKS (where the gate (b) archive goes when the configured root is not
#     writable — tmpfs by default, deliberately NOT the volume being reclaimed) REAP_WT_PRESERVE_KEEP_DAYS
#     (how long a dated archive subdirectory is kept, default 14; `0` keeps everything)
#     (lane evidence + the agent-infra pointer: what the FLEET requires every checkout to carry, and
#      the gate (b) archive that lets such a checkout be reclaimed — see IGNORED_LANE_EVIDENCE)
#   REAP_WT_MAIN_PROOF (auto|local) REAP_WT_MAIN_PUSH_URL
#   REAP_WT_DISK_FLOOR_MB REAP_WT_INEFFECTIVE_MIN_EXAMINED REAP_WT_FREE_MB (test seam: an
#   already-measured free-space witness, like REAP_WT_TREE_TS)
#   REAP_WT_PROC_ROOT
#   REAP_WT_SCAN_CAP (test seam: pins the runaway-guard exhaustion branch, which is unreachable with
#   the derived cap)
# Exit codes: 0 pass completed with nothing failed, 2 usage, 3 fail-closed
# abort (nothing trusted), 4 pass completed but >=1 removal FAILED.
# (`remove_one`'s internal 2 — "the checkout changed since classification, it
# is PRESERVED" — is never a process exit code; it maps to exit 0.)

set -uo pipefail

SCRIPT_NAME="pi-reap-worktrees.sh"
ISSUE_REF="#1095"

GIT_BIN="${GIT_BIN:-git}"
GH_BIN="${GH_BIN:-gh}"
PS_BIN="${PS_BIN:-/bin/ps}"
# REAP_WT_PROC_ROOT — where the process table lives (`/proc`). A seam for the suites, and for an
# exotic host that mounts proc elsewhere. Used for process age and forced removal.
REAP_WT_PROC_ROOT="${REAP_WT_PROC_ROOT:-/proc}"
LSOF_BIN="${LSOF_BIN:-lsof}"
# Only the ephemeral pre-delete in remove_one uses this; the script's own
# scratch/log cleanup keeps the real `rm` (it must not be defeated by a seam).
RM_BIN="${RM_BIN:-rm}"
TAR_BIN="${TAR_BIN:-tar}"
# The walker the archive-signature gate uses (resolved once, like every other binary here). A seam
# because the gate's failure arm — "the walk could not complete ⇒ preserve" — has to be testable.
FIND_BIN="${REAP_WT_FIND_BIN:-find}"
DATE_BIN="${DATE_BIN:-/bin/date}"
STATE_DIR="${REAP_WT_STATE_DIR:-${HOME:-}/.pi/agent/state}"
REAP_WT_LOG="${REAP_WT_LOG:-$STATE_DIR/pi-reap-worktrees.log}"
LOCK_DIR="$STATE_DIR/pi-reap-worktrees.lock"
REAP_WT_AGED_DAYS="${REAP_WT_AGED_DAYS:-7}"
# The age floor applied to a MERGED head. 0 = reclaim a merged checkout the same day (see POLICY
# CONTRACT); set it equal to REAP_WT_AGED_DAYS for the pre-exemption behaviour.
REAP_WT_MERGED_AGE_DAYS="${REAP_WT_MERGED_AGE_DAYS:-0}"
# RULE 7 — the minimum age (minutes) of a checkout before ANY removal rule may
# act on it. A lane dispatched four minutes ago is detached at main and clean for
# exactly the same reason an abandoned checkout is; only time separates them
# (#2721: an armed pass deleted a live 4-minute-old lane's checkout). 45 minutes
# is comfortably longer than a lane's startup (worktree add + uv sync) and short
# enough not to protect residue past the next hour's pass.
REAP_WT_MIN_AGE_MINUTES="${REAP_WT_MIN_AGE_MINUTES:-45}"
# The age floor for a LANE SCRATCH checkout (`wt-*` / `cell-wt-*` at any depth). A dead lane's
# scratch dir is not the 7-day review surface a named issue branch is: it exists to be thrown away.
# It still keeps every safety gate (clean / no live holder / no open PR); only the AGE differs.
REAP_WT_SCRATCH_AGE_DAYS="${REAP_WT_SCRATCH_AGE_DAYS:-1}"
# ── RULE D — THE DISPOSABLE-CLEAN FLOOR (the measured fix for `worktree=0`) ───────────────────────
# THE DEFECT THIS EXISTS FOR. `REAP_WT_AGED_DAYS=7` was the ONLY lever left on a CLEAN checkout
# whose head matches no PR (rule 6). Measured on cell-3, 2026-11-10, with the current delegate over
# the three repos that box holds: `examined=289 remove=95 preserved=194`, and of the preserved
# `no-pr:60`, `dirty:41`, `ignored-artifact:6`, `live-process:11` — so 60 of the preserved rows were
# clean, holder-free, non-open-PR checkouts held ONLY by the 7-day clock, and rule 6 preserves them
# for the whole of that window. The same box reaped ZERO worktrees per hourly pass while holding
# ~230, which is why an operator hand-cleared it six times in a day.
#
# WHY AGE IS THE WRONG GATE. The 7-day floor is a PROXY for "this is abandoned". The property that
# actually makes a removal safe is already computed, per row, before any floor is consulted:
#   * CLEAN — the clean gate (rule 2, plus the #3405 archive of lane evidence) is the ONLY case where
#     removal destroys something unrecoverable; a dirty tree is refused there, unconditionally.
#   * NO LIVE HOLDER — rule 1 / rule 7 / `live-cwd` / `live-claim` refuse a tree a lane holds.
#   * NOT AN OPEN PR — rule=P vetoes in-flight work whatever the clock says.
#   * COMMITS SURVIVE — `refs=` proves it (`git worktree remove` takes the CHECKOUT, never the
#     branch), and a head on no ref is refused as `detached-unreachable`.
# What the 7 days adds on top of those is "a lane that was dispatched and has not written yet".
# Rule 7 already bounds that at 45 minutes; a floor measured in DAYS does not protect it any better,
# it just keeps every checkout the fleet creates for a week.
#
# SO: a clean, holder-free, non-open-PR checkout is DISPOSABLE, and its floor is a COOLDOWN (hours),
# not a proof of abandonment (days). It only ever LOWERS a floor — it can never widen a removal past
# a gate that already refused, and it never touches a MERGED/patch-equivalent head, whose own floor
# (REAP_WT_MERGED_AGE_DAYS=0) is a deliberate decision this rule does not revisit.
# ⛔ DEFAULT 0 — OFF — AND THAT IS THE POINT, NOT TIMIDITY. Rule 6's 7-day window is a RECORDED,
# TESTED decision, pinned by A2/A3/A14a/A26c2/E3b/E4/G6a/G6c/G14d: "a measured 3-day-old clean
# checkout holding 5.7 GB was merged, clean and holder-free, and the 7-day floor kept it while the box
# sat at 87% used. An unmerged head is NOT exempt: there the age floor still governs." Turning that
# off by default would be a QUIET REVERSAL of a deliberate choice — every one of those ten assertions
# measures it — so this rule ships as a CAPABILITY that a box ARMS, in the same shape #1678 already
# uses for the reaper itself: the template ships `--dry-run`, and enabling it is a dated, reversible,
# per-machine operator decision.
#
# SO THE ARMS ARE: `REAP_WT_DISPOSABLE_AGE_MINUTES=720` (12 h) is the recommended value and is what
# cell-3 was measured with (2026-11-10: 148 rows became removable across the three repos that box
# holds, 94 of them on-disk and every one verified clean, holder-free and non-open-PR before removal);
# `0` — the default — restores the pre-rule behaviour EXACTLY (no cap, so rule 6's 7-day window is the
# whole gate again). The value is a COOLDOWN, not a policy: a lane that is genuinely working is
# protected by the CENSUS, and a lane that is dispatched-but-idle is protected by its claim, so the
# cooldown only has to cover a lane whose process is gone and whose claim was never written.
REAP_WT_DISPOSABLE_AGE_MINUTES="${REAP_WT_DISPOSABLE_AGE_MINUTES:-0}"
# Path patterns that mark a lane scratch checkout. Basename match, deliberately narrow: `wt-4212`,
# `cell-wt-diskhyg2` — NOT `wt` or a repo whose name merely starts with `wt`.
REAP_WT_SCRATCH_GLOB="${REAP_WT_SCRATCH_GLOB:-wt-*|cell-wt-*}"
REAP_WT_MAX_DAYS="${REAP_WT_MAX_DAYS:-1000000}"
REAP_WT_DRY_RUN="${REAP_WT_DRY_RUN:-1}"
REAP_WT_LIST_TIMEOUT="${REAP_WT_LIST_TIMEOUT:-30}"
REAP_WT_STATUS_TIMEOUT="${REAP_WT_STATUS_TIMEOUT:-20}"
REAP_WT_PS_TIMEOUT="${REAP_WT_PS_TIMEOUT:-20}"
REAP_WT_CWD_TIMEOUT="${REAP_WT_CWD_TIMEOUT:-5}"
REAP_WT_GH_TIMEOUT="${REAP_WT_GH_TIMEOUT:-20}"
REAP_WT_REMOVE_TIMEOUT="${REAP_WT_REMOVE_TIMEOUT:-120}"
# Every PROPERTY probe (merge-base / for-each-ref / log / symbolic-ref /
# rev-parse) runs under this: they read the ref store and the commit graph,
# which on a healthy repo are milliseconds and on a hung mount are forever.
REAP_WT_GIT_TIMEOUT="${REAP_WT_GIT_TIMEOUT:-20}"
# The bound on the ONE disk-space read the pass's verdict needs (`df -Pm` on the
# checkout). It is NOT REAP_WT_GIT_TIMEOUT: `df` stats a mount, and a dead NFS
# mount blocks it forever — a probe invented to make inertness observable must not
# itself be able to wedge the pass.
REAP_WT_DF_TIMEOUT="${REAP_WT_DF_TIMEOUT:-15}"
# ⛔ THE PASS VERDICT (#3041). An armed pass that decides at least
# REAP_WT_INEFFECTIVE_MIN_EXAMINED records, removes NONE, and reports less than
# REAP_WT_DISK_FLOOR_MB free on the checkout's filesystem is INEFFECTIVE, and says so
# in $STATE_DIR/reap-ineffective.<repo> instead of in a summary line that reads as healthy.
# 10 is the floor because a repo with a handful of worktrees legitimately reclaims
# nothing on a given pass; the measured failure had 52 candidates and zero removals
# under 0 bytes free. The FLOOR is the same number REPAIR_DISK_FLOOR_MB uses
# (`pr-repair-loop.sh`, 4096) so "short on disk" means one thing across the fleet.
REAP_WT_INEFFECTIVE_MIN_EXAMINED="${REAP_WT_INEFFECTIVE_MIN_EXAMINED:-10}"
REAP_WT_DISK_FLOOR_MB="${REAP_WT_DISK_FLOOR_MB:-4096}"
# An ALREADY-MEASURED free-space witness (MB), validated at startup like REAP_WT_TREE_TS.
REAP_WT_FREE_MB="${REAP_WT_FREE_MB:-}"
# `df` is a seam for the same reason ps/lsof/gh are: the suite must be able to drive the
# unmeasurable arm without a full filesystem.
DF_BIN="${DF_BIN:-df}"
REAP_WT_BUDGET_SECONDS="${REAP_WT_BUDGET_SECONDS:-300}"
# Pass-budget rotation (see rotate_records). 1 = rotate (default); 0 disables it
# and restores strict `git worktree list` order. A caller whose assertion depends
# on WHICH row the budget defers (the A7/A15 budget fixtures) pins 0.
REAP_WT_ROTATE="${REAP_WT_ROTATE:-1}"
REAP_WT_LOCK_STALE_SECONDS="${REAP_WT_LOCK_STALE_SECONDS:-1800}"
# ── THE LOG CAP AND THE BELOW-FLOOR BACK-OFF (#4371) ─────────────────────────────────────────
# ⛔ A FAIL-CLOSED INSTRUMENT MUST NOT FILL THE DISK IT RECLAIMS. Measured on pi-cell-2/pi-cell-5
# (both at 0 bytes available): a failing pass wrote ~40 MB across `pi-reap-worktrees.log` and
# syslog, and truncating the logs bought minutes, not recovery. Two unconditional bounds:
#   1. the pass log is capped at REAP_WT_LOG_MAX_BYTES — truncated IN PLACE (same inode, so a
#      concurrent pass holding an fd keeps writing to the file rather than to an unlinked one);
#   2. a pass that ABORTS fail-closed while the checkout's filesystem is BELOW
#      REAP_WT_DISK_FLOOR_MB leaves a back-off stamp; a later pass inside that window still below
#      the floor writes ONE line and exits 3 — the same fail-closed code, not a pass's worth of log.
# A pass that runs to completion CLEARS the stamp (a stale flag that outlives its condition is the
# failure mode this file's own verdict records exist to avoid).
REAP_WT_LOG_MAX_BYTES="${REAP_WT_LOG_MAX_BYTES:-4194304}"
REAP_WT_BACKOFF_SECONDS="${REAP_WT_BACKOFF_SECONDS:-3600}"
# ⛔ EMPTY BY DEFAULT (#4371 R2). `run()` derives the path from REPO_CANON once the repo is known, so
# one repo's back-off stamp can never silence — or be cleared by — another repo's pass in the same
# invocation. An explicit env override still wins, and an empty value disables the stamp entirely
# (never `./reap-backoff.<pid>` in whatever `$PWD` the caller happened to be standing in).
REAP_WT_BACKOFF_FILE="${REAP_WT_BACKOFF_FILE:-}"
# Where `cap_reap_log` may stage a tail when the log's own filesystem is FULL (Tier 2 of three).
# Colon-separated, empty entries skipped. It must be a filesystem that still accepts a write at 0
# bytes free — hence tmpfs first — because the whole point is that the log's volume is the full one.
REAP_WT_LOG_CAP_STAGE_DIRS="${REAP_WT_LOG_CAP_STAGE_DIRS:-}"
# The interpreter Tier 1 (a zero-extra-block, in-place, unbuffered truncation) uses. A seam so the
# suite can drive Tier 2/3 deterministically on ANY host — and so a host with no `python3` still caps.
PYTHON_BIN="${PYTHON_BIN:-python3}"
# ⛔ THE INVARIANT IS ENFORCED IN run(), NOT LEFT TO EACH CALLER (#2541 review, P2) —
# see the clamp immediately before lock_acquire.
# A staleness horizon at or below the pass budget breaks the lock of an owner that
# is still ALIVE (lock_acquire's age test never consults the budget), and two
# concurrent ARMED passes each compute PRUNE_BLOCKED for their own pass only — so
# the one that sees no deferred prunable record runs the path-filterless
# `git worktree prune`. The budget is only checked BETWEEN records and each removal
# may then take up to REAP_WT_REMOVE_TIMEOUT plus the prune, so a legitimate pass
# legitimately overruns its budget by minutes. A shipped unit that set both to 1800
# was exactly that shape (com.tortoise.worktree-hygiene.plist, the ARMED one), which
# is why the clamp is here rather than in a comment telling callers to be careful.
# CLAMP UP (never down), and SAY SO: silently changing an operator's number would
# hide the misconfiguration instead of reporting it.

# The deprecated all-history limit may exceed what gh accepts. Never reuse it for open PRs.
REAP_WT_PR_LIMIT="${REAP_WT_PR_LIMIT:-}"
REAP_WT_OPEN_PR_LIMIT="${REAP_WT_OPEN_PR_LIMIT:-500}"
# One head's PR history is a handful of rows (a re-landed branch owns a few). The bound is the
# per-head truncation test: rows >= it means THIS head could not be read, so the record is preserved.
REAP_WT_PR_HEAD_LIMIT="${REAP_WT_PR_HEAD_LIMIT:-100}"
# Bounded per-head calls per pass. A truncated bulk read puts every candidate on the per-head path,
# and an exact query per head must not turn one pass into hundreds of network calls: past this bound
# the remaining heads are UNVERIFIABLE (preserved, never removed) and the log says so.
REAP_WT_PR_HEAD_MAX_CALLS="${REAP_WT_PR_HEAD_MAX_CALLS:-256}"
# Consecutive per-head failures before the surface is declared DEAD for the pass (a success resets
# only the streak on its own endpoint).
REAP_WT_PR_HEAD_MAX_FAILURES="${REAP_WT_PR_HEAD_MAX_FAILURES:-3}"
REAP_WT_MAIN_REF="${REAP_WT_MAIN_REF:-}"
REAP_WT_REPO_SLUG="${REAP_WT_REPO_SLUG:-}"
# ── lane residue (#2033; see the LANE RESIDUE section of the header) ─────────────────────────────
# The branch names the harness creates for a lane. Only records matching this pattern are eligible
# for the lane-residue classes (and therefore for the branch delete); everything else is classified
# exactly as before. Overridable so a fork that names its lanes differently is a config change.
REAP_WT_LANE_BRANCH_RE="${REAP_WT_LANE_BRANCH_RE:-^refs/heads/feat/[0-9]+-tm$}"
# A ghost is provably dead as soon as nothing holds it — but "nothing holds it" cannot see a human
# who is about to start work in a checkout created by hand, so the class keeps a short floor of its
# own rather than the merged floor's 0. HOURS, not days: the whole point is that the block stops
# recurring, and 7 days of an undispatchable issue is the defect.
REAP_WT_GHOST_AGE_HOURS="${REAP_WT_GHOST_AGE_HOURS:-2}"
# A lock that says `initializing` is an add in progress until it is old enough to be an add that
# died. git holds it for the duration of `worktree add` (seconds; minutes on a huge repo).
REAP_WT_STALE_INIT_SECONDS="${REAP_WT_STALE_INIT_SECONDS:-1800}"
# The abandoned-WIP class is OFF unless an operator asks for it AND the backup verifies. Age is in
# hours and much longer than the ghost floor: a dirty tree 1h old may be a lane someone is debugging.
REAP_WT_WIP="${REAP_WT_WIP:-0}"
REAP_WT_WIP_AGE_HOURS="${REAP_WT_WIP_AGE_HOURS:-24}"
REAP_WT_BACKUP_DIR="${REAP_WT_BACKUP_DIR:-${O:-${HOME:-/tmp}/orchestrator}/state/reaped-patches}"
# The claim registry. `refs/claims/issue-<N>` on origin; `claims.sh` owns the lease format.
REAP_WT_CLAIM_NS="${REAP_WT_CLAIM_NS:-refs/claims}"
# The private namespace this pass fetches claims into — never `refs/claims*` itself (a fetch into
# the registry's own namespace would look like an acquisition to every reader on every box).
REAP_WT_CLAIM_TMP_NS="${REAP_WT_CLAIM_TMP_NS:-refs/pireap-claims}"
# auto = prove "merged into main" against the main the REMOTE reports (ls-remote on the push url);
# local = the local ref chain only. The suite pins this to `local` for every fixture so no test ever
# opens a network connection or changes verdict with the host's state.
REAP_WT_MAIN_PROOF="${REAP_WT_MAIN_PROOF:-auto}"
# Override the push url the resolved main is read from (tests use a local bare repo).
REAP_WT_MAIN_PUSH_URL="${REAP_WT_MAIN_PUSH_URL:-}"

# Declared-disposable, reproducible-from-manifest artifacts tolerated at the
# worktree ROOT. Deliberately narrow — `dist/`, `build/`, `target/`, `.next/`
# are NOT allowlisted (over-preserving is the safe direction, and the operator
# sees the offending path in the reason).
# NO trailing slashes: the match is against a path's basename (`${p%/}` then
# `##*/`), and a slash here silently disables the whole allowlist.
EPHEMERAL=" .venv node_modules __pycache__ .pytest_cache .mypy_cache .ruff_cache .tox .cache .DS_Store "

# IGNORED-REGENERABLE ALLOWLIST — the ignored (`!!`) half of the tolerance.
# An ignored entry is NON-BLOCKING only when it is pure build/test cache any
# checkout reproduces from its own manifests. Everything else ignored is DATA
# the operator put there deliberately and MUST stay protected: `git worktree
# remove` does NOT refuse ignored files (verified), so this allowlist is the
# only thing between a gitignored `.env` and silent destruction (test G2b pins
# exactly that case).
# MEASURED 2026-10-11 over the live 294-worktree estate: 261 worktrees held
# ignored entries — 212 of them ONLY a class listed below, 49 carrying at least
# one non-regenerable entry (`/private/tmp/fix7773`'s
# `longmemeval_*.report.json`, `tortoise.db`, `data/kind_index/*.npz`,
# `operations/logs/code-review-errors.jsonl`, `supabase-session.js`,
# `website/apps/dashboard/dist/`). That 49 is why "ignored is clean" is wrong
# and why this is a narrow allowlist rather than a blanket rule.
# `*.egg-info` is a suffix rule and is handled in is_regenerable_ignored().
# `.cache` is DELIBERATELY ABSENT: it is the one generic name in the old
# EPHEMERAL list, and the ROOT-only rule it replaced existed precisely to keep a
# NESTED `src/.cache/` out of the tolerant set (operator data, not build junk).
# Every name here is instead tool-scoped, so a nested match is still provably
# regenerable.
IGNORED_REGENERABLE=" __pycache__ .pytest_cache .mypy_cache .ruff_cache .tox .DS_Store node_modules .venv .ci-selection .longmemeval_cache .wrangler .playwright-mcp .ipynb_checkpoints htmlcov :memory: "

# ── LANE EVIDENCE and the AGENT-INFRA POINTER (the two entries the FLEET REQUIRES) ────────────────
# ⛔ MEASURED DEFECT THIS EXISTS FOR (2026-11-03, cell-3, this box at 90% used). The reaper was
# armed, passing hourly and CORRECT — and reclaimed ONE worktree per pass against ~80 created per
# day, because `ignored-artifact` (a PRESERVE rule) had become the largest bucket in its own
# classification: `examined=133 classified=133 remove=1 preserved=132
# reasons=ignored-artifact:70,…` — 70 rows holding **20,557 MB**, measured by summing `du` over the
# paths the journal named.
#
# What those 70 carried, from that pass's own `proof=git-status --ignored` lines:
#   `.worktree-report/ WORKTREE-REPORT.md`            35
#   `.worktree-report/ WORKTREE-REPORT.md scripts`    12
#   `scripts`                                          7
#   `data/kind_index/*.npz`, `build/`, `dist/`, `.coverage`, `*.report.json`  ~16
#
# The first two names are the MANDATORY per-lane report (owner ruling 2026-10-28, #10220: "every lane
# writes WORKTREE-REPORT.md before it exits") and they are GITIGNORED BY DESIGN ("Its files … are
# gitignored and never committed"). `scripts` is the gitignored SYMLINK the AGENTS.md prereq requires
# every checkout to materialise (`tools/link_agent_infra_scripts.py`, #9475).
#
# So the two rules the fleet added AFTER this file was written turned every worktree that OBEYS them
# into a permanent resident: the more diligently a lane follows its own instructions, the less
# reclaimable its checkout becomes. This is the second instance of the same shape — the
# regenerable allowlist above records the first ("that protection … held 212 worktrees on the live
# estate forever", measured 2026-10-11, fixed by allowlisting `__pycache__`).
#
# THE FIX IS NOT A WIDER ALLOWLIST. Lane evidence is neither operator data NOR regenerable, so the
# only honest answer is to PRESERVE IT — archive it out of the tree — and then let the ordinary
# merge/open-PR/liveness gates decide, exactly as they do for a clean checkout. That is gate (b) of
# the removal path (`preserve_before_removal`), and it is why `clean_gate` may call a tree with only
# these entries `clean` at all.
#
# ROOT-LEVEL ONLY, and every name must be SPACE-FREE **and GLOB-FREE**: `lane_evidence_present`
# returns this list to a caller that expands it UNQUOTED (like the ephemeral payload), so a name
# containing a space would split and one containing `*?[` would expand against the reaper's cwd.
# Both defaults satisfy that; keep it true.
IGNORED_LANE_EVIDENCE="${REAP_WT_IGNORED_EVIDENCE- .worktree-report WORKTREE-REPORT.md }"
# The agent-infra pointer. Tolerated ONLY when it really is a SYMLINK at the worktree root (`-L` is
# checked in clean_gate): a real `scripts/` DIRECTORY is a checkout's own content and stays protected.
IGNORED_POINTER="${REAP_WT_IGNORED_POINTER- scripts }"
# Master switch for the preserve step. `REAP_WT_PRESERVE=0` restores the PRE-FIX behaviour exactly:
# lane evidence vetoes again (`ignored-artifact`) and nothing is archived. The switch is honoured in
# `clean_gate`, so the tolerance and the archive can never disagree — a row can only be called clean
# because the thing that made it clean is about to be written down.
REAP_WT_PRESERVE="${REAP_WT_PRESERVE:-1}"
# Where the archive lands. Same root convention as REAP_WT_BACKUP_DIR (`$ORCH/state/…`), because the
# two are the same promise: something was taken out of a checkout and a human may want it back.
REAP_WT_PRESERVE_DIR="${REAP_WT_PRESERVE_DIR:-${O:-${HOME:-/tmp}/orchestrator}/state/reaped-evidence}"
# ⛔ A CAPTURE FAILURE MUST NOT MAKE THE CLASS INERT (review of #3405 round 2, P1). Gate (b) inserts a
# WRITE into every removal, so a full data volume, a read-only mount, or a `state/` owned by another
# user would otherwise turn the whole worktree class into a no-op that reports success — the exact
# shape this PR exists to remove, and a regression against `disk-reaper.sh`'s own "a full disk does not
# stop the pass" invariant (#2443). These are the fallback roots, tried in order, mirroring that
# module's `DISK_REAPER_STATE_DIR_FALLBACKS`: tmpfs first (it is not the volume being reclaimed).
# An EMPTY value disables falling back, restoring the strict "this directory or nothing" behaviour.
REAP_WT_PRESERVE_FALLBACKS="${REAP_WT_PRESERVE_FALLBACKS-${XDG_RUNTIME_DIR:-/dev/shm}/pi-disk-reaper-$(id -u 2>/dev/null || printf 0)/reaped-evidence ${TMPDIR:-/tmp}/pi-reap-evidence}"
# ⛔ AND THE ARCHIVE IS A NEW SINK ON THE RECLAIM PATH, so it gets a bound (review of #3405 round 2,
# P2). Only DATED subdirectories of the configured root are ever considered, oldest first, and only
# strictly older than the cutoff — a name that is not `YYYY-MM-DD` is never touched. 0 disables.
REAP_WT_PRESERVE_KEEP_DAYS="${REAP_WT_PRESERVE_KEEP_DAYS:-14}"

MODE=unknown
LIST_ONLY=0
# ⛔ INHERITED, NOT CLEARED. This read `REPO=""` and that single assignment made the box's REPO
# UNREADABLE to the resolver below: the operator's value arrives in the ENVIRONMENT (the plist's
# EnvironmentVariables on a Mac, keys.env on a cell), and an unconditional `REPO=""` at the top level
# OVERWRITES it before `resolve_repo` ever looks — so a box that HAD set REPO was told "REPO is unset",
# and the documented fallback existed only in the comment. Measured: `REPO=/tmp/nonexistent` in the
# environment answered "REPO is unset — the harness has no default for it" instead of refusing by the
# value it was given. `${REPO:-}` keeps an inherited value, stays `set -u`-safe, and leaves --repo
# (parsed below) as the one thing that can override it.
REPO="${REPO:-}"
MAIN_REF_OVERRIDE="$REAP_WT_MAIN_REF"

# run() state
WT_LIST=""              # path<TAB>sha<TAB>branch<TAB>flags
COMMON_DIR=""
MAIN_CANON=""
MAIN_REF=""
SELF_CWD_CANON=""
SELF_PIDS=""
PS_OUT=""
CWD_OUT=""
GIT_OUT=""
CWD_DEGRADED=0
REMOVED=0
FAILED=0
CLEANUP_TOUCHED=0
LATE_PRESERVE=0
# Verdict of the removal-time re-check that caused a late PRESERVE (set by
# remove_one; read by run() so the operator sees WHY, not just "changed").
REMOVE_SKIP_VERDICT=""
FORCED_PATH=""
FORCED_HOLDING=""
FORCED_LOCK_DIR=""
DEFERRED=0
BRANCH_DELETED=0
BRANCH_KEPT=0
# ⛔ A DEFERRED REMOVAL IS NOT A DEFERRED CLASSIFICATION. An armed overrun defers a record whose
# verdict was ALREADY `remove`, so it was classified and selected; folding it into DEFERRED deflates
# `preserved = PRESERVE_C - DEFERRED` and makes the SUMMARY line contradict itself. Own counter.
DEFERRED_REMOVE=0
WT_TOTAL=0
REMOVE_C=0
PRESERVE_C=0
# ── THE STALLED REVIEW LIST (agent-infra#2179) ─────────────────────────────────────────────────────
# A record that is 0 commits ahead (lane residue by construction), is NOT released by this pass, and
# has no releasing floor in force or was withheld by a gate past it, is residue that holds its issue
# out of dispatch for EVER — which is the defect #2179 exists to remove. It is counted and NAMED below
# instead of reading as a routine `preserve`. ⛔ STALLED_N IS A SUBSET OF `preserved`, never a fourth
# verdict: the SUMMARY identities (`examined = classified + deferred`, `classified = remove +
# preserved`) are unchanged, and `stalled=` answers a DIFFERENT question — "how much residue can no
# later pass release on its own" — so folding it into either side of those identities would break them.
STALLED_N=0
STALLED_LIST=""
# Records the pass actually DECIDED (a deferred record never reached classify_one).
CLASSIFIED_C=0
# Every preserved reason, space-separated, folded into the SUMMARY line by summary_reasons().
PRESERVE_REASONS=""
GH_STATE=unknown
# RESOLVED_MAIN = the oid the REMOTE reports for its default branch ("" when unprovable), and
# MAIN_PROOF names which source answered so the report can never claim a proof it did not use.
RESOLVED_MAIN=""
MAIN_PROOF="local"
MAIN_REF_NAME=""
# Whether the pass's PR-state read (the merged evidence for rules 4-6) could be evaluated at all.
# `ok` = read and answerable, `na` = no GitHub origin, `unavailable` = the read failed.
PR_MERGED_STATE="unknown"
# 1 = the pass removed what it could prove and then LOST the historical PR surface (#4371 threat T7).
# It is reported as `pr_merged=degraded` and the pass exits 3 — never 0 (a false PASS), never 4 (which
# means "a removal failed" and would be a different diagnosis).
PR_DEGRADED=0
# Rebound after pr_state_load decides whether the read was answerable.
pr_merged_state_from_gh() {
    case "$GH_STATE" in
        ok)  PR_MERGED_STATE="ok" ;;
        # `per-head` = the open list hit its limit and every head is answered
        # individually (#4371). It is an ANSWERABLE gate — a record it could not answer is preserved
        # and says `pr-unverifiable` in its own row — so it is not reported as `unavailable`.
        per-head) PR_MERGED_STATE="per-head" ;;
        # `degraded` = the pass ACTED (Rule 3 reclaimed, verified against the complete open snapshot)
        # and THEN the historical per-head surface died (#4371 threat T7). It is not `unavailable`:
        # removals happened, so a reader must not read the pass as inert — and it is not `ok` either,
        # because the unanswerable rows were preserved rather than judged.
        degraded) PR_MERGED_STATE="degraded" ;;
        na)  PR_MERGED_STATE="na" ;;
        *)   PR_MERGED_STATE="unavailable" ;;
    esac
}
START_EPOCH=0
# A preserve-classified record that git might ALSO consider prunable makes a
# global `git worktree prune` unsafe (it would deregister a worktree the
# operator asked us to leave alone). Any such record blocks the prune.
PRUNE_BLOCKED=0
PRUNE_WANTED=0
# ── the #3041 remote-holds probe ──────────────────────────────────────────────────────────
# There is NO `git remote` cache: `remote_holds_probe` runs ONE bounded `git remote` per
# CANDIDATE (not per pass), because it must resolve the LONGEST configured remote name prefixing
# `refs/remotes/<remote>/<branch>` — splitting at the first path segment probes the wrong remote
# when a remote name itself contains a slash. Both calls are watchdosed by
# `REAP_WT_GIT_TIMEOUT`, and `git remote` is local (no network). The expensive call is the
# `ls-remote`, and it is read ONCE per remote per PASS (#3371) into `REMOTE_ADV_FILE` — the
# SUCCESS side of the same file-based cache pattern as `REMOTE_DEAD_FILE`, which is its failure
# side. Both MUST be files, not variables: the probe runs inside a command substitution
# (`refs=$(commits_survive …)`), where an in-process cache never survives and looks exactly like
# one that hits. The advertisement is CLASSIFICATION evidence only — a `remote-holds` row is
# re-proved by `remote_holds_recheck` at removal time, against the remote itself.
# The pass's own verdict (#3041): one of dry-run|reclaimed|idle|reap-ineffective|unmeasured.
PASS_VERDICT=""
FREE_MB=""

usage() {
    cat <<EOF
$SCRIPT_NAME — reap provably-reclaimable git worktree checkouts ($ISSUE_REF)

Usage:
  $SCRIPT_NAME [--dry-run] [--apply] [--repo PATH] [--aged-days N]
               [--main REF] [--reap-abandoned-wip] [--list] [--help]

  (no mode flag)  dry-run: classify + report, remove NOTHING (default)
  --dry-run       explicit dry-run
  --apply         armed one-shot pass (or env REAP_WT_DRY_RUN=0)
  --repo PATH     repo whose worktrees are reaped (REQUIRED: --repo, or \$REPO from the box;
                  there is NO \$PWD default — under launchd \$PWD is /, which is a real
                  directory that is not a repo, so the pass failed later as "not a git repository: /")
  --aged-days N   age threshold in days (default 7; HEAD must be strictly older)
  --main REF      main ref for the merged check (default: auto-detect)
  --reap-abandoned-wip
                  ALSO reap the lane-residue class whose tree is DIRTY and whose branch is 0 commits
                  ahead (a lane that never committed; #2033). OFF by default, and even when given
                  the removal happens only after a VERIFIED backup under REAP_WT_BACKUP_DIR
                  (default \$O/state/reaped-patches/<date>/<unique directory>). Age floor: REAP_WT_WIP_AGE_HOURS (24).
                  While it is OFF, a dirty 0-commits-ahead lane record PAST this floor is PRESERVEd
                  and named on the STALLED review list with why=opt-in-off (#2179) — never a silent block.
  --list          print worktrees and exit
  --help          this text

Decision table (env REAP_WT_MIN_AGE_MINUTES, default 45):
  1 live holder (argv/cwd PREFIX inside the tree)      KEEP
  2 dirty / unreadable clean gate                      KEEP
  3 clean + head is an ancestor of origin/main         REMOVE
  4 clean + a PR for this head is MERGED                REMOVE
  5 clean + PR CLOSED unmerged, head not an ancestor   KEEP (named)
  6 clean + no PR at all                               KEEP (named)
  7 younger than REAP_WT_MIN_AGE_MINUTES               KEEP
  P pre-existing structural gates (main/self/locked/open-PR/revocable-ref/pin-tree)
  R clean + the only holder is refs/remotes/<r>/<b> AND a bounded
    \`git ls-remote\` confirms the REMOTE still points <b> at this HEAD   REMOVE (remote-holds:<r>/<b>)
    — any probe failure, timeout, empty answer or sha mismatch is PRESERVE (remote-only-ref)
Every row prints the rule it was decided by and the proof it used.

GitHub PR checks use REAP_WT_GH_TIMEOUT (20s per call). The open list is
bounded by REAP_WT_OPEN_PR_LIMIT (500). At the limit, every candidate needs
per-head verification. Otherwise only non-ancestors need history. Unreadable
open lists abort the repo. Unverified heads are preserved. REAP_WT_PR_LIMIT
is deprecated and ignored.

"main" is read from the remote that PUSHES (REAP_WT_MAIN_PROOF=auto): the
remote's advertised default branch and its oid, with the local ref chain as
the fallback. REAP_WT_MAIN_PROOF=local forces the local chain (no network).

The pass ends with ONE machine-readable SUMMARY line (examined/classified/
remove/preserved/deferred/removed/reasons/main_proof/pr_merged/stalled/verdict).
\`verdict=\` is the PASS's own answer, not a counter: \`reclaimed\` (it removed
something), \`idle\` (nothing to do), \`dry-run\`, \`unmeasured\` (it decided work
and removed none, but free space could not be read), or \`reap-ineffective\` —
EXAMINED >= REAP_WT_INEFFECTIVE_MIN_EXAMINED records, removed NONE, and free
space is below REAP_WT_DISK_FLOOR_MB. The last one is also RECORDED in
\$STATE_DIR/reap-ineffective; any pass that EVALUATES the condition removes that
file when it does not hold, and a pass that never reached the verdict (a
fail-closed abort) neither writes nor deletes it.

\`stalled=\` is the STALLED REVIEW LIST's tally (#2179): 0-commits-ahead lane
residue this pass did NOT release and no later pass will release on its own. It is
a SUBSET of \`preserved=\`. A non-zero tally prints the list itself, each row
naming the ISSUE its branch holds out of dispatch (? when the branch carries no issue number — a
\`REAP_WT_LANE_BRANCH_RE\` override can name lanes without digits), with the reason and the floor
in force, in the unit THAT CLASS'S floor is stated in — whole hours for the two hour floors below,
SECONDS for the one sub-hour floor — because a record that cannot be dated is not listed. A selected
removal that FAILED (unverified backup, removal-time re-check) is deliberately NOT listed either: it
is counted under \`remove=\` and reported by \`failed=\`/exit 4, and keeping it out is what makes
\`stalled=\` an exact SUBSET of \`preserved=\`. The bound is the class floor plus one sweep.

A record is NAMED on that list for one of three reasons (the row's \`why=\`):
  why=opt-in-off            dirty tree past its floor, \`--reap-abandoned-wip\` unarmed
  why=withheld-by-abstention a STASH ENTRY names the branch, past its floor (durable parked work)
  why=ignored-data-held     the tree holds NON-REGENERABLE IGNORED data past its floor — no flag
                            moves that class at all, so only an operator can release it
The three floors a listed row can name, all operator-settable:
  REAP_WT_GHOST_AGE_HOURS     (2)    the clean 0-commits-ahead lane class (ghost-zero-ahead)
  REAP_WT_WIP_AGE_HOURS       (24)   the dirty and non-regenerable-ignored-data classes
  REAP_WT_STALE_INIT_SECONDS  (1800) the interrupted-add class: an \`initializing\` lock older than
                                     this is an add that never returned. THE ONE FLOOR STATED IN
                                     SECONDS, because it is sub-hour — rounding it into hours would
                                     print \`age=1h floor=1h\` for a record that is past it.
A record INSIDE its floor is never listed: the next sweep resolves it (for the interrupted-add
class, exactly AT the floor counts as inside-or-past — it IS listed, as \`age=1800s floor=1800s\`).

Each \`why=\` names the ONLY release path, and they are NOT interchangeable:
  opt-in-off             \`--reap-abandoned-wip\` (backup verified FIRST)
  ignored-data-held      move or accept the NON-REGENERABLE ignored data, then the class releases
  withheld-by-abstention drop the STASH ENTRY the branch's work is parked in (\`git stash drop\`).
                         \`--reap-abandoned-wip\` CANNOT release this one: the stash entry withholds
                         the record BEFORE that arm is reached, so arming the flag changes nothing.

`git worktree remove` deletes the CHECKOUT, never the branch — named-branch
worktrees lose no commits, and this script never runs \`git branch -D\`.
No disk-savings figure is ever reported (see the header comment).

Run this from a terminal, from launchd, or from a session whose working
directory is a worktree — a session rooted in the shared main checkout is
blocked by the agent harness's script-content walker (#1484).
EOF
}

# ── helpers ────────────────────────────────────────────────────────────
log_line() { printf '%s\n' "$*"; log "REAP $*"; }

# ── THE PASS LOG IS BOUNDED (#4371) ──────────────────────────────────────────────────────────
# `log()` had no bound at all, and a fail-closed pass emits tens of MB (every record's probes,
# plus the same lines mirrored to syslog by the caller) — measured 2026-12-09: a 26.9 MB
# pi-reap-worktrees.log on this box, growing on passes that reclaimed NOTHING because the PR gate
# refused. A cap is not cosmetic here: the box it grows on is the box it is supposed to rescue.
# ⛔ TRUNCATE IN PLACE, never rename-over: a concurrent pass may hold an fd, and a rename leaves it
# writing to an unlinked inode — the log then goes permanently quiet, which looks like a healthy
# idle pass. `cat > "$LOG"` preserves the inode.
LOGGED_LINES=0
# cap_reap_log — truncate the pass log IN PLACE to REAP_WT_LOG_MAX_BYTES/2, and SURVIVE a full disk
# doing it (#4371 R1, and the measured #4371 incident).
#
# ⛔ THREE DEFECTS THE OLD ONE-BRANCH VERSION HAD, each measured:
#   1. macOS's `wc -c` pads its output (`"  204800"`), which failed the `*[!0-9]*` test and made the
#      cap a SILENT NO-OP on every macOS host — the log grew exactly as if there were no cap;
#   2. it staged the tail to `"$REAP_WT_LOG.cap.$$"`, i.e. ON THE SAME FILESYSTEM the cap exists to
#      free — at 0 bytes free the staging write fails `ENOSPC` and the 40 MB log is left untouched;
#   3. it appended `LOG CAPPED: …` unconditionally, so the artifact claimed a truncation that may not
#      have happened. A bound that lies about itself is the false-PASS class (#4336).
#
# The three tiers are ordered by what they cost the full disk: Tier 1 needs ZERO extra blocks and
# ZERO temp files (unbuffered `r+b` on the SAME inode: truncate(0), then rewrite the kept tail);
# Tier 2 stages the tail on another filesystem (tmpfs first) and copies it back; Tier 3 gives up the
# tail and keeps the bound (`: >` to 0 bytes, same inode). Every tier preserves the inode, because a
# concurrent pass may hold an fd and a rename-over would leave it writing to an unlinked file.
cap_reap_log() {
    local cap="${REAP_WT_LOG_MAX_BYTES:-0}" sz keep rest stage_dirs="" stage="" tmp=""
    local capped="" before_size=""
    case "$cap" in ''|*[!0-9]*) return 0 ;; esac
    [ "$cap" -gt 0 ] || return 0
    [ -f "$REAP_WT_LOG" ] || return 0
    # ⛔ `tr -d '[:space:]'`: BSD `wc -c` pads, and the padded form used to skip this whole function.
    sz="$(wc -c <"$REAP_WT_LOG" 2>/dev/null | tr -d '[:space:]')"
    case "$sz" in ''|*[!0-9]*) return 0 ;; esac
    [ "$sz" -gt "$cap" ] || return 0
    keep=$((cap / 2))
    # ── TIER 1: no extra disk block, no temp file, same inode ────────────────────────────────────
    # `buffering=0` is load-bearing: a buffered FileIO retries the failing write on close and turns a
    # clean `ENOSPC` path into a second exception. `rc == 2` means "the write failed but the ftruncate
    # to 0 succeeded" — a REAL cap, so Tiers 2/3 must not run on the now-empty file and report a tail.
    if command -v "${PYTHON_BIN:-python3}" >/dev/null 2>&1; then
        "${PYTHON_BIN:-python3}" -S -c 'import os,sys
p, cap, keep = sys.argv[1], int(sys.argv[2]), int(sys.argv[3])
try:
    f = open(p, "r+b", buffering=0)
except OSError:
    sys.exit(1)
try:
    f.seek(0, 2)
    size = f.tell()
    if size <= cap:
        f.close()
        sys.exit(3)
    f.seek(max(0, size - keep))
    data = f.read()
    f.seek(0)
    f.truncate(0)
    view = memoryview(data)
    while view:
        n = f.write(view)
        if not n:
            raise OSError("short write")
        view = view[n:]
    f.close()
except OSError:
    try:
        os.ftruncate(f.fileno(), 0)
    except OSError:
        sys.exit(1)
    sys.exit(2)
' "$REAP_WT_LOG" "$cap" "$keep" 2>/dev/null
        case "$?" in
            0) capped=tail ;;
            2) capped=zero ;;
            3) return 0 ;;   # already within the bound: nothing to do, and nothing to report
            *) capped="" ;;
        esac
    fi
    if [ -z "$capped" ]; then
        # ── TIER 2: stage the tail OFF this filesystem, then copy it back (inode preserved) ──────
        stage_dirs="${REAP_WT_LOG_CAP_STAGE_DIRS:-}"
        [ -n "$stage_dirs" ] || stage_dirs="/dev/shm:${XDG_RUNTIME_DIR:-}:${TMPDIR:-/tmp}:${REAP_WT_LOG%/*}"
        rest="$stage_dirs:"
        while [ -n "$rest" ]; do
            # macOS `$TMPDIR` ends in `/`, so a naive split yields an entry whose `-d` test is right but
            # whose `mktemp` template would be `dir//…`; strip the trailing slash rather than care.
            stage="${rest%%:*}"
            rest="${rest#*:}"
            while [ -n "$stage" ] && [ "${stage%/}" != "$stage" ]; do stage="${stage%/}"; done
            [ -n "$stage" ] || continue
            [ -d "$stage" ] && [ -w "$stage" ] || continue
            tmp="$(mktemp "$stage/pi-reap-logcap.XXXXXX" 2>/dev/null)" || { tmp=""; continue; }
            if tail -c "$keep" "$REAP_WT_LOG" >"$tmp" 2>/dev/null && { [ "$keep" -eq 0 ] || [ -s "$tmp" ]; }; then
                if cat "$tmp" >"$REAP_WT_LOG" 2>/dev/null; then
                    capped=tail
                fi
            fi
            rm -f "$tmp" 2>/dev/null || true
            tmp=""
            [ -n "$capped" ] && break
        done
    fi
    if [ -z "$capped" ]; then
        # ── TIER 3: keep the BOUND, give up the tail — zero scratch bytes, same inode ──────────
        if : >"$REAP_WT_LOG" 2>/dev/null; then capped=zero; fi
    fi
    # ⛔ HONEST: only a truncation that actually succeeded is reported. `capped=zero` says so
    # explicitly, because a reader who sees `LOG CAPPED` and assumes a tail survived would go looking
    # for evidence that Tier 3 deliberately dropped.
    if [ -n "$capped" ]; then
        before_size="$sz"
        printf '%s\n' "LOG CAPPED($capped): ${before_size}B > REAP_WT_LOG_MAX_BYTES=${cap}B — $( [ "$capped" = tail ] && printf 'kept the last %sB' "$keep" || printf 'truncated to 0B: no staging filesystem accepted the tail' ) (a fail-closed pass must not fill the disk it reclaims)" >>"$REAP_WT_LOG" 2>/dev/null || true
    fi
    return 0
}
log() {
    printf '%s\n' "$*" >>"$REAP_WT_LOG" 2>/dev/null || true
    LOGGED_LINES=$((LOGGED_LINES + 1))
    # Cheap enough to run mid-pass (one `wc` per 500 lines), and it bounds a SINGLE runaway pass —
    # the start-of-pass cap alone would let one pass write its whole 40 MB before the next one trims it.
    if [ $((LOGGED_LINES % 500)) = 0 ]; then cap_reap_log || true; fi
    return 0
}

# ── THE BELOW-FLOOR BACK-OFF (#4371) ────────────────────────────────────────────────────────
# A fail-closed abort on a FULL box is a net consumer: it reclaims nothing and writes a pass.
# backoff_arm records the condition; backoff_active answers whether a later pass must stay quiet.
# The stamp carries its own reason/free_mb so a reader never has to guess why the pass is silent.
#
# ⛔ ONE STAMP PER REPO, AND `0` DISABLES BOTH SIDES (#4371 R2). The path used to be ONE global file
# (`$STATE_DIR/reap-backoff`), so on a box that reaps several repos a pass for repo B either found
# repo A's stamp and refused to run, or CLEARED it on a healthy pass — silencing the very alarm a
# full repo A had raised. The path is derived per REPO_CANON by `repo_state_path` (the same shape
# `reap_verdict_path` already used), and BOTH funnels are gated on a positive window and a non-empty
# path: an empty STATE_DIR must never make the stamp `./reap-backoff.<pid>` in whatever `$PWD` the
# caller stood in, and `REAP_WT_BACKOFF_SECONDS=0` must disable ARMING as well as honouring.
backoff_active() {
    local until="" now
    [ -n "${REAP_WT_BACKOFF_FILE:-}" ] || return 1
    [ "$((10#${REAP_WT_BACKOFF_SECONDS:-0}))" -gt 0 ] || return 1
    [ -f "$REAP_WT_BACKOFF_FILE" ] || return 1
    until="$(head -1 "$REAP_WT_BACKOFF_FILE" 2>/dev/null)"
    case "$until" in ''|*[!0-9]*) return 1 ;; esac
    now="$(now_epoch)"
    case "$now" in ''|*[!0-9]*) return 1 ;; esac
    # ⛔ THE WINDOW IS COMPARED, NOT MERELY PRINTED (#4380 review, P2). `now` used to be computed and
    # never used, so the stamp was permanent while the box stayed under the floor and the
    # `BACKOFF armed until=<t>` line advertised a window that could not expire — an INERT DIAL, the same
    # shape as the memo bug above. The window exists so a full box is not silenced for ever: on expiry
    # the stamp is dropped and a real (log-capped) pass runs, and if the box is still short the arm
    # re-stamps. The disk still OUTRANKS the stamp: the caller re-measures free MB and releases early
    # when space appeared, so a recovered box never sits quiet until the window runs out.
    if [ "$now" -ge "$until" ]; then
        backoff_clear
        log "BACKOFF EXPIRED (stamp until=$until now=$now) — the window is over, so a real pass runs"
        return 1
    fi
    printf '%s\n' "$until"
    return 0
}
backoff_arm() {
    local reason="$1" free="" until="" now=""
    [ -n "${REAP_WT_BACKOFF_FILE:-}" ] || return 0
    [ "$((10#${REAP_WT_BACKOFF_SECONDS:-0}))" -gt 0 ] || return 0
    free="$(measure_free_mb "${REPO_CANON:-$PWD}")"
    case "$free" in ''|*[!0-9]*) return 0 ;; esac
    [ "$free" -lt "$REAP_WT_DISK_FLOOR_MB" ] || return 0
    now="$(now_epoch)"; case "$now" in ''|*[!0-9]*) return 0 ;; esac
    until=$((10#$now + 10#${REAP_WT_BACKOFF_SECONDS:-0}))
    [ "$until" -ge 0 ] && [ "$until" -ge "$now" ] || return 0
    printf '%s\nreason=%s\nfree_mb=%s\nfloor_mb=%s\n' "$until" "$reason" "$free" "$REAP_WT_DISK_FLOOR_MB" \
        >"$REAP_WT_BACKOFF_FILE.$$" 2>/dev/null \
        && mv -f "$REAP_WT_BACKOFF_FILE.$$" "$REAP_WT_BACKOFF_FILE" 2>/dev/null \
        || { rm -f "$REAP_WT_BACKOFF_FILE.$$" 2>/dev/null || true; return 0; }
    log "BACKOFF armed until=$until (+${REAP_WT_BACKOFF_SECONDS}s) free_mb=$free floor_mb=$REAP_WT_DISK_FLOOR_MB reason=$reason — the next pass inside this window writes ONE line instead of another ~40 MB onto a full disk"
    return 0
}
backoff_clear() { [ -n "${REAP_WT_BACKOFF_FILE:-}" ] || return 0; rm -f "$REAP_WT_BACKOFF_FILE" 2>/dev/null || true; }
# ⛔ `log()` IS DEFINED ONCE, ABOVE (#4371), and that ONE definition is the bounded one. A second
# plain-append definition here silently SHADOWED it (bash takes the last definition), so the
# mid-pass cap never ran and a single runaway pass could still write its whole 40 MB before the
# next pass trimmed the file — a mutation of the fix that the suite would not have seen.

now_epoch() {
    if [ -n "${REAP_WT_NOW_EPOCH:-}" ]; then printf '%s\n' "$REAP_WT_NOW_EPOCH"; return 0; fi
    /bin/date +%s 2>/dev/null || date +%s
}

# wt_created_ts <path> -> epoch seconds of when this CHECKOUT was materialised, or "" when it cannot
# be read. ⛔ THE CHECKOUT, NOT THE COMMIT (agent-infra#2102 review §4).
# `head_ts` is `git log -1 --format=%ct "$sha"` on the WORKTREE HEAD — and BOTH new age floors
# (REAP_WT_GHOST_AGE_HOURS, REAP_WT_WIP_AGE_HOURS) require refs=merged, i.e. the tip is an ancestor of
# main. For exactly the records those floors govern, HEAD *is* the base commit, so the commit date is
# `main`'s tip age: a worktree and branch created ten seconds ago by a dispatch inherited it, and on
# any repo whose main tip is older than 2 h (ghost) or 24 h (wip) the floor could NEVER fire — which is
# the normal state of this repo. The floor was decorative, and a `too-recent` row printed `ghost age
# 73h` for a checkout minutes old, which is a misleading line for the operator.
# The datum both floors were WRITTEN to bound is the record's own age, so it is read from the admin
# record (`<common>/.git/worktrees/<name>`, created by `worktree add` and by nothing else), never
# from the commit. Birth time where the filesystem reports it, else ctime; both ladders validate
# numerically (GNU `-c` first, BSD `-f` second, and never the reverse — GNU reads `-f` as
# "filesystem status" and exits 0). A garbled, zero or FUTURE value is "cannot judge" (""), which the
# callers treat as a fail-closed PRESERVE.
wt_created_ts() {
    local path="$1" gd ts="" now
    gd="$("$GIT_BIN" -C "$path" rev-parse --absolute-git-dir 2>/dev/null)" || gd=""
    [ -n "$gd" ] && [ -e "$gd" ] || return 0
    # ⛔ EVERY rung requires a STRICTLY POSITIVE value: `stat -c %W` documents 0 as "birth time
    # unknown" (filesystems without it, and some overlay/tmpfs mounts), and a 0 accepted as an epoch
    # makes the age `now - 0` — ~56 years — so the 2 h ghost floor and the 24 h WIP floor would be
    # satisfied by a checkout created SECONDS ago and the record would be REAPED. That is fail-OPEN
    # on the one path this whole section exists to keep closed, so 0 is "cannot judge" here, exactly
    # like a garbled value.
    ts="$(stat -c %W "$gd" 2>/dev/null)"                       # GNU birth (%W=0 when unknown)
    case "$ts" in ''|0|*[!0-9]*) ts="" ;; esac
    if [ -z "$ts" ]; then ts="$(stat -c %Z "$gd" 2>/dev/null)"; case "$ts" in ''|0|*[!0-9]*) ts="" ;; esac; fi
    if [ -z "$ts" ]; then ts="$(stat -f %B "$gd" 2>/dev/null)"; case "$ts" in ''|0|*[!0-9]*) ts="" ;; esac; fi
    if [ -z "$ts" ]; then ts="$(stat -f %c "$gd" 2>/dev/null)"; case "$ts" in ''|0|*[!0-9]*) ts="" ;; esac; fi
    [ -n "$ts" ] || return 0
    now="$(now_epoch)"
    # A future timestamp (clock skew, a copied record) cannot bound an age: abstain rather than print a
    # negative "age" or preserve/reap on nonsense.
    is_pos_int "$now" && [ "$ts" -gt "$now" ] && return 0
    printf '%s\n' "$ts"
}

is_pos_int() { case "${1:-}" in ''|*[!0-9]*) return 1 ;; esac; return 0; }
# is_strict_dec <value> -> 0 when the value is a NON-EMPTY, NON-NEGATIVE DECIMAL with no leading zero
# on a multi-digit number. ⛔ THE LEADING-ZERO ARM IS LOAD-BEARING (#4371 R4): `08`/`09` are not decimal
# — Go's `pflag` parses a leading-zero `--limit` as OCTAL and refuses `09` outright, and shell
# arithmetic errors on `08`. A knob that reaches `gh pr list --limit 08` is a hard failure on the box
# the reaper runs on, so it is refused at startup BY NAME instead of at the API.
is_strict_dec() {
    case "${1:-}" in
        ''|*[!0-9]*) return 1 ;;
        0?*) return 1 ;;
    esac
    return 0
}

# ── bounded execution — the shared helper (#2046) ─────────────────────────────────────────────
# `run_bounded`'s watchdog is NOT defined here any more: it MOVED to scripts/lib/bounded.sh, which
# resolves the bound ONCE as `timeout` -> `gtimeout` -> that same internal watchdog, and which
# `scripts/disk-reaper.sh` shares. Keeping the second copy is how two reapers drift into bounding
# different probes; the only thing left here is the name this file's 30 call sites already use.
#
# Contract, unchanged: 0 = ok, 124 = timed out, other = the command's own status; `<seconds>` 0 means
# "no watchdog"; a non-integer bound is REFUSED (125) rather than silently run unbounded.
# A missing library is a fail-closed abort at startup — without it NO probe is bounded, and an
# unbounded probe is what this tool exists to prevent.
SELF_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" 2>/dev/null && pwd)"
BOUNDED_LIB="${BOUNDED_LIB:-}"
if [ -z "$BOUNDED_LIB" ]; then
    for cand in "$SELF_DIR/lib/bounded.sh" \
                "${HOME:-}/.pi/agent/scripts/lib/bounded.sh"; do
        [ -n "$cand" ] || continue
        [ -f "$cand" ] && { BOUNDED_LIB="$cand"; break; }
    done
fi
if [ ! -f "$BOUNDED_LIB" ]; then
    echo "FAIL-CLOSED abort: bounded-execution library missing (${BOUNDED_LIB:-$SELF_DIR/lib/bounded.sh or ${HOME:-}/.pi/agent/scripts/lib/bounded.sh, exit 3)}" >&2
    exit 3
fi
# shellcheck source=lib/bounded.sh
. "$BOUNDED_LIB"
if [ "${TB_TIMEOUT_KIND:-}" = "invalid" ]; then
    echo "FAIL-CLOSED abort: TB_TIMEOUT_BIN=${TB_TIMEOUT_BIN:-} cannot be executed (exit 3)" >&2
    exit 3
fi
run_bounded() { tb_run "$@"; }

# fs_bounded <secs> <cmd...> — run one filesystem operation under the same watchdog every other fork
# in this file goes through (review of #3405 round 3, P3). The archive root can be an NFS or a dead
# mount, and the retention prune now runs at the START of every pass, so an unbounded `mkdir`/`rm -rf`
# there would block the pass indefinitely on the very box that needs it most — the hang class
# REAP_WT_*_TIMEOUT exists to prevent. Stdout is discarded; the operation's own rc is returned.
fs_bounded() {
    local secs="$1" out rc
    shift
    [ $# -gt 0 ] || return 125
    out="$(mktemp "${TMPDIR:-/tmp}/pi-reap-fsb.XXXXXX" 2>/dev/null)" || return 125
    run_bounded "$secs" "$out" "$@"; rc=$?
    rm -f "$out" 2>/dev/null
    return "$rc"
}

# fs_bounded_out <secs> <cmd...> — fs_bounded, but emitting the command's stdout (a directory
# LISTING, not an action). Same watchdog, same reason: a readdir on a hung NFS mount blocks in the
# kernel where no shell-level timeout can reach the caller's own `for` loop.
fs_bounded_out() {
    local secs="$1" out rc
    shift
    [ $# -gt 0 ] || return 125
    out="$(mktemp "${TMPDIR:-/tmp}/pi-reap-fso.XXXXXX" 2>/dev/null)" || return 125
    run_bounded "$secs" "$out" "$@"; rc=$?
    # ⛔ A LISTING THAT COULD NOT BE DELIVERED IS NOT AN EMPTY TREE (review of #3422 round 12, P3).
    # `cat`'s own status was discarded, so a read that failed halfway emitted a PREFIX and returned the
    # child's rc 0 — a truncated listing that any post-archive comparison reads as "nothing changed".
    # The caller's contract is "rc 0 ⇒ the output IS the whole output", so a failed `cat` is rc 1.
    if [ "$rc" = 0 ] && ! cat "$out" 2>/dev/null; then rc=1; fi
    rm -f "$out" 2>/dev/null
    return "$rc"
}

# fs_exists_bounded <secs> <path> — `[ -e ] || [ -L ]`, bounded. A `stat` on a dead mount is the same
# indefinite block as a readdir, and it happens BEFORE any bounded operation on that path.
fs_exists_bounded() {
    fs_bounded "$1" sh -c '[ -e "$1" ] || [ -L "$1" ]' _ "$2"
}

# fs_isdir_bounded <secs> <path> — `[ -d ]`, bounded (same reason: a stat on a dead mount blocks).
fs_isdir_bounded() {
    fs_bounded "$1" sh -c '[ -d "$1" ]' _ "$2"
}
fs_link_bounded() { # a symlink, followed or DANGLING (the shape `-e` answers wrongly)
    fs_bounded "$1" sh -c '[ -L "$1" ]' _ "$2"
}

# fs_nonempty_bounded <secs> <path> — `[ -s ]`, bounded.
fs_nonempty_bounded() {
    fs_bounded "$1" sh -c '[ -s "$1" ]' _ "$2"
}

# fs_write_bounded <secs> <dest> <src> — copy <src> over <dest> in a bounded child, so the OPEN on
# the archive root (the operation that blocks on a dead mount) cannot wedge the pass.
fs_write_bounded() {
    fs_bounded "$1" sh -c 'cat "$2" >"$1"' _ "$2" "$3"
}

# canonicalize <path> — physical path, or "" when it cannot be resolved. Every
# path comparison uses the canonical form: `git worktree list` reports the
# RESOLVED path (/tmp/x is stored as /private/tmp/x — verified), while a
# process's argv keeps whatever was typed — an uncanonicalized compare would
# silently miss the /private/tmp scratch class of the incident.
canonicalize() {
    local p="$1"
    [ -n "$p" ] || { printf ''; return 0; }
    ( cd "$p" 2>/dev/null && pwd -P ) || printf ''
}

# is_self_or_ancestor <canon-path> — never remove the checkout the reaper runs
# from, nor any directory containing its cwd.
is_self_or_ancestor() {
    local p="$1" cwd="$SELF_CWD_CANON"
    [ -n "$p" ] && [ -n "$cwd" ] || return 1
    case "$cwd" in
        "$p"|"$p"/*) return 0 ;;
    esac
    return 1
}

is_ephemeral_name() {
    case "$EPHEMERAL" in *" $1 "*) return 0 ;; esac
    return 1
}

# is_regenerable_ignored <entry> — true when an ignored (`!!`) entry is pure
# regenerable build/test cache. Matched on the BASENAME so a nested
# `tortoise/__pycache__/` counts, which is the measured dominant class (2044 of
# the 3045 ignored entries on the live estate are `__pycache__`).
is_regenerable_ignored() {
    local p="${1%/}" base
    case "$p" in
        # Husky's regenerable runtime shim dir (`.husky/_/`), never custom hooks under `.husky/`.
        .husky/_|.husky/_/*) return 0 ;;
    esac
    base="${p##*/}"
    case "$base" in
        *.egg-info) return 0 ;;
    esac
    case "$IGNORED_REGENERABLE" in *" $base "*) return 0 ;; esac
    return 1
}

# is_lane_evidence_entry <entry> — true for a ROOT-level entry that is the MANDATORY per-lane report
# (owner ruling 2026-10-28, #10220). ROOT only: a NESTED `.worktree-report/` is not the mandated
# artifact and is operator data like any other.
# It does NOT decide the row is clean on its own — `clean_gate` only consults it while archiving is
# ARMED (`REAP_WT_PRESERVE != 0`), so a box that switched the archive off keeps the old veto.
is_lane_evidence_entry() {
    local p="${1%/}" base
    base="${p##*/}"
    [ "$p" = "$base" ] || return 1
    case "$IGNORED_LANE_EVIDENCE" in *" $base "*) return 0 ;; esac
    return 1
}

# is_agent_pointer_entry <path> <entry> — true for the gitignored `scripts` POINTER (#9475), and ONLY
# when that entry is a SYMLINK. The distinction is load-bearing: the fleet's `scripts` is a symlink
# into `$AGENT_INFRA_PATH/scripts` (a git symlink blob cannot hold the machine-local path), it is
# reproduced by `tools/link_agent_infra_scripts.py`, and destroying it loses nothing. A real
# DIRECTORY named `scripts/` is untracked content someone put there, and it must keep preserving —
# admitting it would be the blanket rule this file's allowlist exists to avoid.
is_agent_pointer_entry() { # <worktree-path> <entry>
    local path="$1" p="${2%/}" base
    base="${p##*/}"
    [ "$p" = "$base" ] || return 1
    # ⛔ THE NAME ARM MUST NOT RETURN EARLY (review of #3405, P1). An earlier version read
    # `case … in *" $base "*) return 0 ;; esac` — which returned on the NAME alone, leaving the
    # `-L` test reachable only for a name that did NOT match, i.e. it admitted **any root-level
    # ignored symlink of any name** and admitted a real `scripts/` DIRECTORY too. Both halves are
    # load-bearing: the name list chooses WHICH entry may be dismissed, and `-L` proves that the
    # thing being dismissed is a pointer rather than a checkout's own content.
    case "$IGNORED_POINTER" in *" $base "*) ;; *) return 1 ;; esac
    [ -L "$path/$base" ] || return 1
    return 0
}

# lane_evidence_present <path> — echo the ROOT-level lane-evidence entries present, space separated
# (empty when none). Every name comes from IGNORED_LANE_EVIDENCE, which is space-free by construction,
# so the caller may loop over this unquoted — the same discipline as `clean_gate`'s ephemeral payload.
lane_evidence_present() {
    local path="$1" e out="" rc
    for e in $IGNORED_LANE_EVIDENCE; do
        # Bounded: this runs on the removal hot path (twice, either side of the archive), and a bare
        # `[ -e ]` is the same indefinite block on a hung mount as any other unbounded stat here.
        if fs_exists_bounded "$REAP_WT_REMOVE_TIMEOUT" "$path/$e"; then
            out="$out$e "
        else
            rc=$?
            # ⛔ "COULD NOT DETERMINE" IS NOT "NO EVIDENCE" (review of #3422 rounds 11/14, P3). The probe
            # is a predicate, so 1 is its only legitimate "absent"; 124 (timed out), 125 (no scratch
            # file), 137 (watchdog SIGKILL with no sentinel), 126/127 — all mean the probe never answered.
            # Reading those as absent skips the archive and the comparison and lets the removal proceed
            # over evidence nobody could read: the fail-open this gate exists to prevent.
            if [ "$rc" != 1 ]; then _evidence_note "presence-probe root=$e rc=$rc"; printf '!unreadable'; return 3; fi
        fi
    done
    printf '%s' "${out% }"
}

# is_scratch_path <path> — true for a LANE SCRATCH checkout (#2354).
#
# A lane's throwaway dir is named `wt-<issue>` (the `wt-` prefix the harness has used for years) or
# `cell-wt-<slug>` (a cell lane). The match is on the BASENAME and on a HYPHENATED prefix, so `wt`
# alone, `web-tools/` and a repo directory that merely starts with those letters are NOT scratch: a
# prefix rule that accepted `wt*` would silently shorten the age floor for a legitimate checkout.
# This only CHOOSES the age floor — every other gate (clean, live holder, open PR) still decides.
is_scratch_path() {
    local base
    base="${1%/}"; base="${base##*/}"
    # NOTE: no `local IFS` — a value-less `local` UNSETS it, and `set -u` turns that into a hard
    # error inside the predicate (if it did not, a mis-set IFS would silently change the split).
    local pat old_ifs="$IFS"
    # ⛔ `set -f` AROUND THE SPLIT (review of #2354). `for pat in $REAP_WT_SCRATCH_GLOB` performs
    # PATHNAME EXPANSION: with `wt-999` in the reaper's cwd the list became the FILE `wt-999` and
    # the scratch floor silently stopped applying — ambient, cwd-dependent, and silent.
    set -f
    IFS='|'
    for pat in $REAP_WT_SCRATCH_GLOB; do
        # shellcheck disable=SC2254 — the glob is DELIBERATE (the seam is a pattern list)
        case "$base" in $pat) IFS="$old_ifs"; set +f; return 0 ;; esac
    done
    IFS="$old_ifs"
    set +f
    return 1
}

# ── lock (macOS has no flock) ──────────────────────────────────────────
LOCK_HELD=0
lock_release() { [ "$LOCK_HELD" = 1 ] && { rm -rf "$LOCK_DIR"; LOCK_HELD=0; }; return 0; }
lock_acquire() {
    local now owner started age mtime
    mkdir -p "$STATE_DIR" 2>/dev/null || true
    if [ -d "$LOCK_DIR" ]; then
        owner="$(cat "$LOCK_DIR/owner" 2>/dev/null || printf '')"
        started="$(cat "$LOCK_DIR/started" 2>/dev/null || printf '')"
        now="$(now_epoch)"
        # Age has two sources. `started` when usable; otherwise the lock dir's
        # own mtime. A missing/corrupt owner or start stamp must NOT read as
        # "stale": the window between `mkdir` and the owner write is real, and
        # treating it as stale let two passes run concurrently.
        age=""
        if is_pos_int "$started" && is_pos_int "$now" && [ "$now" -ge "$started" ]; then
            age=$((now - started))
        else
            mtime="$(/bin/date -r "$LOCK_DIR" +%s 2>/dev/null || printf '')"
            if is_pos_int "$mtime" && is_pos_int "$now" && [ "$now" -ge "$mtime" ]; then
                age=$((now - mtime))
            fi
        fi
        [ -n "$age" ] || age=0   # unknown age => not stale => honour the lock
        if is_pos_int "$owner" && kill -0 "$owner" 2>/dev/null && [ "$age" -lt "$REAP_WT_LOCK_STALE_SECONDS" ]; then
            log "LOCK held by live pid $owner (age ${age}s) — abort"
            return 1
        fi
        if [ "$age" -lt "$REAP_WT_LOCK_STALE_SECONDS" ]; then
            # live owner unknown/corrupt but the lock is young: still held.
            log "LOCK held (owner=${owner:-?} age ${age}s, unverifiable owner) — abort"
            return 1
        fi
        log "LOCK stale (owner=${owner:-?} age=${age}s) — breaking"
        rm -rf "$LOCK_DIR"
    fi
    if ! mkdir "$LOCK_DIR" 2>/dev/null; then log "LOCK raced — abort"; return 1; fi
    printf '%s\n' "$$" >"$LOCK_DIR/owner"
    printf '%s\n' "$(now_epoch)" >"$LOCK_DIR/started"
    LOCK_HELD=1
    return 0
}

# ── worktree enumeration (admin files only — no directory walk) ────────
# Framing safety: `--porcelain` prints path bytes raw (a tab or newline in a
# path is NOT escaped). The record is re-joined with TAB for the internal
# pipeline, so any framing byte in a path would corrupt the record — and a
# truncated path would then look like a vanished directory. Such records are
# POISONED (path sanitized, flags=poison) and classified
# `preserve/unparseable-path`; nothing is ever removed on a corrupted record.
# `-z` is used when the git version supports it.
WT_Z_SUPPORTED=""
wt_z_probe() {
    local out rc
    out="$(mktemp "${TMPDIR:-/tmp}/pi-reap-wt-z.XXXXXX")" || { WT_Z_SUPPORTED=0; return 0; }
    # $REPO_CANON, not `$COMMON_DIR/..`: for a submodule or --separate-git-dir
    # worktree the parent of the git dir is NOT the repo root.
    run_bounded "$REAP_WT_LIST_TIMEOUT" "$out" "$GIT_BIN" -C "$REPO_CANON" worktree list --porcelain -z
    rc=$?
    if [ "$rc" = 0 ] && [ -s "$out" ]; then WT_Z_SUPPORTED=1; else WT_Z_SUPPORTED=0; fi
    rm -f "$out"
}

wt_list_load() {
    local out rc raw line
    local cur_path="" cur_head="" cur_branch="-" cur_flags="" cur_poison=0
    out="$(mktemp "${TMPDIR:-/tmp}/pi-reap-wt-list.XXXXXX")" || return 3
    if [ "$WT_Z_SUPPORTED" = 1 ]; then
        run_bounded "$REAP_WT_LIST_TIMEOUT" "$out" "$GIT_BIN" -C "$REPO_CANON" worktree list --porcelain -z
        rc=$?
    else
        run_bounded "$REAP_WT_LIST_TIMEOUT" "$out" "$GIT_BIN" -C "$REPO_CANON" worktree list --porcelain
        rc=$?
    fi
    if [ "$rc" != 0 ]; then rm -f "$out"; return 3; fi
    # flush <path> <head> <branch> <flags> <poison>
    flush() {
        [ -n "$1" ] || return 0
        local p="$1"
        if [ "$5" = 1 ]; then p="$(printf '%s' "$p" | tr '\t\n' '??')"; WT_FLAGS_OUT="poison"; else WT_FLAGS_OUT="$4"; fi
        WT_LIST="$(printf '%s\n%s' "$WT_LIST" "$p"$'\t'"$2"$'\t'"$3"$'\t'"$WT_FLAGS_OUT" | sed '/^$/d')"
    }
    if [ "$WT_Z_SUPPORTED" = 1 ]; then raw="$(tr '\0' '\n' <"$out")"; else raw="$(cat "$out")"; fi
    rm -f "$out"
    while IFS= read -r line; do
        case "$line" in
            worktree\ *)
                flush "$cur_path" "$cur_head" "$cur_branch" "$cur_flags" "$cur_poison"
                cur_path="${line#worktree }"; cur_head=""; cur_branch="-"; cur_flags=""; cur_poison=0
                case "$cur_path" in *"$(printf '\t')"*) cur_poison=1 ;; esac
                ;;
            HEAD\ *)   cur_head="${line#HEAD }" ;;
            branch\ *) cur_branch="${line#branch }" ;;
            detached)  cur_branch="-" ;;
            bare)      cur_branch="BARE" ;;
            locked*)   cur_flags="$cur_flags,locked" ;;
            prunable*) cur_flags="$cur_flags,prunable" ;;
            '')        flush "$cur_path" "$cur_head" "$cur_branch" "$cur_flags" "$cur_poison"
                       cur_path=""; cur_head=""; cur_branch="-"; cur_flags=""; cur_poison=0 ;;
            *)         # an unrecognised line can only come from a path containing
                       # a newline — the record it belongs to cannot be trusted
                       cur_poison=1 ;;
        esac
    done <<<"$raw"
    flush "$cur_path" "$cur_head" "$cur_branch" "$cur_flags" "$cur_poison"
    return 0
}

# resolve_main_ref — first existing of origin/HEAD's target, origin/main,
# main, origin/master, master. Empty => merged check unavailable (reported).
resolve_main_ref() {
    local r
    if [ -n "$MAIN_REF_OVERRIDE" ]; then printf '%s\n' "$MAIN_REF_OVERRIDE"; return 0; fi
    run_bounded "$REAP_WT_GIT_TIMEOUT" "$GIT_OUT" \
        "$GIT_BIN" -C "$REPO_CANON" symbolic-ref -q refs/remotes/origin/HEAD
    r="$(head -1 "$GIT_OUT" 2>/dev/null)"
    if [ -n "$r" ]; then
        run_bounded "$REAP_WT_GIT_TIMEOUT" "$GIT_OUT" \
            "$GIT_BIN" -C "$REPO_CANON" rev-parse --verify -q "$r"
        [ $? = 0 ] && { printf '%s\n' "$r"; return 0; }
    fi
    for r in refs/remotes/origin/main refs/heads/main refs/remotes/origin/master refs/heads/master; do
        run_bounded "$REAP_WT_GIT_TIMEOUT" "$GIT_OUT" \
            "$GIT_BIN" -C "$REPO_CANON" rev-parse --verify -q "$r"
        [ $? = 0 ] && { printf '%s\n' "$r"; return 0; }
    done
    printf ''
}

# ── THE REMOTE'S OWN DEFAULT BRANCH ──────────────────────────────────────────
# `resolve_main_ref` reads the LOCAL ref chain, which is a cache: `origin/main` can lag the remote by
# hours, and every rule that proves "merged into main" then proves it against a stale answer. This
# asks the remote which branch it calls HEAD and what oid that branch carries, and records WHICH
# source answered in MAIN_PROOF so a row can never claim a proof it did not use.
#
# THE PUSH URL, NOT THE FETCH URL: `git ls-remote origin` reads remote.origin.url, while `ls-remote
# <url>` on the PUSH url is what the operator actually merges into. A repo with two push urls is
# AMBIGUOUS and claims nothing rather than picking one.
# `ls-remote --symref <url> HEAD` is asked FIRST so a `master`- or `dev`-default repo is not silently
# proved against a `main` that does not exist there.
#
# Every failure mode sets MAIN_PROOF and leaves RESOLVED_MAIN empty — i.e. no evidence is claimed —
# and the caller falls back to the local chain. Nothing here can turn an unprovable merge into a
# removal: `auto-unfetched` means the remote's oid is not in this repository, so no ancestry test can
# be run against it.
resolve_remote_main() {
    local url="" n=0 cand="" oid="" ref="" out rc _u
    RESOLVED_MAIN=""; MAIN_PROOF="local"; MAIN_REF_NAME=""
    if [ "$REAP_WT_MAIN_PROOF" = "local" ]; then return 0; fi
    if [ -n "$REAP_WT_MAIN_PUSH_URL" ]; then
        url="$REAP_WT_MAIN_PUSH_URL"
    else
        run_bounded "$REAP_WT_GIT_TIMEOUT" "$GIT_OUT" \
            "$GIT_BIN" -C "$REPO_CANON" remote get-url --push --all origin
        rc=$?
        if [ "$rc" != 0 ]; then MAIN_PROOF="unavailable"; return 0; fi
        while IFS= read -r _u; do
            [ -n "$_u" ] || continue
            n=$((n + 1)); url="$_u"
        done <"$GIT_OUT"
        [ "$n" = 0 ] && { MAIN_PROOF="unavailable"; return 0; }
        [ "$n" = 1 ] || { MAIN_PROOF="ambiguous"; return 0; }
    fi
    out="$(mktemp "${TMPDIR:-/tmp}/pi-reap-main.XXXXXX")" || { MAIN_PROOF="unavailable"; return 0; }
    cand="$(GIT_TERMINAL_PROMPT=0 GIT_SSH_COMMAND="${GIT_SSH_COMMAND:-ssh -oBatchMode=yes}" \
        run_bounded "$REAP_WT_GIT_TIMEOUT" "$out" "$GIT_BIN" ls-remote --symref "$url" HEAD 2>/dev/null \
        && sed -n 's/^ref: \(refs\/heads\/[^[:space:]]*\).*/\1/p' "$out" | head -1)"
    [ -n "$cand" ] || cand="$(printf '%s\n' refs/heads/main refs/heads/master)"
    while IFS= read -r ref; do
        [ -n "$ref" ] || continue
        GIT_TERMINAL_PROMPT=0 GIT_SSH_COMMAND="${GIT_SSH_COMMAND:-ssh -oBatchMode=yes}" \
            run_bounded "$REAP_WT_GIT_TIMEOUT" "$out" "$GIT_BIN" ls-remote "$url" "$ref"
        rc=$?
        if [ "$rc" != 0 ]; then MAIN_PROOF="unavailable"; break; fi
        oid="$(awk -v r="$ref" '$2 == r { print $1; exit }' "$out" 2>/dev/null)"
        [ -n "$oid" ] && break
    done <<EOF
$cand
EOF
    rm -f "$out"
    if [ -z "$oid" ]; then MAIN_PROOF="unavailable"; return 0; fi
    MAIN_REF_NAME="$ref"
    # The remote answered, but its oid must be IN this repository before any ancestry test can use
    # it. `auto-unfetched` claims no evidence, and does NOT silently fall back to a stale local tip.
    run_bounded "$REAP_WT_GIT_TIMEOUT" "$GIT_OUT" \
        "$GIT_BIN" -C "$REPO_CANON" cat-file -e "${oid}^{commit}"
    if [ "$?" != 0 ]; then
        MAIN_PROOF="auto-unfetched"
        return 0
    fi
    RESOLVED_MAIN="$oid"; MAIN_PROOF="auto"
    return 0
}

# is_ancestor_of_main <sha> — true when <sha> is reachable from the main this pass resolved.
#
# The resolved remote oid is tried FIRST and the local ref chain SECOND. Both are tried because the
# two can legitimately disagree (an unfetched remote tip, a repo with no remote at all), and a
# disagreement must never read as "not merged": that is the direction that PRESERVES, which is safe,
# but it also means a squash-landed checkout stays for a week. Trying both is what keeps the answer
# about the commit rather than about which source happened to be consulted.
is_ancestor_of_main() {
    local sha="$1" t rc
    [ -n "$sha" ] || return 1
    while IFS= read -r t; do
        [ -n "$t" ] || continue
        run_bounded "$REAP_WT_GIT_TIMEOUT" "$GIT_OUT" \
            "$GIT_BIN" -C "$REPO_CANON" merge-base --is-ancestor "$sha" "$t"
        rc=$?
        [ "$rc" = 0 ] && return 0
    done <<EOF
${RESOLVED_MAIN}
${MAIN_REF}
EOF
    return 1
}

# ancestry_proof_text <sha> — the command that ACTUALLY proved the merge, for the row.
#
# ⛔ A ROW MUST CITE THE PROOF IT TOOK, and `is_ancestor_of_main` takes whichever of the two
# candidates answers first: the RESOLVED REMOTE oid, then the local ref chain. Printing
# `merge-base --is-ancestor <sha> ${MAIN_REF:-<no-main-ref>}=0` unconditionally is therefore a
# citation that can be FALSE — on exactly the cell this resolution was written for (a stale local
# tracking ref, where the remote oid is the one that answered, and the local ref returns 1), and with
# no local ref at all the row even read `<no-main-ref>=0`. A removal row whose stated proof cannot be
# reproduced is the "cite a proof it did not take" class, in the destructive path.
#
# So the proof is RE-TAKEN here, in the same order, and the ref that answered is the one printed.
# Prints NOTHING when no candidate answers: the caller must then PRESERVE — a proof that cannot be
# retaken removes nothing. (Rule 3 only fires after `commits_survive` saw it succeed, so that arm is
# a guard against the repository changing under the pass, not a normal path.)
ancestry_proof_text() {
    local sha="$1" t
    [ -n "$sha" ] || return 0
    while IFS= read -r t; do
        [ -n "$t" ] || continue
        run_bounded "$REAP_WT_GIT_TIMEOUT" "$GIT_OUT" \
            "$GIT_BIN" -C "$REPO_CANON" merge-base --is-ancestor "$sha" "$t"
        [ "$?" = 0 ] && { printf 'merge-base --is-ancestor %s %s=0' "$sha" "$t"; return 0; }
    done <<EOF
${RESOLVED_MAIN}
${MAIN_REF}
EOF
    return 0
}

# ancestry_candidates_text — the refs the ancestry test actually TRIED, for a row that says "not in main".
# A row that names only the LOCAL ref is wrong on the cell the remote resolution exists for: with
# `main_proof=auto` and no usable local tracking ref it read `<no-main-ref>` for a non-ancestry that was
# established against the resolved remote oid. Same list, same order, as the test itself.
ancestry_candidates_text() {
    local out="" t
    while IFS= read -r t; do
        [ -n "$t" ] || continue
        out="${out}${out:+,}${t}"
    done <<EOF
${RESOLVED_MAIN}
${MAIN_REF}
EOF
    printf '%s' "${out:-?}"
}

# ── probes ─────────────────────────────────────────────────────────────
# canonical_token_match <line> <canon> — true when a token of <line> resolves
# into <canon>. Needed because git records the RESOLVED path while argv keeps
# what was typed. Only tokens sharing the candidate's basename are
# canonicalized, so this stays bounded by the process table.
canonical_token_match() {
    local line="$1" canon="$2" base="${2##*/}" tok d
    [ -n "$base" ] || return 1
    for tok in $line; do
        case "$tok" in *"/$base"*) ;; *) continue ;; esac
        case "$tok" in "$canon"|"$canon"/*) return 0 ;; esac
        if [ -d "$tok" ]; then d="$tok"; else d="$(dirname "$tok" 2>/dev/null)"; fi
        [ -n "$d" ] && [ -d "$d" ] || continue
        d="$(canonicalize "$d")"
        case "$d" in "$canon"|"$canon"/*) return 0 ;; esac
    done
    return 1
}

# ps_load — ONE ps pass for the whole run. An EMPTY table is a probe failure,
# not "no live processes": reading it as clean silently disables the live-
# reference gate (fail-open).
ps_load() {
    local rc
    PS_OUT="$(mktemp "${TMPDIR:-/tmp}/pi-reap-ps.XXXXXX")" || { PS_OUT=""; return 1; }
    run_bounded "$REAP_WT_PS_TIMEOUT" "$PS_OUT" "$PS_BIN" -axo pid=,ppid=,command=
    rc=$?
    [ "$rc" = 0 ] || return 1
    [ -s "$PS_OUT" ] || return 1
    return 0
}

# Exported so a caller (and the harness) can tell WHICH pid this run IS. SELF_PIDS is assembled
# from `ps` output, so a test can only pin the cwd-vs-argv asymmetry by emitting the ancestor link
# FOR THIS PID — without it, `SELF_PIDS` holds the reaper alone and an "ancestor holds it" leg is
# vacuous (the mutant that restores the exemption passes it; review of #2354).
export REAP_WT_SELF_PID="$$"

self_pid_tree_load() {
    local pid="$$" ppid depth=0
    SELF_PIDS=" $$ "
    while [ "$pid" -gt 1 ] 2>/dev/null && [ "$depth" -lt 64 ]; do
        ppid="$(awk -v p="$pid" '$1==p {print $2; exit}' "$PS_OUT" 2>/dev/null)"
        [ -n "$ppid" ] && [ "$ppid" != "$pid" ] || break
        SELF_PIDS="$SELF_PIDS$ppid "
        pid="$ppid"; depth=$((depth + 1))
    done
}

live_process_for() { # <canon> <recorded> [<exclude-pids>] -> matching pid ("" when none)
    local canon="$1" recorded="$2" exclude="${3:-}" pid line
    [ -s "$PS_OUT" ] || return 1
    # The match MUST end at a path boundary. A bare substring test lets a
    # SIBLING share the basename prefix (`.../wt-elsewhere` contains
    # `.../wt`) veto the removal of an unrelated worktree.
    for pid in $(awk -v a="$canon" -v b="$recorded" '
        function hits(line, needle,   i, c) {
            i = index(line, needle)
            if (i == 0) return 0
            c = substr(line, i + length(needle), 1)
            return (c == "" || c == "/" || c == " " || c == "\t")
        }
        { pid=$1; line=$0
          if (a != "" && hits(line, a)) { print pid; next }
          if (b != "" && hits(line, b)) { print pid }
        }' "$PS_OUT" 2>/dev/null); do
        case "$SELF_PIDS" in *" $pid "*) continue ;; esac
        case " $exclude " in *" $pid "*) continue ;; esac
        printf '%s\n' "$pid"
        return 0
    done
    while IFS= read -r line; do
        [ -n "$line" ] || continue
        pid="${line%% *}"
        case "$SELF_PIDS" in *" $pid "*) continue ;; esac
        case " $exclude " in *" $pid "*) continue ;; esac
        case "$line" in *"/${canon##*/}"*) ;; *) continue ;; esac
        if canonical_token_match "$line" "$canon"; then printf '%s\n' "$pid"; return 0; fi
    done <<<"$(grep -F -- "/${canon##*/}" "$PS_OUT" 2>/dev/null)"
    return 1
}

# cwd_probe_load — ONE bounded `lsof -a -d cwd` pass (never the `+D` directory
# walk, which would be unbounded). Best-effort by design: a missing or slow
# lsof sets CWD_DEGRADED and the pass falls back to the argv probe — reported in
# the footer and the log, never a silent pass.
#
# ⛔ CWD_DEGRADED DESCRIBES THE TABLE THAT IS IN `CWD_OUT` NOW, NOT THE PASS'S HISTORY (review
# round 10, P2). It was a LATCH: set to 1 by any failure and cleared NOWHERE, so `holder_recheck`'s
# "the pass HAD a good cwd table and the re-read lost it" guard read the flag's lifetime instead of
# the current table. Reachable ordering with no execution: (a) the pass-start `lsof` times out ⇒
# flag=1; (b) worktree A's re-read SUCCEEDS ⇒ the table in hand is good but the flag stays 1, so the
# guard is skipped — correct by luck; (c) worktree B's re-read FAILS ⇒ the guard is skipped because
# the flag is still 1, `holders_live` runs argv-only, and a checkout whose only witness is its cwd is
# deleted under a live lane — verbatim the round-2 P1 this file claims is closed, in a second
# ordering. Clearing on a successful NON-EMPTY read fixes it and leaves the no-lsof host unchanged:
# that host degrades on EVERY call, so it keeps the documented argv-only behaviour. The footer then
# finally reports the state of the table it names.
cwd_probe_load() {
    CWD_OUT="$(mktemp "${TMPDIR:-/tmp}/pi-reap-cwd.XXXXXX")" || { CWD_OUT=""; CWD_DEGRADED=1; return 0; }
    if ! command -v "$LSOF_BIN" >/dev/null 2>&1; then
        CWD_DEGRADED=1; log "CWD probe degraded: $LSOF_BIN not found — argv-only live-reference check"; return 0
    fi
    run_bounded "$REAP_WT_CWD_TIMEOUT" "$CWD_OUT" "$LSOF_BIN" -a -d cwd -Fpn
    if [ $? != 0 ] || [ ! -s "$CWD_OUT" ]; then
        CWD_DEGRADED=1; log "CWD probe degraded: lsof failed/empty — argv-only live-reference check"
    else
        CWD_DEGRADED=0
    fi
    return 0
}

live_cwd_for() { # <canon> <recorded> [<exclude-pids>] -> pid whose cwd is inside ("" when none)
    # ⛔ THE REAPER'S OWN PROCESS TREE IS **NOT** EXEMPT HERE (#2354). The argv probe skips
    # SELF_PIDS because its own command line carries the path it is judging — a string it wrote
    # itself. A CWD is not that: no process can be *made* to sit in a checkout by the reaper's
    # arguments. Exempting the tree here reproduced a live-lane reap in the field: a lane ran the
    # reaper from worktree A while its OWN session (the reaper's ancestor) sat in worktree B, so B
    # was reported `unref=no-proc` and offered for removal while the lane was still using it.
    # The self-checkout gate above still protects the reaper's OWN directory (decided by path, not
    # by pid), and it runs FIRST, so dropping the pid filter cannot make a self-reap possible.
    # `<exclude-pids>` is the #2721 addition and is NOT that filter: it carries only the holders THIS
    # classification has already DEMOTED as idle shells, so the scan can reach the next holder. It is
    # per-record and caller-supplied — never the reaper's ancestry — so #2354's rule still holds.
    local canon="$1" recorded="$2" exclude="${3:-}" pid="" last=""
    [ -s "$CWD_OUT" ] || return 1
    while IFS= read -r line; do
        case "$line" in
            p*) pid="${line#p}" ;;
            n*)
                last="${line#n}"
                case " $exclude " in *" $pid "*) continue ;; esac
                case "$last" in
                    "$canon"|"$canon"/*|"$recorded"|"$recorded"/*)
                        printf '%s\n' "$pid"; return 0 ;;
                    *"/${canon##*/}"*)
                        if canonical_token_match "$last" "$canon"; then
                            printf '%s\n' "$pid"; return 0
                        fi ;;
                esac ;;
        esac
    done <"$CWD_OUT"
    return 1
}

# ── THE IDLE-SHELL RULE (agent-infra#2721) ─────────────────────────────
# WHY. `live-process` and `live-cwd` answer "is a process holding this checkout?" — and a shell that
# `cd`'d in and never exited answers YES for ever. #2721 measured the cost: the reclaim log recorded
# `KEEP … (a live process has it as cwd)` for nearly every worktree on a wedged cell while 59
# checkouts at 5-6 GB each accumulated and the box lost its disk. A shell at a prompt is not a lane:
# the lane's agent is the shell's CHILD, so a shell with no children is a process nobody is using.
#
# THE RULE, and it is deliberately narrow:
#   a cwd / argv holder is LIVE EVIDENCE unless it is a SHELL whose START TIME is before the
#   worktree's HEAD commit AND which has no child process.
# "Started before the last commit" is #2721's own phrasing of "never did anything here": a lane
# between turns still holds its `pi`/test child, so it does not match; a lane that finished and left
# its `cd` behind does. Every OTHER gate is untouched — dirty / ignored-artifact / open-pr /
# too-recent / detached-unreachable / remote-only-ref all still PRESERVE — so the blast radius of a
# wrong reading here is a re-created checkout, never uncommitted or unpushed work (and `clean` +
# `reachable` are checked before any removal regardless).
# ⛔ FAIL CLOSED ON EVERY UNKNOWABLE: a pid missing from the ps table, a start time that cannot be
# read, a HEAD that cannot be dated, or any probe that cannot answer all leave the holder LIVE.
# ⛔ AND IT IS SWITCHABLE (`REAP_WT_IDLE_SHELL=0`) so an operator can restore the strict reading
# without editing a shipped script. A demotion is NAMED in the pass log.
IDLE_SHELL="${REAP_WT_IDLE_SHELL:-1}"

# proc_start_epoch <pid> -> epoch seconds the process started ("" when unreadable).
# Linux needs no fork: the `/proc/<pid>` DIRECTORY's mtime is set at process creation (measured).
# Elsewhere `ps -o etimes=` then `ps -o etime=`'s `[[dd-]hh:]mm:ss` form (BSD ps has etime).
# An unreadable value is "" — never 0, which would compare as "started at the epoch" and make every
# holder read stale.
proc_start_epoch() {
    local pid="${1:-}" v e f1 f2 f3 rest
    is_pos_int "$pid" || return 1
    # ⛐ THE ROOT IS `$REAP_WT_PROC_ROOT`, NOT A LITERAL `/proc` (review round 5, P2): the same seam
    # `REAP_VENV_PROC_ROOT` gives the venv reaper, for the same reason — pinning this read to `/proc`
    # makes the fallback untestable on a Linux host (a live fixture pid takes THIS branch, so an arm for
    # the `10#` parse decides on whatever process owns that pid). Default `/proc`: production unchanged.
    if [ -r "$REAP_WT_PROC_ROOT/$pid" ]; then
        v="$(stat -c '%Y' "$REAP_WT_PROC_ROOT/$pid" 2>/dev/null)"
        case "$v" in ''|*[!0-9]*) v="" ;; esac
        [ -n "$v" ] && { printf '%s\n' "$v"; return 0; }
    fi
    v="$("$PS_BIN" -o etimes= -p "$pid" 2>/dev/null | tr -d ' \t')"
    case "$v" in ''|*[!0-9]*) v="" ;; esac
    [ -n "$v" ] && { printf '%s\n' "$(( $(now_epoch) - v ))"; return 0; }
    e="$("$PS_BIN" -o etime= -p "$pid" 2>/dev/null | tr -d ' \t')"
    [ -n "$e" ] || return 1
    case "$e" in ''|*[!0-9:-]*) return 1 ;; esac
    # ⛔ EVERY FIELD IS FORCED TO BASE 10 (review round 1, P2): `ps -o etime` prints zero-padded
    # components, so an ordinary `1:08:30` reaches the arithmetic as `08` and bash rejects it as a bad
    # OCTAL constant and the expansion ABORTED: `proc_start_epoch` returned NOTHING, the rule could not
    # prove the holder predated HEAD, and the holder stayed LIVE — an INERT enforcer, never a false
    # reap, on every host that reaches this fallback (on macOS it is the PRIMARY path). `10#` makes the
    # parse literal decimal.
    v=0
    case "$e" in *-*) v=$(( 10#${e%%-*} * 86400 )); e="${e#*-}" ;; esac
    case "$e" in
        *:*:*) f1="${e%%:*}"; rest="${e#*:}"; f2="${rest%%:*}"; f3="${rest#*:}" ;;
        *:*)   f1=0; f2="${e%%:*}"; f3="${e#*:}" ;;
        *)     f1=0; f2=0; f3="$e" ;;
    esac
    is_pos_int "$f1" && is_pos_int "$f2" && is_pos_int "$f3" || return 1
    printf '%s\n' "$(( $(now_epoch) - (v + 10#$f1 * 3600 + 10#$f2 * 60 + 10#$f3) ))"
}

# is_shell_pid <pid> — the process's COMMAND WORD is a shell (its argv[0], from the ps table).
is_shell_pid() {
    local pid="${1:-}" cmd base
    is_pos_int "$pid" || return 1
    [ -s "${PS_OUT:-}" ] || return 1
    cmd="$(awk -v p="$pid" '$1==p { $1=""; $2=""; sub(/^[ \t]+/, ""); print; exit }' "$PS_OUT" 2>/dev/null)"
    [ -n "$cmd" ] || return 1
    cmd="${cmd%% *}"
    base="${cmd##*/}"
    base="${base#-}"
    case "$base" in bash|sh|dash|zsh|ksh|ksh93|mksh|ash|fish) return 0 ;; esac
    return 1
}

# has_child <pid> — a pid with a live child is DOING something (a prompt has none). The reaper's own
# process tree is excluded, exactly as every other witness excludes it.
has_child() {
    local pid="${1:-}"
    is_pos_int "$pid" || return 1
    [ -s "${PS_OUT:-}" ] || return 1
    awk -v p="$pid" -v self=" ${SELF_PIDS:-} " '
        $2==p { if (index(self, " " $1 " ") == 0) { found=1; exit } }
        END { exit !found }' "$PS_OUT" 2>/dev/null
}

# head_epoch_for <sha> -> epoch of that commit ("" when git cannot date it). Bounded like every other
# git probe here, and the failure arm is the PRESERVING one.
head_epoch_for() {
    local sha="${1:-}" v
    [ -n "$sha" ] || return 1
    # Holder checks run serially and read PS_OUT/CWD_OUT. Reuse the pass-owned
    # git buffer so a failed or interrupted probe leaves no untracked sidecar.
    run_bounded "$REAP_WT_GIT_TIMEOUT" "$GIT_OUT" "$GIT_BIN" -C "$REPO_CANON" log -1 --format=%ct "$sha" || return 1
    v="$(head -1 "$GIT_OUT" 2>/dev/null | tr -d ' \t')"
    is_pos_int "$v" || return 1
    printf '%s\n' "$v"
}

# stale_shell_for <pid> <sha> — 0 when this holder is an IDLE SHELL predating the worktree's HEAD.
stale_shell_for() {
    local pid="${1:-}" sha="${2:-}" head start
    [ "$IDLE_SHELL" = 1 ] || return 1
    is_shell_pid "$pid" || return 1
    has_child "$pid" && return 1
    head="$(head_epoch_for "$sha")" || return 1
    start="$(proc_start_epoch "$pid")" || return 1
    [ "$start" -lt "$head" ] || return 1
    return 0
}

# clean_gate <path> -> "<verdict>\t<payload>"
# For `clean` the payload is the allowlisted-EPHEMERAL entries present (they
# must be deleted before `git worktree remove`, which refuses on untracked
# files); otherwise up to 3 offending entries.
clean_gate() {
    local path="$1" out rc buf bad="" ignored="" eph="" n=0 line xy p base
    out="$(mktemp "${TMPDIR:-/tmp}/pi-reap-st.XXXXXX")" || { printf 'status-error\tmktemp-failed\n'; return 0; }
    run_bounded "$REAP_WT_STATUS_TIMEOUT" "$out" \
        "$GIT_BIN" -C "$path" -c core.quotepath=false status --porcelain -z \
        --ignored=traditional --untracked-files=normal
    rc=$?
    case "$rc" in
        0) : ;;
        124) rm -f "$out"; printf 'status-timeout\tstatus exceeded %ss\n' "$REAP_WT_STATUS_TIMEOUT"; return 0 ;;
        *)  rm -f "$out"; printf 'status-error\tgit status rc=%s\n' "$rc"; return 0 ;;
    esac
    # -z: records are NUL-separated "XY<space>PATH". A path containing a newline
    # splits into a line failing the XY check — dirty (fail-closed).
    buf="$(tr '\0' '\n' <"$out")"
    rm -f "$out"
    while IFS= read -r line; do
        [ -n "$line" ] || continue
        if [ "${line:2:1}" != " " ]; then bad="unparseable-status-record"; continue; fi
        xy="${line:0:2}"
        p="${line:3}"
        base="${p%/}"; base="${base##*/}"
        case "$xy" in
            '??'|'!!')
                # ROOT-level ephemeral allowlist ONLY. A NESTED `src/.cache/`
                # is tolerated by NOTHING: `.cache` is deliberately absent from
                # IGNORED_REGENERABLE (a nested cache is operator data). This
                # branch is also what keeps the `clean` payload safe — it admits
                # nothing but space-free ROOT names, and remove_one expands that
                # payload UNQUOTED.
                if [ "${p%/}" = "$base" ] && is_ephemeral_name "$base"; then
                    eph="$eph$p "
                elif [ "$xy" = '!!' ]; then
                    # Ignored: non-blocking ONLY for pure regenerable cache, for the two entries the
                    # FLEET ITSELF MANDATES (lane evidence + the agent-infra pointer, both archived or
                    # valueless — see IGNORED_LANE_EVIDENCE above), or for nothing at all. Anything
                    # else is operator data and PRESERVES (G2b).
                    # ⛔ THE EVIDENCE/POINTER BRANCHES ARE GATED ON REAP_WT_PRESERVE, so the verdict
                    # can never be `clean` for an entry that the removal path will not archive.
                    if is_regenerable_ignored "$p"; then
                        # TOLERATED AND DELIBERATELY NOT COLLECTED. Anything
                        # appended to the `clean` payload is later expanded
                        # UNQUOTED by remove_one (`for entry in $eph`) and
                        # `rm -rf`'d, so the payload MUST stay limited to the
                        # space-free ROOT names the branch above admits: a
                        # nested path with a space would split into fragments
                        # and delete an unrelated, possibly TRACKED directory
                        # (`website (copy)/…` -> `rm -rf $wt/website`).
                        # Ignored entries need no pre-delete anyway — verified:
                        # `git worktree remove` (no --force) returns rc=0 with
                        # an ignored `__pycache__/` present, which is exactly why
                        # the ignored half of this gate exists at all.
                        :
                    elif [ "$REAP_WT_PRESERVE" != 0 ] && is_lane_evidence_entry "$p"; then
                        # The MANDATORY per-lane report (#10220). Not collected into the payload and
                        # not deleted blind: `preserve_before_removal` writes it into
                        # $REAP_WT_PRESERVE_DIR before the checkout is destroyed.
                        :
                    elif [ "$REAP_WT_PRESERVE" != 0 ] && is_agent_pointer_entry "$path" "$p"; then
                        # The gitignored `scripts` SYMLINK (#9475). A pointer carries no work: the
                        # repo's own `tools/link_agent_infra_scripts.py` re-materialises it.
                        :
                    else
                        n=$((n + 1)); [ "$n" -le 3 ] && ignored="$ignored$p "
                    fi
                else
                    n=$((n + 1)); [ "$n" -le 3 ] && bad="$bad$p "
                fi ;;
            *) n=$((n + 1)); [ "$n" -le 3 ] && bad="$bad$p " ;;
        esac
    done <<<"$buf"
    if [ -n "$bad" ]; then
        printf 'dirty\t%s\n' "$(printf '%s' "$bad" | sed 's/ $//')"
    elif [ -n "$ignored" ]; then
        printf 'ignored-artifact\t%s\n' "$(printf '%s' "$ignored" | sed 's/ $//')"
    else
        printf 'clean\t%s\n' "$(printf '%s' "$eph" | sed 's/ $//')"
    fi
}

# preserve_before_removal <path> <sha> <branch> <reason> -> prints the archive dir on success
#
# GATE (b) OF THE REMOVAL PATH: write down what the checkout still holds, THEN let the caller destroy
# it. It is also the reason the two fleet-mandated ignored entries may be called `clean` at all — a
# row is only non-vetoing because the thing that made it non-vetoing is about to be written here
# (clean_gate consults REAP_WT_PRESERVE for exactly that reason).
#
# Writes <REAP_WT_PRESERVE_DIR>/<UTC date>/<slug>.<sha8>/ :
#   lane-evidence.tar.gz  the ROOT lane-evidence entries that exist (the mandatory WORKTREE-REPORT.md
#                         + .worktree-report/, #10220) — NOT collected into any deletion payload
#   worktree.diff         `git diff HEAD`: the working tree vs its own HEAD
#   worktree.status       `git status --porcelain`: what git thought was modified/untracked/ignored
#   manifest.txt          identity (path, branch, sha, reason, time) + what was captured
#
# The directory is `<root>/<UTC date>/<slug>.<sha8>.<pathdigest>` (plus a numeric suffix if that
# identity is already captured — an archive is never overwritten), where <root> is the first WRITABLE
# of REAP_WT_PRESERVE_DIR and REAP_WT_PRESERVE_FALLBACKS.
#
# Returns 0 ONLY when every part that EXISTED at <path> is present in the archive. A partial capture
# returns 1 and the caller must not remove — the same contract as backup_before_removal, and for the
# same measured reason: a LANDED worktree can still hold uncommitted work a human wanted (a fixer
# mid-edit when its PR auto-merged is the ordinary case).
preserve_before_removal() { # <path> <sha> <branch> <reason>
    local path="$1" sha="$2" br="$3" why="$4"
    local slug day dir ev ev_rc ev_why tarf out listed e rc ok=1 disc root mf
    root="${PRESERVE_ROOT_RESOLVED:-$(preserve_dir_resolve)}" || {
        log "PRESERVE-FAIL $path no writable preserve root (configured '$REAP_WT_PRESERVE_DIR', fallbacks '${REAP_WT_PRESERVE_FALLBACKS:-<disabled>}') — nothing may be removed"
        return 1
    }
    [ -n "$root" ] || {
        log "PRESERVE-FAIL $path no writable preserve root (configured '$REAP_WT_PRESERVE_DIR', fallbacks '${REAP_WT_PRESERVE_FALLBACKS:-<disabled>}') — nothing may be removed"
        return 1
    }
    slug="$(printf '%s' "${br#refs/heads/}" | tr '/' '_')"
    [ -n "$slug" ] || slug="detached"
    day="$("$DATE_BIN" -u +%Y-%m-%d 2>/dev/null)" || day="undated"
    # ⛔ THE DIRECTORY IS KEYED ON THE CHECKOUT, NOT ON THE BRANCH (review of #3405, P1). A DETACHED
    # worktree has no branch (`-`), so every detached checkout at one commit maps to the same
    # `$day/-.<sha8>`: two removals in one pass then OVERWRITE each other's tarball, diff, status and
    # manifest — silently destroying the only copy of the earlier lane's evidence AFTER its tree is
    # gone. Detached-at-main is the ordinary dispatch shape, so this was reachable on any busy pass.
    # The path digest makes the directory unique per checkout; the manifest still carries `path=` for
    # a human, and this is an identity key, not a security boundary.
    disc="$(printf '%s' "$path" | cksum | cut -d' ' -f1)"
    dir="$root/$day/$slug.${sha:0:8}.$disc"
    # ⛔ AND NEVER CLOBBER AN EXISTING CAPTURE (review of #3405 round 2, P2). A lane re-dispatched onto
    # the SAME path, branch and head within one UTC day produced the same directory, so the second
    # removal's `rm -f` + truncating writes destroyed the first lane's evidence — after its tree was
    # gone. An occupied directory gets a unique sibling instead; re-running over the SAME checkout (a
    # pass that removed nothing) leaves a harmless duplicate rather than an overwrite.
    if fs_exists_bounded "$REAP_WT_REMOVE_TIMEOUT" "$dir/manifest.txt"; then
        dir="$dir.$(now_epoch)"
        fs_exists_bounded "$REAP_WT_REMOVE_TIMEOUT" "$dir/manifest.txt" && dir="$dir.$$"
    fi
    if ! fs_bounded "$REAP_WT_REMOVE_TIMEOUT" mkdir -p "$dir"; then
        log "PRESERVE-FAIL $path cannot create $dir"
        return 1
    fi
    out="$(mktemp "${TMPDIR:-/tmp}/pi-reap-presv.XXXXXX")" || return 1
    tarf="$dir/lane-evidence.tar.gz"
    fs_bounded "$REAP_WT_REMOVE_TIMEOUT" rm -f "$tarf" 2>/dev/null || true

    # ── the lane's own mandated evidence ─────────────────────────────────
    : >"$out" 2>/dev/null || true
    ev="$(EVIDENCE_ERR_FILE="$out" lane_evidence_present "$path")"; ev_rc=$?
    # ⛔ THE THIRD CALLER (review of #3422 round 12, P3): discarding the status here passed the
    # `!unreadable` sentinel to `tar` as a MEMBER NAME. An unanswered probe is a fail-closed PRESERVE
    # (rc 2), not a capture failure: remove_one maps rc 2 to the late-preserve arm (#4906).
    if [ "$ev_rc" = 3 ]; then
        ev_why="$(head -1 "$out" 2>/dev/null)"
        log "REMOVE-SKIP $path evidence-unreadable: the lane-evidence probe could not answer before the archive${ev_why:+ ($ev_why)} — nothing removed, preserved (fail-closed)"
        rm -f "$out"; return 2
    fi
    if [ -n "$ev" ]; then
        # $ev is space-free ROOT names by construction (see IGNORED_LANE_EVIDENCE) — the same
        # discipline the ephemeral payload relies on. `-C "$path"` keeps the member names relative.
        # shellcheck disable=SC2086
        # ⛔ THE TARBALL IS WRITTEN STRAIGHT INTO THE ARCHIVE, AND THAT IS BOUNDED (review of #3422,
        # P3). `tar` IS the watchdog's child, so its own open() of the output happens inside the
        # bounded fork; only `tb_run`'s redirects (`: >"$out"`, then `tb_timeout … >"$out"`) happen in
        # the caller's shell — two opens of the same path, which is
        # why the diff/status/manifest halves needed fs_write_bounded and this one does not. Round 5
        # rebuilt the tarball off-root "for the same reason" — a false premise, and it made the ONE
        # large artefact be written TWICE (peak usage doubled in $TMPDIR on the box being reclaimed)
        # while a pass killed after this step left a tarball-sized `pi-reap-presv.*.tgz` behind.
        run_bounded "$REAP_WT_REMOVE_TIMEOUT" "$out" "$TAR_BIN" -czf "$tarf" -C "$path" $ev
        rc=$?
        if [ "$rc" != 0 ]; then
            log "PRESERVE-FAIL $path lane-evidence tar rc=$rc"
            fs_bounded "$REAP_WT_REMOVE_TIMEOUT" rm -f "$tarf" 2>/dev/null || true
            rm -f "$out"; return 1
        fi
        run_bounded "$REAP_WT_REMOVE_TIMEOUT" "$out" "$TAR_BIN" -tzf "$tarf"
        rc=$?
        listed="$(cat "$out" 2>/dev/null)"
        if [ "$rc" != 0 ]; then
            log "PRESERVE-FAIL $path lane-evidence tar VERIFY rc=$rc (unreadable archive)"
            fs_bounded "$REAP_WT_REMOVE_TIMEOUT" rm -f "$tarf" 2>/dev/null || true
            rm -f "$out"; return 1
        fi
        for e in $ev; do
            case "$listed" in
                *"$e"*) : ;;
                *) log "PRESERVE-FAIL $path lane-evidence $e missing from the archive"; ok=0 ;;
            esac
        done
        [ "$ok" = 1 ] || { fs_bounded "$REAP_WT_REMOVE_TIMEOUT" rm -f "$tarf" 2>/dev/null || true; rm -f "$out"; return 1; }
    fi

    # ── the diff and the status: what a human would ask for first ────────
    # Written for EVERY removal, not only the evidence rows: gate (b) is a property of destroying a
    # checkout, not of one gate. Both are bounded like every other git probe in this file.
    # ⛔ AND THEY ARE CAPTURED OFF-ROOT, THEN COPIED (review of #3405 round 5, P2). `run_bounded`'s
    # first act is `: >"$out"` IN THE CALLER'S SHELL (lib/bounded.sh) — the open() happens before the
    # watchdog exists, so pointing it at the archive root left the two LARGEST writes into that root
    # as the only unbounded ones, on the same dead-mount path the manifest fix addressed.
    run_bounded "$REAP_WT_GIT_TIMEOUT" "$out" "$GIT_BIN" -C "$path" \
        -c core.quotepath=false diff HEAD --no-color
    rc=$?
    if [ "$rc" != 0 ]; then
        log "PRESERVE-FAIL $path git diff rc=$rc (the working tree could not be captured)"
        rm -f "$out"; return 1
    fi
    fs_write_bounded "$REAP_WT_REMOVE_TIMEOUT" "$dir/worktree.diff" "$out" \
        || { log "PRESERVE-FAIL $path worktree.diff unwritable at $dir"; rm -f "$out"; return 1; }
    run_bounded "$REAP_WT_GIT_TIMEOUT" "$out" "$GIT_BIN" -C "$path" \
        -c core.quotepath=false status --porcelain --untracked-files=normal
    rc=$?
    if [ "$rc" != 0 ]; then
        log "PRESERVE-FAIL $path git status rc=$rc (the working tree could not be captured)"
        rm -f "$out"; return 1
    fi
    fs_write_bounded "$REAP_WT_REMOVE_TIMEOUT" "$dir/worktree.status" "$out" \
        || { log "PRESERVE-FAIL $path worktree.status unwritable at $dir"; rm -f "$out"; return 1; }

    # The manifest is built OFF the archive root (a local temp) and then COPIED through a bounded
    # child: the open() on the archive root is the operation that blocks on a dead mount, and a
    # redirect cannot be wrapped by the watchdog (review of #3405 round 4, P2).
    mf="$out.mf"
    {
        printf 'path=%s\n' "$path"
        printf 'branch=%s\n' "${br:-<detached>}"
        printf 'head=%s\n' "$sha"
        printf 'reason=%s\n' "$why"
        printf 'preserved_at=%s\n' "$("$DATE_BIN" -u +%Y-%m-%dT%H:%M:%SZ 2>/dev/null)"
        printf 'lane_evidence=%s\n' "${ev:-<none>}"
        printf 'restore=tar -xzf lane-evidence.tar.gz -C <checkout>   # then: git apply worktree.diff\n'
    } >"$mf" 2>/dev/null || { log "PRESERVE-FAIL $path cannot build the manifest"; rm -f "$out" "$mf"; return 1; }
    fs_write_bounded "$REAP_WT_REMOVE_TIMEOUT" "$dir/manifest.txt" "$mf" \
        || { log "PRESERVE-FAIL $path manifest unwritable at $dir"; rm -f "$out" "$mf"; return 1; }

    rm -f "$out" "$mf"
    # Final verification, on the artefacts rather than on the exit codes — and BOUNDED, because each
    # of these is a stat on the archive root.
    fs_nonempty_bounded "$REAP_WT_REMOVE_TIMEOUT" "$dir/manifest.txt" \
        || { log "PRESERVE-FAIL $path empty manifest at $dir"; return 1; }
    fs_exists_bounded "$REAP_WT_REMOVE_TIMEOUT" "$dir/worktree.diff" \
        || { log "PRESERVE-FAIL $path no worktree.diff at $dir"; return 1; }
    fs_exists_bounded "$REAP_WT_REMOVE_TIMEOUT" "$dir/worktree.status" \
        || { log "PRESERVE-FAIL $path no worktree.status at $dir"; return 1; }
    if [ -n "$ev" ] && ! fs_nonempty_bounded "$REAP_WT_REMOVE_TIMEOUT" "$tarf"; then
        log "PRESERVE-FAIL $path lane evidence exists but $tarf is missing/empty"
        return 1
    fi
    log "PRESERVED $path -> $dir (evidence=${ev:-none})"
    printf '%s' "$dir"
    return 0
}

# preserve_roots — every candidate root (configured first, then the fallbacks), one per line. This is
# the SINGLE definition of "where an archive may land", used by both the resolver and the retention
# prune: bounding only the configured root left the FALLBACK an unbounded sink — on tmpfs (RAM) or the
# root filesystem, on exactly the box whose configured root is unwritable (review of #3405 round 3, P2).
preserve_roots() {
    printf '%s\n' "$REAP_WT_PRESERVE_DIR"
    # shellcheck disable=SC2086
    for _pr in $REAP_WT_PRESERVE_FALLBACKS; do printf '%s\n' "$_pr"; done
}

# preserve_dir_resolve — the first writable root among REAP_WT_PRESERVE_DIR and
# REAP_WT_PRESERVE_FALLBACKS. `run()` calls it ONCE per pass and exports the answer in
# PRESERVE_ROOT_RESOLVED, which is what the removals use (they run in subshells, so a cache assigned
# inside them would die with the subshell — the earlier "cached" claim was wrong, review of #3405 round
# 3, P3). Emits the root on stdout, or nothing when no candidate can be written (the caller must then
# FAIL, not silently skip: a pass that cannot preserve must not delete).
PRESERVE_DIR_RESOLVED=""
PRESERVE_ROOT_RESOLVED=""
preserve_dir_resolve() {
    local cand probe
    if [ -n "$PRESERVE_DIR_RESOLVED" ]; then printf '%s' "$PRESERVE_DIR_RESOLVED"; return 0; fi
    while IFS= read -r cand; do
        [ -n "$cand" ] || continue
        probe="$cand/.pi-reap-probe.$$"
        # Never write THROUGH a pre-planted name (a symlink/FIFO there would truncate a target or
        # hang the pass); the identity check is the same rule the state-dir resolver uses.
        if fs_exists_bounded "$REAP_WT_REMOVE_TIMEOUT" "$probe"; then continue; fi
        if fs_bounded "$REAP_WT_REMOVE_TIMEOUT" mkdir -p "$cand" \
                && run_bounded "$REAP_WT_REMOVE_TIMEOUT" /dev/null sh -c ': >"$1"' _ "$probe" 2>/dev/null; then
            fs_bounded "$REAP_WT_REMOVE_TIMEOUT" rm -f "$probe" 2>/dev/null || true
            PRESERVE_DIR_RESOLVED="$cand"
            if [ "$cand" != "$REAP_WT_PRESERVE_DIR" ]; then
                log "PRESERVE-DIR-FALLBACK $cand (configured '$REAP_WT_PRESERVE_DIR' is not writable)"
            fi
            printf '%s' "$cand"; return 0
        fi
        fs_bounded "$REAP_WT_REMOVE_TIMEOUT" rm -f "$probe" 2>/dev/null || true
    done <<EOF
$(preserve_roots)
EOF
    return 1
}

# evidence_signature <path> <root>... — a CONTENT signature of the tolerated lane-evidence roots.
# Emits ONE short line: the `cksum` of a sorted stream of `<crc> <size> <path>` lines (one per file, via
# POSIX `cksum`) plus a line for any root that is a symlink. Both sides of the post-archive comparison
# are produced by THIS function, so no two tools' output formats are ever compared — GNU `tar -t` QUOTES
# member names while `find` prints raw bytes, which made a name-listing comparison differ forever on any
# such file (review of #3422 round 9). The size+CRC line also catches what a NAME listing cannot: a
# member that existed at archive time and was appended to or rewritten during it.
#
# ⛔ THE DIGEST IS STREAMED, SO THERE IS NO SIZE CAP (review of #3422 round 10/11). Holding the listing in
# a shell variable forced a cap, and a cap had no honest polarity: `head -c` on a `pipefail` pipeline made
# a READABLE tree red forever via SIGPIPE, and "over the cap ⇒ PRESERVE" made the row permanently
# unreclaimable while the pass reported success — the inert-but-green disease, back again. `| cksum`
# consumes the whole stream and emits 11 bytes, so every file is compared and nothing needs a limit.
#
# ⛔ AND A SYMLINK IS FINGERPRINTED AS A LINK, NEVER FOLLOWED (review of #3422 round 11). `cksum` through
# a DANGLING symlink fails, which would red every pass forever with the false diagnosis "evidence could
# not be walked"; through a live one it makes the target's whole tree count against the checkout, when a
# target outside the checkout cannot be destroyed by the removal at all. The link's own target string is
# what the comparison needs and all it can justify.
#
# _evidence_note <text> — append the walk failure detail to the caller's diagnostic file (#4906).
_evidence_note() {
    [ -n "${EVIDENCE_ERR_FILE:-}" ] || return 0
    printf '%s\n' "$1" >>"$EVIDENCE_ERR_FILE" 2>/dev/null || true
}

# Return code: 0 the signature was taken; 1 the walk could not be completed => caller PRESERVES the
# checkout (fail-closed; never a deletion).
_evidence_signature_emit() {
    local path="$1" r tgt prc
    shift
    for r in "$@"; do
        # `*/*` is unreachable by construction (`is_lane_evidence_entry` requires a ROOT name, so a
        # nested entry can never make a row clean — it is `ignored-artifact` ⇒ PRESERVE upstream), and
        # `''`/`<none>` are the no-evidence encodings. Skipped rather than signed: a name with a slash
        # would silently narrow the digest if that seam ever changed.
        case "$r" in ''|'<none>'|*/*) continue ;; esac
        # ⛔ THE LINK TEST COMES FIRST, because `fs_exists_bounded` deliberately says TRUE for a
        # DANGLING symlink (`-e || -L`), so testing existence before link-ness sent a broken link
        # into the `cksum` arm and red'd every pass (review of #3422 round 11, P2).
        # ⛔ BOUNDED, like every other stat on this path (review of #3422 round 12, P3): a bare
        # `[ -L ]`/`readlink` on a checkout whose mount has hung wedges the whole pass, and the
        # oneshot unit has no timeout — so the doctrine stated above `lane_evidence_present` has to
        # hold HERE too. A `readlink` that fails is a walk that could not complete (preserve), not a
        # `link r -> ` line that compares equal to itself forever.
        #
        # ⛔ AND "COULD NOT ANSWER" IS NOT "ABSENT" HERE EITHER (review of #3422 rounds 13/14). The
        # probes are pure predicates, so their ONLY legitimate non-zero answer is 1 ("not a link" /
        # "not a dir" / "absent"). Whitelisting just `124|125` was not enough: `lib/bounded.sh` can
        # also surface 137 (its sentinel could not be written, so the watchdog SIGKILLs without one),
        # 126/127 from `timeout`, or a killed child — and every one of those read as "absent" drops
        # the root from the digest with rc 0, i.e. an INERT comparison that compares equal to itself
        # forever (measured: two trees, one appended to, both digesting to `4294967295 0`).
        prc=0
        fs_link_bounded "$REAP_WT_REMOVE_TIMEOUT" "$path/$r" || prc=$?
        case "$prc" in
            0)
                prc=0
                tgt="$(fs_bounded_out "$REAP_WT_REMOVE_TIMEOUT" readlink "$path/$r")" || prc=$?
                if [ "$prc" != 0 ]; then _evidence_note "readlink root=$r rc=$prc"; exit 3; fi
                printf 'link %s -> %s\n' "$r" "$tgt"
                continue ;;
            1) : ;;                       # the only legitimate "no"
            *) _evidence_note "link-probe root=$r rc=$prc"; exit 3 ;;  # never answered => preserve
        esac
        prc=0
        fs_isdir_bounded "$REAP_WT_REMOVE_TIMEOUT" "$path/$r" || prc=$?
        case "$prc" in
            0)
                # `-type f` for content, PLUS `-type l` for the links inside the root: `tar` stores an
                # inner link as a link, so retargeting one during the archive is a change the file
                # listing cannot see (review of #3422 round 12, P3). `cksum` would follow such a link,
                # so the link arm prints the link's own target — and a `readlink` that fails there
                # preserves the checkout (round 13, P2) instead of emitting `link <path> -> ` forever.
                prc=0
                fs_bounded_out "$REAP_WT_REMOVE_TIMEOUT" "$FIND_BIN" "$path/$r/" \
                    \( -type f -exec cksum {} + \) -o \
                    \( -type l -exec sh -c 'for l; do t="$(readlink "$l")" || exit 3; printf "link %s -> %s\n" "$l" "$t"; done' sh {} + \) || prc=$?
                if [ "$prc" != 0 ]; then _evidence_note "dir-walk root=$r rc=$prc"; exit 3; fi
                continue ;;
            1) : ;;
            *) _evidence_note "dir-probe root=$r rc=$prc"; exit 3 ;;
        esac
        prc=0
        fs_exists_bounded "$REAP_WT_REMOVE_TIMEOUT" "$path/$r" || prc=$?
        case "$prc" in
            0)
                prc=0
                fs_bounded_out "$REAP_WT_REMOVE_TIMEOUT" cksum "$path/$r" || prc=$?
                if [ "$prc" != 0 ]; then _evidence_note "file-cksum root=$r rc=$prc"; exit 3; fi ;;
            1) : ;;
            *) _evidence_note "file-probe root=$r rc=$prc"; exit 3 ;;
        esac
    done
}

evidence_signature() {
    local path="$1" sig
    shift
    sig="$(_evidence_signature_emit "$path" "$@" | sed '/^$/d' | sort -u | cksum)" || return 1
    printf '%s' "$sig"
    return 0
}

# prune_preserve_archive — bound the new sink, across EVERY root an archive can land in (configured
# AND fallbacks). ONLY dated directories are candidates; anything else in one of those directories is
# operator data and is never touched. Oldest first (the names are dates, so the sorted order IS age
# order), newest kept. Dry run reports without removing. A `date` that cannot answer skips the prune
# and says so (never a guess).
prune_preserve_archive() {
    local days="$REAP_WT_PRESERVE_KEEP_DAYS" cutoff root d
    is_pos_int "$days" || { log "PRESERVE-PRUNE skipped: REAP_WT_PRESERVE_KEEP_DAYS='$days' is not a number"; return 0; }
    [ "$days" -gt 0 ] || return 0
    cutoff="$("$DATE_BIN" -u -d "@$(( $(now_epoch) - days * 86400 ))" +%Y-%m-%d 2>/dev/null)" \
        || cutoff="$("$DATE_BIN" -u -v-$((days))d +%Y-%m-%d 2>/dev/null)" \
        || cutoff=""
    [ -n "$cutoff" ] || { log "PRESERVE-PRUNE skipped: DATE_BIN could not compute a cutoff"; return 0; }
    while IFS= read -r root; do
        [ -n "$root" ] || continue
        fs_bounded "$REAP_WT_REMOVE_TIMEOUT" sh -c '[ -d "$1" ]' _ "$root" || continue
        # Sorted so the log reads oldest-first and a failing rm never blocks a younger candidate's
        # evaluation; the selection itself is the date comparison, not the order.
        while IFS= read -r d; do
            [ -n "$d" ] || continue
            fs_isdir_bounded "$REAP_WT_REMOVE_TIMEOUT" "$root/$d" || continue
            case "$d" in
                [0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]) : ;;
                *) continue ;;
            esac
            [ "$d" \< "$cutoff" ] || continue
            if [ "$MODE" = apply ]; then
                if fs_bounded "$REAP_WT_REMOVE_TIMEOUT" "$RM_BIN" -rf "$root/$d"; then
                    log "PRESERVE-PRUNE removed $root/$d (older than $days days)"
                else
                    log "PRESERVE-PRUNE-FAIL $root/$d"
                fi
            else
                log "PRESERVE-PRUNE would remove $root/$d (older than $days days)"
            fi
        done <<INNER
$(fs_bounded_out "$REAP_WT_REMOVE_TIMEOUT" ls -1 "$root" | sort)
INNER
    done <<EOF
$(preserve_roots)
EOF
}

# ── PR-STATE PASS SCOPE (#4371) ──────────────────────────────────────────────────────────────────
# Whether the pass's PR-state read could be evaluated at all. `GH_OK` is the gate's own answer and
# `GH_STATE` its vocabulary (`ok` / `per-head` / `na` / `auth` / `missing` / `unavailable` /
# `degraded`), mapped to the footer by `pr_merged_state_from_gh`.
GH_OK=0
PR_APPLICABLE=0
# A capped initial snapshot requires paginated open-head verification and
# per-head checks before Rule 3. Only a complete initial list takes the fast path.
PR_OPEN_COMPLETE=0
PR_OPEN_COUNT=0
PR_SLUG=""
PR_LAST_ERROR=""
# The seven unconditional pass-scoped PR scratch paths plus the row store, declared HERE so the EXIT
# trap can name every one of them under `set -u` even when the pass exits before `pr_state_load` minted
# anything. `PR_ROWS_FILE_OWNED` says whether THIS pass minted the row store or a caller supplied it
# (`REAP_WT_PR_ROWS_FILE`), because the trap must never delete an input it was handed.
PR_ROWS_FILE=""
PR_ROWS_FILE_OWNED=0
PR_SEEN_FILE=""
PR_CALLS_FILE=""
PR_ERR_FILE=""
PR_DEAD_FILE=""
PR_OPEN_OUT=""
PR_HEAD_OUT=""
PR_HEAD_ERR=""
# ⛔ WHY THE OPEN-PR GATE COULD NOT BE EVALUATED, AS A TOKEN RATHER THAN A GUESS, and the sentence
# that says what to DO about it. The abort used to say "gh unavailable or the origin-remote probe
# failed" — naming two causes it could not distinguish, while the one that actually happens on a cell
# (an INSTALLED and WORKING `gh` that is NOT AUTHENTICATED for this pass's HOME, so `gh` exits 4) was
# not named at all. Measured 2026-10-23 on a cell at 95% used: `/usr/bin/gh` v2.102.0 present,
# `gh pr list` exit 4, HOME with no `~/.config/gh` -> the worktree class aborted for BOTH repos and
# freed 0 MB, reported as "gh unavailable" (#2443). A caller now reads the token: disk-reaper.sh turns
# it into `skipped=<repo> reason=<why>` and keeps reclaiming the repos it CAN verify.
PR_SKIP_REASON=""
PR_SKIP_REMEDY=""
# The host is case-insensitive. Keep the repository spelling and strip userinfo
# before passing a slug to gh. A broken GitHub URL must not disable the veto.
github_slug() {
    printf '%s\n' "$1" | LC_ALL=C awk '
        {
            scheme = sub(/^[[:alpha:]][[:alnum:]+.-]*:\/\//, "")
            sub(/^[^\/]*@/, "")
            if (tolower($0) !~ /^((ssh|www)[.])?github[.]com[.]?([:\/]|$)/) next
            # In scp syntax the colon starts the path, even for numeric owners.
            if (scheme) {
                if (!sub(/^[^:\/]+(:[0-9]+)?\//, "")) exit 1
            } else if (!sub(/^[^:\/]+[:\/]/, "")) exit 1
            sub(/\/$/, "")
            sub(/[.]git$/, "")
            if ($0 !~ /^[[:alnum:]_.-]+\/[[:alnum:]_.-]+$/) exit 1
            print
        }'
}

# pr_scratch_cleanup — remove every pass-scoped PR scratch file (#4371 R3). ONE definition, called
# from the EXIT trap, from the normal end of pass, and from the failure arm that mints a partial set —
# so a fail-closed `exit 3` on a box with 0 bytes free cannot leave seven `pi-reap-pr*` files behind on
# every pass (the leak class: the reaper's own scratch becoming the next pass's disk problem).
# ⛔ `PR_ROWS_FILE` IS DELETED ONLY WHEN THIS PASS MINTED IT. `REAP_WT_PR_ROWS_FILE` is a CALLER's path
# (the suite points it at a directory deliberately), and deleting an input the harness was handed is
# not cleanup — it is the tool destroying evidence it did not create.
pr_scratch_cleanup() {
    rm -f "${PR_SEEN_FILE:-}" "${PR_CALLS_FILE:-}" "${PR_ERR_FILE:-}" "${PR_DEAD_FILE:-}" \
          "${PR_OPEN_OUT:-}" "${PR_HEAD_OUT:-}" "${PR_HEAD_ERR:-}" 2>/dev/null || true
    PR_SEEN_FILE=""; PR_CALLS_FILE=""; PR_ERR_FILE=""; PR_DEAD_FILE=""
    PR_OPEN_OUT=""; PR_HEAD_OUT=""; PR_HEAD_ERR=""
    if [ "${PR_ROWS_FILE_OWNED:-0}" = 1 ]; then
        rm -f "${PR_ROWS_FILE:-}" 2>/dev/null || true
        PR_ROWS_FILE=""
    fi
    return 0
}

# Ask for open heads first. Only non-ancestors need history unless the snapshot hits
# its limit, in which case every candidate must pass both head checks before Rule 3.
# A trailer distinguishes a complete empty array from a successful but empty/partial write.
PR_LIST_JQ='if type == "array" then
    (.[] | [.headRefName, .headRefOid, .state, .number] | @tsv), "@end"
    else error("invalid PR list") end'
PR_COMMIT_JQ='if type == "array" then
    (.[] | [.head.ref, .head.sha,
        (if .state == "open" then "OPEN" elif .state != "closed" then error("invalid PR state")
         elif .merged_at then "MERGED" else "CLOSED" end), .number] | @tsv), "@end"
    else error("invalid PR list") end'

# gh can report HTTP 401 with the generic API exit code instead of auth exit 4.
pr_gh_call() {
    local out="$1" rc
    shift
    : >"$out" 2>/dev/null && : >"$PR_HEAD_ERR" 2>/dev/null || return 125
    tb_timeout "$REAP_WT_GH_TIMEOUT" "$GH_BIN" "$@" >"$out" 2>"$PR_HEAD_ERR"
    rc=$?
    if [ "$rc" = 1 ] && grep -Eq '(^|[ (])HTTP 401([ ):]|$)' "$PR_HEAD_ERR" 2>/dev/null; then
        return 4
    fi
    return "$rc"
}

pr_open_auth_failure() {
    GH_OK=0; GH_STATE="auth"
    PR_SKIP_REASON="gh-not-authenticated(rc=4)"
    PR_SKIP_REMEDY="gh is INSTALLED but NOT AUTHENTICATED for this pass's HOME (${HOME:-unset}): gh reads credentials from \$HOME/.config/gh or GH_TOKEN. Install the timer as the user that owns the lanes (the unit renders Environment=HOME=), or export GH_TOKEN/GITHUB_TOKEN. gh's own words: run 'gh auth login' for that HOME"
    log "GH open-pr-list failed (rc=4) for $PR_SLUG — fail-closed (reason=$PR_SKIP_REASON)"
}

pr_state_load() {
    local slug="" rc url_rc nrows limit
    if [ -n "$REAP_WT_REPO_SLUG" ]; then
        slug="$REAP_WT_REPO_SLUG"
    else
        # The probe's EXIT STATUS decides — reading an empty URL as "no GitHub
        # remote" is fail-OPEN: it silently disables the open-PR veto for the
        # whole pass, which is the same class as reading an empty `ps` table as
        # "no live processes". `git remote get-url origin` exits 2 when origin
        # does not exist, and 0 with a URL otherwise; ONLY those two are
        # decidable. Anything else (probe failure, timeout 124) means the gate
        # cannot be evaluated => fail closed, exactly like `gh` being
        # unavailable. A rc=0 URL that is not github.com still, correctly,
        # yields no slug => the PR gate is genuinely N/A.
        run_bounded "$REAP_WT_GIT_TIMEOUT" "$GIT_OUT" \
            "$GIT_BIN" -C "$REPO_CANON" remote get-url origin
        url_rc=$?
        if [ "$url_rc" != 0 ] && [ "$url_rc" != 2 ]; then
            PR_APPLICABLE=1; GH_OK=0; GH_STATE="unavailable"
            # A git-level failure (127 = no git, 124 = timeout, 128 = the repo itself is unreadable).
            # NOT an authentication problem: the remedy names git, never `gh auth login`.
            case "$url_rc" in
                124) PR_SKIP_REASON="origin-probe-timeout(rc=124)"
                     PR_SKIP_REMEDY="bounded \`git remote get-url origin\` did not answer within ${REAP_WT_GIT_TIMEOUT}s — the checkout or its mount is unresponsive" ;;
                127) PR_SKIP_REASON="git-missing(rc=127)"
                     PR_SKIP_REMEDY="git is not executable for this pass (GIT_BIN=${GIT_BIN})" ;;
                *)   PR_SKIP_REASON="origin-probe-failed(rc=$url_rc)"
                     PR_SKIP_REMEDY="the origin remote of $REPO_CANON could not be read (bounded \`git remote get-url origin\` exit $url_rc) — check the checkout's .git/config" ;;
            esac
            log "GH slug probe failed (rc=$url_rc) for $REPO_CANON — fail-closed (reason=$PR_SKIP_REASON)"
            return 1
        fi
        local origin_url=""
        if [ "$url_rc" = 0 ]; then
            if ! IFS= read -r origin_url <"$GIT_OUT" || [ -z "$origin_url" ]; then
                GH_STATE="unavailable"; PR_SKIP_REASON="origin-probe-unreadable"
                PR_SKIP_REMEDY="git returned no readable origin URL. Check the remote configuration."
                return 1
            fi
            if ! slug="$(github_slug "$origin_url")"; then
                GH_STATE="unavailable"; PR_SKIP_REASON="invalid-repo-slug"
                PR_SKIP_REMEDY="Check the GitHub origin or set REAP_WT_REPO_SLUG to owner/repo."
                return 1
            fi
        fi
    fi
    case "$slug" in
        */*) ;;
        "") PR_APPLICABLE=0; GH_OK=1; GH_STATE="na"; return 0 ;;
        *) GH_STATE="unavailable"; PR_SKIP_REASON="invalid-repo-slug"
           PR_SKIP_REMEDY="Check the GitHub origin or set REAP_WT_REPO_SLUG to owner/repo."
           return 1 ;;
    esac
    PR_APPLICABLE=1
    PR_SLUG="$slug"
    PR_LAST_ERROR=""
    PR_OPEN_COMPLETE=0
    # ⛔ THE LEGACY KNOB'S DEPRECATION IS EMITTED HERE, NOT IN THE STARTUP VALIDATION. Startup owns
    # "this value is not a number"; the ADVICE belongs to the PR path, and emitting it during startup
    # validation would make a read-only `--list` write a log line (A10). It is NEVER forwarded to
    # `--state open`: a live cell carries `REAP_WT_PR_LIMIT=20000`, which older `gh` rejects as a
    # `--limit` — turning a fail-closed repo into a hard outage on exactly the boxes this fixes.
    if [ -n "${REAP_WT_PR_LIMIT:-}" ]; then
        log "GH pr-limit: REAP_WT_PR_LIMIT=$REAP_WT_PR_LIMIT is DEPRECATED and IGNORED — the pass reads \`--state open\` (bound REAP_WT_OPEN_PR_LIMIT=$REAP_WT_OPEN_PR_LIMIT) and answers PR history per head; set REAP_WT_OPEN_PR_LIMIT instead"
    fi
    # ── ALL EIGHT PASS-SCOPED PR SCRATCH FILES ARE MINTED HERE, IN THE PARENT SHELL ────────────────
    # Two reasons. (a) The EXIT trap runs in THIS shell, so a file minted inside `classify_one`'s
    # command substitution (or inside a per-head call) is invisible to it and leaks on every fail-closed
    # exit — on a box with 0 bytes free, that is the pass adding to the problem. (b) `PR_HEAD_OUT` /
    # `PR_HEAD_ERR` are TRUNCATED and reused by every per-head call, which removes two `mktemp` forks
    # from a loop that runs once per non-ancestor candidate.
    # ⛔ REAP_WT_PR_ROWS_FILE IS A TEST/OPERATOR SEAM (`PR_ROWS_FILE_OWNED=0`): the row store's WRITE
    # failing (ENOSPC/EIO on the box #4371 is about) must be fail-closed, and there is no hermetic way
    # to fill a filesystem from a test. Pointing the store at a path whose writes fail is the only
    # portable way to exercise that arm; the ownership flag is what keeps the trap from deleting it.
    if [ -n "${REAP_WT_PR_ROWS_FILE:-}" ]; then
        PR_ROWS_FILE="$REAP_WT_PR_ROWS_FILE"
        PR_ROWS_FILE_OWNED=0
        # Never let a MERGED row from a previous pass stand in for current evidence.
        if [ -f "$PR_ROWS_FILE" ] && [ -s "$PR_ROWS_FILE" ]; then
            GH_STATE=unavailable; PR_SKIP_REASON="row-store-not-empty"
            PR_SKIP_REMEDY="Use a fresh empty REAP_WT_PR_ROWS_FILE or unset the override."
            return 1
        fi
    else
        PR_ROWS_FILE="$(mktemp "${TMPDIR:-/tmp}/pi-reap-prrows.XXXXXX" 2>/dev/null)" || PR_ROWS_FILE=""
        PR_ROWS_FILE_OWNED=1
    fi
    PR_SEEN_FILE="$(mktemp "${TMPDIR:-/tmp}/pi-reap-prseen.XXXXXX" 2>/dev/null)" || PR_SEEN_FILE=""
    PR_CALLS_FILE="$(mktemp "${TMPDIR:-/tmp}/pi-reap-prcalls.XXXXXX" 2>/dev/null)" || PR_CALLS_FILE=""
    PR_ERR_FILE="$(mktemp "${TMPDIR:-/tmp}/pi-reap-prerr.XXXXXX" 2>/dev/null)" || PR_ERR_FILE=""
    # The DEAD marker is a PATH whose PRESENCE means dead: create it, then remove it, so the file's
    # existence (not its content) is the flag — and the subshells that set it all see the same path.
    PR_DEAD_FILE="$(mktemp "${TMPDIR:-/tmp}/pi-reap-prdead.XXXXXX" 2>/dev/null)" || PR_DEAD_FILE=""
    PR_OPEN_OUT="$(mktemp "${TMPDIR:-/tmp}/pi-reap-pr.XXXXXX" 2>/dev/null)" || PR_OPEN_OUT=""
    PR_HEAD_OUT="$(mktemp "${TMPDIR:-/tmp}/pi-reap-prh.XXXXXX" 2>/dev/null)" || PR_HEAD_OUT=""
    PR_HEAD_ERR="$(mktemp "${TMPDIR:-/tmp}/pi-reap-prhe.XXXXXX" 2>/dev/null)" || PR_HEAD_ERR=""
    # ⛔ AN UNWRITABLE SCRATCH SET IS FAIL-CLOSED, NOT "NO PR" (#4371, and #4380 review P1: this guard
    # covers the WRITE, not only the creation). `pr_row_best` answers through PR_ROWS_FILE, so a store
    # that could not be created OR could not be written would make EVERY lookup return the empty
    # string — which every classification reads as "no PR on this head", i.e. the aged rule removes a
    # checkout whose PR state was never read. That is the delete-unlanded-work class, so it is a
    # repo-level refusal rather than a silent degradation.
    if [ -z "$PR_ROWS_FILE" ] || [ -z "$PR_SEEN_FILE" ] || [ -z "$PR_CALLS_FILE" ] || [ -z "$PR_ERR_FILE" ] \
            || [ -z "$PR_DEAD_FILE" ] || [ -z "$PR_OPEN_OUT" ] || [ -z "$PR_HEAD_OUT" ] || [ -z "$PR_HEAD_ERR" ]; then
        pr_scratch_cleanup
        GH_OK=0; GH_STATE="unavailable"
        # ⛔ THE TOKEN IS SPACE-FREE BY CONTRACT (a caller parses this line). The scratch PATH goes in
        # the remedy, never in the token: a TMPDIR containing a space (`/Users/me/My Temp`) would
        # otherwise split the token and make the repo's skip invisible to the reader again (#2443).
        PR_SKIP_REASON="scratch-unwritable"
        PR_SKIP_REMEDY="the PR probe needs scratch files for its row store and could not create them under ${TMPDIR:-/tmp} — a full or read-only scratch dir; a missing row store would read as 'no PR', so this pass refuses"
        log "GH scratch files could NOT be created for $slug — fail-closed (reason=$PR_SKIP_REASON)"
        return 1
    fi
    [ -n "$PR_DEAD_FILE" ] && rm -f "$PR_DEAD_FILE"
    limit="$REAP_WT_OPEN_PR_LIMIT"
    # A single stalled request otherwise strands every registered checkout.
    # Never discard a partial snapshot that could already contain a veto.
    local attempt
    for attempt in 1 2; do
        pr_gh_call "$PR_OPEN_OUT" pr list --repo "$slug" --state open --limit "$limit" \
            --json headRefName,state,number,headRefOid \
            --jq "$PR_LIST_JQ"
        rc=$?
        if [ "$attempt" = 1 ] && [ "$rc" = 124 ] && [ -f "$PR_OPEN_OUT" ] && [ ! -s "$PR_OPEN_OUT" ]; then
            log "GH open-pr-list timed out without rows for $slug — retrying once"
        else
            break
        fi
    done
    if [ "$rc" != 0 ]; then
        case "$rc" in
            4)
                # ⛔ THE EXIT CODE IS THE DIAGNOSIS, and the arms are disjoint remedies: `gh` documents
                # 4 as "requires authentication" (gh help exit-codes), which is a DIFFERENT fix from a
                # missing binary, a timeout, or an API error. Collapsing them into "gh unavailable" is
                # how a cell spent hours on a full disk with a working gh (#2443). These three are
                # REPO-LEVEL: a per-head query cannot do better with the same credentials or binary,
                # so the pass aborts before it classifies anything.
                pr_open_auth_failure
                return 1 ;;
            124)
                GH_OK=0; GH_STATE="unavailable"
                PR_SKIP_REASON="gh-timeout(rc=124)"
                PR_SKIP_REMEDY="gh did not answer within REAP_WT_GH_TIMEOUT=${REAP_WT_GH_TIMEOUT}s — a busy shared account; raise the timeout or let the next pass retry"
                log "GH open-pr-list timed out (rc=$rc) for $slug — fail-closed (reason=$PR_SKIP_REASON)"
                return 1 ;;
            127)
                GH_OK=0; GH_STATE="missing"
                PR_SKIP_REASON="gh-missing(rc=127)"
                PR_SKIP_REMEDY="gh is not executable for this pass (GH_BIN=${GH_BIN}) — install it or point GH_BIN at an absolute path"
                log "GH open-pr-list unavailable (rc=$rc) for $slug — fail-closed (reason=$PR_SKIP_REASON)"
                return 1 ;;
            *)
                GH_OK=0; GH_STATE="unavailable"
                PR_SKIP_REASON="gh-open-pr-list-failed(rc=$rc)"
                PR_SKIP_REMEDY="the \`gh pr list --state open --limit $limit\` read failed for ${slug} (exit $rc) — the open-PR veto cannot be evaluated, so no checkout in this repo may be removed; check GitHub connectivity and repository access"
                log "GH open-pr-list failed (rc=$rc) for $slug — fail-closed (reason=$PR_SKIP_REASON)"
                return 1 ;;
        esac
    fi
    # ── TRUNCATION IS A FALLBACK, NOT A REFUSAL AND NOT AN ABSENCE ────────────────────────────────
    local open_rows=""
    if ! open_rows="$(pr_rows_normalize "$PR_OPEN_OUT" open)"; then
        GH_OK=0; GH_STATE="unavailable"
        PR_SKIP_REASON="gh-open-pr-list-unreadable"
        PR_SKIP_REMEDY="Expected a complete list of open PR heads. Check gh output and scratch space."
        return 1
    fi
    nrows="$(printf '%s\n' "$open_rows" | awk 'NF {n++} END {print n+0}')" || return 1
    if [ "$nrows" -ge "$((10#$limit))" ]; then
        # A fork can change heads between reads and be absent from commit history.
        # Both snapshots veto removal. Only the paginated one must stand on its own.
        local paged_rows="" paged_count
        log "GH open-pr-list TRUNCATED at limit=$limit for $slug (rows=$nrows) — paging open heads before history is answered PER HEAD"
        pr_gh_call "$PR_OPEN_OUT" api "repos/$slug/pulls?state=open&per_page=100" --paginate --jq "$PR_COMMIT_JQ"
        rc=$?
        if [ "$rc" = 4 ]; then pr_open_auth_failure; return 1; fi
        if [ "$rc" != 0 ] || ! paged_rows="$(pr_rows_normalize "$PR_OPEN_OUT" open)" ||
                ! paged_count="$(printf '%s\n' "$paged_rows" | awk -F'\t' 'NF {if (seen[$4]++) exit 1; n++} END {print n+0}')" ||
                [ "$paged_count" -lt "$((10#$limit))" ]; then
            GH_OK=0; GH_STATE="unavailable"; PR_SKIP_REASON="gh-open-pr-list-unreadable"
            PR_SKIP_REMEDY="Cannot confirm all open heads after truncation. Check the paginated pulls response."
            return 1
        fi
        open_rows="$open_rows"$'\n'"$paged_rows"
        nrows=$((nrows + paged_count))
        GH_OK=1; GH_STATE="per-head"; PR_OPEN_COMPLETE=0
    else
        GH_OK=1; GH_STATE="ok"; PR_OPEN_COMPLETE=1
    fi
    if [ -n "$open_rows" ] && ! pr_rows_store_append "$open_rows"; then
        GH_OK=0; GH_STATE="unavailable"
        PR_SKIP_REASON="row-store-unwritable"
        PR_SKIP_REMEDY="the complete open-PR read for ${slug} could NOT be persisted to its row store under ${TMPDIR:-/tmp} (out of space or read-only) — an unpersisted read answers 'no PR' for every head, so this pass refuses rather than reclaim"
        log "GH open-pr-list rows could NOT be stored (row store unwritable) for $slug — fail-closed: no head is answerable from a store that did not take the read"
        return 1
    fi
    PR_OPEN_COUNT="$nrows"
    if [ "$PR_OPEN_COMPLETE" = 1 ]; then
        log "GH open-pr-list complete for $slug (open_rows=$nrows limit=$limit) — open-PR veto cached; non-ancestor history answered per head"
    fi
    return 0
}

# gh api --paginate applies the filter to each page. Reject the entire answer on
# a malformed row or missing final trailer, even if earlier pages looked valid.
# A deleted fork may still have a head SHA but no branch name.
pr_rows_normalize() {
    # Git forbids ASCII space and control bytes, not Unicode whitespace.
    LC_ALL=C awk -F'\t' -v mode="$2" '
        $0 == "@end" { complete=1; next }
        { complete=0 }
        NF != 4 || $4 !~ /^[1-9][0-9]*$/ || $3 !~ /^(OPEN|MERGED|CLOSED)$/ { exit 1 }
        mode == "open" && $3 != "OPEN" { exit 1 }
        $1 ~ /[[:space:][:cntrl:]~^:?*\[\\]|\.\.|@\{|(^|\/)[.\/]|\.lock(\/|$)|[.\/]$/ { exit 1 }
        $2 !~ /^[a-fA-F0-9]+$/ || length($2) != 40 { exit 1 }
        { printf "%s\t%s\t%s\t%s\n", $1, tolower($2), $3, $4 }
        END { if (!complete) exit 1 }
    ' "$1"
}

# pr_row_best <column> <value> [only_open] -> "STATE\tNUMBER\tOID" of the most DECISIVE PR
# that matches, or "" when none does. Decision order is OPEN > MERGED > CLOSED:
# an OPEN PR must veto a removal, and a branch that was closed unmerged and
# later merged must read as landed. Two PRs on one head ref are normal (a
# reopened or re-landed change), so the row order decides nothing.
#
# ⛔ THE OID IS RETURNED, AND IT IS NOT DECORATION (#2756 review, P0). A branch
# NAME is reused: after `feat/x` lands, the next lane may check `feat/x` out
# again and commit new work, with no PR yet. Matching on the name alone then
# finds the OLD MERGED PR and "proves" UNLANDED work disposable. The caller must
# require `headRefOid == this HEAD` before a MERGED row may remove anything —
# GitHub durably holds the PR's head sha, so that equality is what makes both
# the removal and the revocable-ref waiver sound.
#
# `only_open` (3rd arg, default 0) restricts the match to rows whose state is OPEN. The fast open-PR
# veto in `classify_one` uses it: a CLOSED/MERGED row cached on the same branch name must not mask the
# fact that a PR on THIS head is open — the veto is a veto, and a stale sibling row cannot vote it down.
#
# Only an empty snapshot can answer the veto without reading the store. Losing
# rows after a successful write must never turn a protected head into an absence.
pr_row_best() {
    [ -n "${2:-}" ] || return 0
    if [ "${3:-0}" = 1 ] && [ "$PR_OPEN_COUNT" = 0 ] && [ ! -f "$PR_ROWS_FILE" ] &&
            [ "$PR_ROWS_FILE_OWNED" = 0 ]; then return 0; fi
    [ -f "$PR_ROWS_FILE" ] || return 1
    LC_ALL=C awk -F'\t' -v c="$1" -v v="$2" -v oo="${3:-0}" -v min_rows="$PR_OPEN_COUNT" '
        BEGIN { if (c == 2) v = tolower(v) }
        (c == 2 ? tolower($2) : $c) == v && (oo == 0 || $3 == "OPEN") {
            rank = ($3 == "OPEN") ? 3 : ($3 == "MERGED" ? 2 : ($3 == "CLOSED" ? 1 : 0))
            if (rank > best) { best = rank; st = $3; num = $4; oid = tolower($2) }
        }
        END { if (NR < min_rows) exit 1; if (best > 0) printf "%s\t%s\t%s\n", st, num, oid }' "$PR_ROWS_FILE"
}
# ── PER-HEAD LOOKUPS (#4371) — THE ANSWER, NOT AN OPTIMISATION ───────────────────────────────
# ⛔ EVERYTHING HERE IS A FILE, NEVER A VARIABLE. `classify_one` runs inside a COMMAND
# SUBSTITUTION (`crumb="$(classify_one …)"`), so any cache or counter set in there dies with that
# subshell — the same trap the claim probe and the remote advertisement already document. A variable
# cache would re-query a head for every record (turning one pass into hundreds of network calls) and
# would never accumulate the failure count that declares the gate dead.
#   PR_ROWS_FILE  appended rows (same shape as the open read) — the ONE store `pr_row_best` reads
#   PR_SEEN_FILE  one line per head already asked: `<outcome>\t<key>\t<reason>` — the memo
#   PR_CALLS_FILE one line per per-head call (`ok:ref` / `ok:sha` / `err:ref:<rc>` / `err:sha:<rc>`)
#   PR_DEAD_FILE  present = the surface answered nothing; every later head is UNVERIFIABLE
#   PR_ERR_FILE   the LAST failure token, so a preserve row can name WHY a head was unanswerable
#   PR_HEAD_OUT / PR_HEAD_ERR  the ONE reusable answer/stderr pair a per-head call truncates and fills
PR_UNVERIFIED="UNVERIFIABLE"
# ⛔ THE PATHS THEMSELVES ARE DECLARED AT THE TOP (#4371 R3), with the other pass-scoped PR globals, so
# the EXIT trap can name them under `set -u` even when `pr_state_load` never ran. Only the POLICY
# constant lives here.
#   PR_SEEN= / PR_HEAD_CALLS / PR_HEAD_OK / PR_HEAD_ERRORS / PR_GATE_DEAD were the in-memory counters of
#   the #4380 shape; they never survived `classify_one`'s command substitution and are DELETED rather
#   than kept as inert knobs a reader would trust. The files above are the counters.

# pr_gate_dead <rc> — the PR surface is unusable for the REST of this pass; every remaining head is
# UNVERIFIABLE (preserved) and the pass exits fail-closed at the end. It is set when the surface has
# never answered once, or after REAP_WT_PR_HEAD_MAX_FAILURES failures — so a transient blip cannot
# turn a whole repo into "unverifiable" while a genuinely broken gh cannot cost N calls.
pr_gate_dead() {
    [ -n "$PR_DEAD_FILE" ] || return 0
    [ -f "$PR_DEAD_FILE" ] && return 0
    local rc="$1" reason remedy state
    case "$rc" in
        4)   state="auth"
             reason="gh-not-authenticated(rc=4)"
             remedy="gh is INSTALLED but NOT AUTHENTICATED for this pass's HOME (${HOME:-unset}): gh reads credentials from \$HOME/.config/gh or GH_TOKEN. Install the timer as the user that owns the lanes (the unit renders Environment=HOME=), or export GH_TOKEN/GITHUB_TOKEN. gh's own words: run 'gh auth login' for that HOME" ;;
        124) state="unavailable"
             reason="gh-timeout(rc=124)"
             remedy="gh did not answer within REAP_WT_GH_TIMEOUT=${REAP_WT_GH_TIMEOUT}s — a busy shared account; raise the timeout or let the next pass retry" ;;
        127) state="missing"
             reason="gh-missing(rc=127)"
             remedy="gh is not executable for this pass (GH_BIN=${GH_BIN}) — install it or point GH_BIN at an absolute path" ;;
        *)   state="unavailable"
             reason="gh-error(rc=$rc)"
             remedy="gh failed for ${PR_SLUG} (exit $rc) — check GitHub connectivity and repository access" ;;
    esac
    printf '%s\n%s\n%s\n' "$state" "$reason" "$remedy" >"$PR_DEAD_FILE" 2>/dev/null || return 0
    log "GH gate DEAD for ${PR_SLUG} (reason=$reason) — every remaining head is UNVERIFIABLE and therefore preserved, never removed (fail-closed)"
    return 0
}

# ⛔ THE MEMO RECORDS WHAT WAS ASKED **AND WHAT WAS ANSWERED** (#4380 review, P0). The memo used to be
# written BEFORE the query, so a head that could NOT be answered left its key behind with nothing in the
# row store — and the next record carrying that head skipped the query, fell through to `pr_row_best`,
# and was answered "" — which every classification reads as a VERIFIED "no PR on this head". The same
# unanswerable head then got two verdicts depending only on how many records carried it: preserved on
# first sight, REMOVED on the second. On a box with 203 worktrees duplicate head shas are the normal
# case and the per-head budget is guaranteed to run out, so that was not a corner.
# Lines are `<outcome>\t<key>\t<reason>`: `ok` (answered; its rows are in the store) or `err` (asked and
# NOT answerable — re-emit the UNVERIFIABLE sentinel, never re-query, never answer "").
# `PR_ERR_FILE` keeps the LAST failure token because `PR_LAST_ERROR` is assigned inside a command
# substitution and dies with it, so the preserve row could not otherwise say WHY.
pr_seen_get() {  # <key> -> "ok" / "err<TAB><reason>" / "" (never asked this pass)
    [ -n "${PR_SEEN_FILE:-}" ] && [ -s "$PR_SEEN_FILE" ] || return 0
    PR_SEEN_KEY="$1" awk -F'\t' '
        $2 == ENVIRON["PR_SEEN_KEY"] { printf "%s%s\n", $1, ($1 == "ok" ? "" : "\t" $3); exit }
    ' "$PR_SEEN_FILE" 2>/dev/null
}
pr_seen_put() {  # <outcome> <key> [reason]
    [ -n "${PR_SEEN_FILE:-}" ] || return 0
    printf '%s\t%s\t%s\n' "$1" "$2" "${3:-}" >>"$PR_SEEN_FILE" 2>/dev/null || true
}
# pr_rows_store_append <rows> — append to the ONE store `pr_row_best` reads, and return non-zero when the
# rows did NOT become readable. ⛔ AN ANSWER THAT CANNOT BE PERSISTED IS "COULD NOT ANSWER" (#4380 review,
# P1): the store guard below only checks that `mktemp` CREATED the files, so a write that fails
# (ENOSPC/EIO — the exact state #4371 describes, 0 bytes free) used to discard a correctly-read answer
# and let the reader see "no PR". The rc is checked AND the store is read back, because a short write can
# still report success.
pr_rows_store_append() {
    local rows="$1" before="" after="" last=""
    [ -n "${PR_ROWS_FILE:-}" ] && [ -n "$rows" ] || return 1
    before="$(printf '%s' "$rows" | wc -c 2>/dev/null | tr -d ' ')"
    case "$before" in ''|*[!0-9]*) before=0 ;; esac
    printf '%s\n' "$rows" >>"$PR_ROWS_FILE" 2>/dev/null || return 1
    after="$(wc -c <"$PR_ROWS_FILE" 2>/dev/null | tr -d ' ')"
    case "$after" in ''|*[!0-9]*) return 1 ;; esac
    [ "$after" -ge "$before" ] || return 1
    last="${rows##*$'\n'}"
    grep -qxF -- "$last" "$PR_ROWS_FILE" 2>/dev/null || return 1
    return 0
}

# Keep separate streaks. Alternating healthy branch reads and failing commit
# reads must still stop a pass with an unavailable commit endpoint.
pr_head_failure() {
    local kind="$1" rc="$2" streak
    PR_LAST_ERROR="$3"
    printf 'err:%s:%s\n' "$kind" "$rc" >>"$PR_CALLS_FILE" 2>/dev/null || { pr_gate_dead "$rc"; return 1; }
    streak="$(awk -F: '
        /^ok:ref$/  { sr = 0; next }
        /^ok:sha$/  { ss = 0; next }
        /^err:ref:/ { sr++; next }
        /^err:sha:/ { ss++; next }
        END { print (sr > ss ? sr : ss) + 0 }' "$PR_CALLS_FILE")" || { pr_gate_dead 1; return 1; }
    if [ "$rc" = 4 ] || [ "$rc" = 127 ] || [ "$streak" -ge "$REAP_WT_PR_HEAD_MAX_FAILURES" ]; then
        pr_gate_dead "$rc"
    else
        log "GH per-head read FAILED (kind=$kind reason=$PR_LAST_ERROR streak=$streak) — preserving checkout"
    fi
    return 1
}

# Only the missing-commit diagnostic for this request proves an empty answer.
# Accept gh's compact error object without requiring a JSON tool on the host.
pr_missing_commit() {
    local sha="${1%/pulls}"
    sha="${sha##*/}"
    LC_ALL=C awk -v sha="$sha" '
        function matches(msg, prefix) {
            prefix = "No commit found for SHA"
            return msg == prefix || (index(msg, prefix ": ") == 1 &&
                tolower(substr(msg, length(prefix) + 3)) == tolower(sha))
        }
        BEGIN { if (length(sha) != 40 || sha !~ /^[[:xdigit:]]+$/) exit 1 }
        FILENAME == ARGV[1] {
            if (FNR != 1 || !sub(/^gh: /, "") || !sub(/ \(HTTP 422\)$/, "") || !matches($0)) exit 1
            diagnostic = 1
            next
        }
        {
            if (FNR != 1 || /[[:cntrl:]]/ || !sub(/^ *\{ */, "") || !sub(/ *\} *$/, "")) exit 1
            n = split($0, fields, / *, */)
            for (i = 1; i <= n; i++) {
                field = fields[i]
                if (sub(/^"message" *: *"/, "", field)) {
                    if (message++ || !sub(/"$/, "", field) || !matches(field)) exit 1
                } else if (field ~ /^"status" *: *("422"|422)$/) {
                    if (status++) exit 1
                } else if (field ~ /^"documentation_url" *: *"https:\/\/[^"\\ ]+"$/) {
                    if (url++) exit 1
                } else exit 1
            }
            if (!message) exit 1
        }
        END { if (!diagnostic) exit 1 }
    ' "$PR_HEAD_ERR" "$PR_HEAD_OUT"
}

# On success populate the caller's local rows. Both scratch paths belong to the parent.
pr_head_call() {
    local kind="$1" rc nrows calls
    shift
    PR_LAST_ERROR=""
    [ -n "$PR_DEAD_FILE" ] && [ -f "$PR_DEAD_FILE" ] && { PR_LAST_ERROR="gate-dead"; return 1; }
    calls="$(grep -c . "$PR_CALLS_FILE" 2>/dev/null || true)"
    case "$calls" in ''|*[!0-9]*) calls=0 ;; esac
    if [ "$((10#${calls}))" -ge "$((10#${REAP_WT_PR_HEAD_MAX_CALLS}))" ]; then
        PR_LAST_ERROR="per-head-budget-exhausted($REAP_WT_PR_HEAD_MAX_CALLS)"
        log "GH per-head budget exhausted ($REAP_WT_PR_HEAD_MAX_CALLS calls) — every remaining head is UNVERIFIABLE (preserved); the next pass continues (rotation)"
        return 1
    fi
    # ⛔ FAIL-CLOSED PRE-TRUNCATION. If either file cannot be emptied, an answer written into a stale one
    # is indistinguishable from no answer at all — which every caller reads as "no PR".
    if ! : >"$PR_HEAD_OUT" 2>/dev/null || ! : >"$PR_HEAD_ERR" 2>/dev/null; then
        PR_LAST_ERROR="scratch-unwritable"
        return 1
    fi
    # `tb_timeout` (not `tb_run`): the stderr is the DIAGNOSIS on a 422, and `tb_run` discards it.
    pr_gh_call "$PR_HEAD_OUT" "$@"
    rc=$?
    if [ "$rc" = 1 ]; then
        case "${1:-}:${2:-}" in
            api:repos/*/commits/*/pulls)
                # gh may print the error JSON to stdout. Never reinterpret a
                # partially paginated answer (TSV rows or trailers) as empty.
                if pr_missing_commit "$2"; then
                    printf 'ok:sha\n' >>"$PR_CALLS_FILE" 2>/dev/null || { pr_gate_dead 1; return 1; }
                    log "GH commit-sha not on remote (HTTP 422) — verified no PR for this head"
                    return 0
                fi ;;
        esac
    fi
    if [ "$rc" != 0 ]; then
        pr_head_failure "$kind" "$rc" "per-head-gh-failed(rc=$rc)"
        return 1
    fi
    if ! rows="$(pr_rows_normalize "$PR_HEAD_OUT" "$kind")"; then
        pr_head_failure "$kind" 1 "per-head-unreadable"
        return 1
    fi
    nrows="$(printf '%s\n' "$rows" | awk 'NF {n++} END {print n+0}')" || return 1
    if [ "$nrows" -ge "$REAP_WT_PR_HEAD_LIMIT" ]; then
        pr_head_failure "$kind" 1 "per-head-truncated(limit=$REAP_WT_PR_HEAD_LIMIT)"
        return 1
    fi
    printf 'ok:%s\n' "$kind" >>"$PR_CALLS_FILE" 2>/dev/null || { pr_gate_dead 1; PR_LAST_ERROR="scratch-unwritable"; return 1; }
    return 0
}

# pr_head_rows <key> <kind> <gh args...> — memoised per key; on success the new rows are APPENDED to
# PR_ROWS_FILE, so `pr_row_best` (the ONE matcher) resolves them exactly as it resolves open rows.
pr_head_rows() {
    local key="$1" kind="$2" rows="" seen=""; shift 2
    # A head already ANSWERED this pass needs no second query — its rows are in the store. A head that
    # could not be answered keeps answering UNVERIFIABLE (preserve): never a re-query, never "no PR".
    seen="$(pr_seen_get "$key")"
    case "$seen" in
        ok) return 0 ;;
        err*)
            # `seen` is "err<TAB><reason>"; `cut` is used because a backslash-escaped TAB is NOT a pattern
            # in every bash this suite must run on, while a literal TAB is invisible in review.
            PR_LAST_ERROR="$(printf '%s' "$seen" | cut -f2)"
            printf '%s\n' "${PR_LAST_ERROR:-unstated}" >>"$PR_ERR_FILE" 2>/dev/null || true
            return 1 ;;
    esac
    if ! pr_head_call "$kind" "$@"; then
        pr_seen_put err "$key" "${PR_LAST_ERROR:-unstated}"
        printf '%s\n' "${PR_LAST_ERROR:-unstated}" >>"$PR_ERR_FILE" 2>/dev/null || true
        return 1
    fi
    # ONE normalizer (#4371): the same reader the open snapshot uses, so a detached PR (empty `head.ref`)
    # is never dropped here while being kept there.

    # ⛔ BOTH the query AND the store write must have succeeded before a head counts as ANSWERED.
    if [ -n "$rows" ] && ! pr_rows_store_append "$rows"; then
        PR_LAST_ERROR="row-store-unwritable"
        log "GH per-head answer for $key could NOT be stored (row store unwritable) — UNVERIFIABLE and therefore preserved (fail-closed, not 'no PR')"
        pr_seen_put err "$key" "$PR_LAST_ERROR"
        printf '%s\n' "$PR_LAST_ERROR" >>"$PR_ERR_FILE" 2>/dev/null || true
        return 1
    fi
    pr_seen_put ok "$key"
    return 0
}

# Either endpoint can add an OPEN row that matches only the other key.
pr_open_for_head() {
    local branch="$1" sha="$2" by_ref="" by_oid=""
    if [ "$branch" != "-" ]; then
        by_ref="$(pr_row_best 1 "${branch#refs/heads/}" 1)" || return 1
    fi
    if [ -n "$sha" ]; then
        by_oid="$(pr_row_best 2 "$sha" 1)" || return 1
    fi
    pr_open_row="${by_ref:-$by_oid}"
}

# Populate classify_one's local PR fields directly. A here-string to unpack
# these values needs scratch space on Bash 3, which can fail on a full disk.
pr_lookup_for_head() {
    local branch="$1" sha="$2" pr="" pr_rest="" pr_open_row=""
    pr_why=""
    if [ "$branch" != "-" ]; then
        pr="$(pr_state_for_ref "${branch#refs/heads/}")" || pr="$PR_UNVERIFIED"
        pr_key="head-ref ${branch#refs/heads/}"
        if [ -n "$pr" ]; then
            pr_state="${pr%%$'\t'*}"; pr_rest="${pr#*$'\t'}"
            pr_num="${pr_rest%%$'\t'*}"; pr_oid="${pr_rest#*$'\t'}"
            # A MERGED row whose head is NOT this commit names OTHER work on a reused branch name. It is
            # not evidence about this head: forget it (keeping the name for the row's note) and let the
            # sha lookup answer (G14f/G14j).
            if [ "$pr_state" = "MERGED" ] && [ "$pr_oid" != "$sha" ]; then
                pr_other="$pr_key"; pr=""; pr_state=""; pr_num=""; pr_oid=""
            fi
        fi
    fi
    # After truncation even an exact branch match can hide an open PR on another ref.
    if [ -n "$sha" ] && { [ -z "$pr" ] || { [ "$PR_OPEN_COMPLETE" != 1 ] &&
            [ "$pr_state" != OPEN ] && [ "$pr_state" != "$PR_UNVERIFIED" ]; }; }; then
        local by_sha
        by_sha="$(pr_state_for_sha "$sha")" || by_sha="$PR_UNVERIFIED"
        if [ -z "$pr" ] || [ "${by_sha%%$'\t'*}" = OPEN ] || [ "${by_sha%%$'\t'*}" = "$PR_UNVERIFIED" ]; then
            pr="$by_sha"
            pr_key="head-sha ${sha:0:12}"
        fi
    fi
    if ! pr_open_for_head "$branch" "$sha"; then
        pr="$PR_UNVERIFIED"
    elif [ -n "$pr_open_row" ]; then
        pr="$pr_open_row"
    fi
    if [ -n "$pr" ]; then
        pr_state="${pr%%$'\t'*}"; pr_rest="${pr#*$'\t'}"
        pr_num="${pr_rest%%$'\t'*}"; pr_oid="${pr_rest#*$'\t'}"
    fi
    case "$pr_num" in ''|*[!0-9]*) : ;; *) prnum_note=" (#$pr_num)" ;; esac
    if [ "$pr_state" = "$PR_UNVERIFIED" ]; then
        # The token comes from PR_ERR_FILE: `PR_LAST_ERROR` is set inside a command substitution (the
        # read itself runs in one), so a local read of it here is always empty and every row would print
        # the same useless fallback (#4380 review, P2).
        pr_why="$(tail -n 1 "$PR_ERR_FILE" 2>/dev/null)"
    fi
}

# pr_state_for_ref <branch-name> — "STATE\tNUMBER\tOID", the UNVERIFIED sentinel, or "" for a
# VERIFIED "no PR on this head".
#
# ⛔ IT ALWAYS ASKS PER HEAD (#4371). The row store now pre-caches ONLY open PRs, so `pr_row_best` can
# answer "open" from it but never "merged" — history for this head has to be read, exactly once per pass
# (PR_SEEN_FILE memoises both answers and both failures), no matter how many records carry the head.
# `pr_head_rows` owns the memo: it returns 0 only for a head that was ANSWERED (and whose rows are
# therefore in the store), non-zero for one that could not be — which is the sentinel, never "no PR".
pr_state_for_ref() {
    local ref="$1"
    pr_head_rows "r:$ref" ref pr list --repo "$PR_SLUG" --head "$ref" --state all \
        --limit "$REAP_WT_PR_HEAD_LIMIT" --json headRefName,state,number,headRefOid \
        --jq "$PR_LIST_JQ" \
        || { printf '%s\t\t\t\n' "$PR_UNVERIFIED"; return 0; }
    pr_row_best 1 "$ref" || printf '%s\t\t\n' "$PR_UNVERIFIED"
}

# pr_state_for_sha <commit> — the same, keyed on the PR's headRefOid. This is what makes a
# squash-merged DETACHED checkout provable at all: after a squash the head is not an ancestor of
# main, so the PR association is the only durable record that the work landed.
pr_state_for_sha() {
    local sha="$1"
    pr_head_rows "s:$sha" sha api "repos/${PR_SLUG}/commits/${sha}/pulls" \
        --paginate --jq "$PR_COMMIT_JQ" \
        || { printf '%s\t\t\t\n' "$PR_UNVERIFIED"; return 0; }
    pr_row_best 2 "$sha" || printf '%s\t\t\n' "$PR_UNVERIFIED"
}
# path_ctime <path> -> the path's inode-change time in epoch seconds, or "" when
# it cannot be read. RULE 7's second witness (#2721): HEAD's COMMIT date is not
# the checkout's age — a checkout created minutes ago from an hours-old main has
# an hours-old HEAD, which is exactly how a 4-minute-old lane was classified as
# aged. Portable without a capability probe: GNU `stat -c %Z` first, BSD
# `stat -f %c` second; anything non-numeric (a `--help` on a stat that does not
# know the flag) is an unusable witness, never a zero.
#
# REAP_WT_TREE_TS supplies an ALREADY-MEASURED witness (a caller that probed the
# tree, or a test that needs the floor deterministic). It is validated at startup
# (run()), because a typo here would silently remove the witness and leave rule 7
# measuring HEAD's commit date only — the exact hole this witness closes.
path_ctime() {
    local p="$1" ts=""
    if [ -n "${REAP_WT_TREE_TS:-}" ]; then printf '%s\n' "$REAP_WT_TREE_TS"; return 0; fi
    ts="$(stat -c %Z "$p" 2>/dev/null)" || ts=""
    case "$ts" in ''|*[!0-9]*) ts="$(stat -f %c "$p" 2>/dev/null)" || ts="" ;; esac
    case "$ts" in ''|*[!0-9]*) printf '' ;; *) printf '%s\n' "$ts" ;; esac
}

# ── THE REMOTE-HOLDS PROBE (#3041) ──────────────────────────────────────────────────────
# ⛔ WHY THIS EXISTS. `refs/remotes/<remote>/<branch>` is a FETCH CACHE: it records that
# `<branch>` existed AT THE LAST FETCH, and it is stale in both directions. So the survival
# allowlist (refs/heads/* only) is answering the wrong question — "is this local ref
# permanently safe from revocation?" — when the question a removal has to answer is "can
# this commit still be recovered after the checkout is gone?". When the REMOTE still points
# its own `refs/heads/<branch>` at this HEAD, `git fetch <remote> <branch>` restores it, so
# the answer is yes and the row is REMOVE-eligible.
#
# ⛔ FAIL-CLOSED, UNCHANGED. This function can only ever ADD a removal path it can PROVE.
# A remote list that cannot be read, a probe that fails or times out, an empty answer, a
# refname the remote does not advertise, or an advertised sha that is not this HEAD all leave
# the caller's verdict exactly where it was: `remote-only-ref` => PRESERVE.
#
# ⛔ THE PROBE IS ONE BOUNDED `ls-remote --heads <remote>` PER REMOTE PER PASS, not per candidate
# (#3371), and it is the one thing here that crosses a network. It USED to issue a targeted
# `ls-remote --heads <remote> refs/heads/<branch>` for every candidate: one round trip each, so the
# pass's cost grew with the number of `remote-only-ref` rows. MEASURED on cmux/cell-3, 2026-11-07,
# against tortoise's real origin (2,111 heads): 12 targeted probes = 7.54 s wall (0.63 s each),
# the remote's WHOLE head advertisement = 0.56 s. REAP_WT_GIT_TIMEOUT is 20 s, so FIFTEEN
# candidate probes that each hit the bound is the entire REAP_WT_BUDGET_SECONDS=300 budget — the tail
# then DEFERS, PRUNE_BLOCKED=1, and an armed pass reclaims nothing. ⛔ BUT A DEAD-REMOTE TIMEOUT
# CANNOT EXHAUST THE BUDGET BY ITSELF (#3371 review cycle 8, P2): `remote_is_dead` is read at
# `remote_holds_probe` BEFORE the advertisement, so the next candidate for that remote short-circuits
# with ZERO probes — a transport failure costs at most ONE extra timeout PER REMOTE, not one per row.
# The shape that really can reach 300 s is a remote that answers SLOWLY BUT SUCCESSFULLY (rc 0, no
# mark): at 0.63 s/probe that is ~200 removals, and at a 19 s probe the tail DEFERs. No cache bounds
# that one. That is "the reaper cannot
# finish a pass" reached from the cost side, with no single gate wrong. The advertisement is cached
# per pass (`remote_advertise`) and a TRANSPORT failure is still remembered (`remote_mark_dead`),
# so a dead remote costs one timeout rather than one per candidate.
#
# ⛔ AND IT IS CLASSIFICATION EVIDENCE, NOT REMOVAL EVIDENCE: the snapshot can be minutes old by
# the time a late row is removed with no backup, so `remote_holds_recheck` re-takes the targeted
# probe at the moment of the fork (one targeted probe per `remote-holds` candidate at classification,
# plus a second at the fork for one that reaches re-check #3 — never per `remote-only-ref` candidate).
#
# ⛔ THE DEAD-REMOTE CACHE IS A FILE, NOT A VARIABLE. This function is called from inside a
# COMMAND SUBSTITUTION (`refs=$(commits_survive …)`), so nothing it assigns survives the call:
# an in-process cache would be a cache that never hits while looking exactly like one.
REMOTE_DEAD_FILE=""

remote_is_dead() { # <remote> -> 0 when this pass found the remote UNUSABLE (transport failure, or a failed cache write)
    [ -n "$REMOTE_DEAD_FILE" ] && [ -s "$REMOTE_DEAD_FILE" ] || return 1
    grep -qxF -- "$1" "$REMOTE_DEAD_FILE" 2>/dev/null
}

remote_mark_dead() { # <remote>
    [ -n "$REMOTE_DEAD_FILE" ] || return 0
    remote_is_dead "$1" && return 0
    printf '%s\n' "$1" >>"$REMOTE_DEAD_FILE" 2>/dev/null || true
}

# ⛔ THE ADVERTISEMENT IS READ ONCE PER REMOTE PER PASS, NOT ONCE PER CANDIDATE (#3371).
# The probe below used to run `git ls-remote --heads <remote> refs/heads/<branch>` for EVERY
# candidate, i.e. one NETWORK round trip per `remote-only-ref` row. MEASURED on cmux/cell-3,
# 2026-11-07, against tortoise's real origin (2,111 heads): 12 targeted probes = 7.54 s wall
# (0.63 s each) inside a 90 s pass, while the remote's whole head advertisement = 0.56 s. The count
# scales with the POPULATION, which is the one thing a pass cannot bound: at the 20 s bound
# (REAP_WT_GIT_TIMEOUT) FIFTEEN candidates are the whole REAP_WT_BUDGET_SECONDS=300 budget, the
# tail then DEFERS and an armed pass reclaims nothing.
#
# ONE advertisement answers every candidate, and it is the SAME evidence — the remote's own
# `refs/heads/*` as it advertises them, taken once instead of N times — which is why the exact
# refname+sha match below is unchanged and still decides. ⛔ "Same evidence" is a claim about the
# MATCH, not about the AGE: the snapshot is CLASSIFICATION evidence and `remote_holds_recheck`
# re-proves it against the remote at the moment of the fork, because this class is removed with no
# backup and its warrant is a network fact that can change under a long pass.
#
# ⛔ FAIL-CLOSED, UNCHANGED, and the cache can only ever PRESERVE:
#   · a remote this pass already saw fail        -> `remote_is_dead` (no second timeout)
#   · an advertisement that fails or times out   -> `remote_mark_dead`, no `remote-holds` claim,
#     and the whole class PRESERVEs for rest of the pass — the pre-existing #3041 semantics (a
#     failed targeted probe marked the remote dead too), now reached through ONE larger read
#   · an advertisement that answers NOTHING      -> cached as an EMPTY advertisement; the exact
#     match finds nothing and the row keeps `remote-only-ref` (a remote with no heads is not
#     evidence this head is recoverable)
#   · an unusable/unwritable cache file          -> no advertisement, so no claim (degraded, safe)
# ⛔ THE CACHE IS A FILE, NOT A VARIABLE, for the reason `REMOTE_DEAD_FILE` records above: the probe
# runs inside a COMMAND SUBSTITUTION (`refs="$(commits_survive …)"`), so an in-process assignment
# would never survive to the next candidate and would look exactly like a cache.
REMOTE_ADV_FILE=""

remote_advertise() { # <remote> -> 0 when that remote's `refs/heads/*` snapshot is in the cache
    local remote="$1"
    [ -n "$REMOTE_ADV_FILE" ] && [ -r "$REMOTE_ADV_FILE" ] || return 1
    # One advertisement per remote per pass. The marker is matched with `-x` because a remote name
    # may be a PREFIX of another (`up` / `upstream`): an unanchored match would let `R upstream`
    # answer for `up`, i.e. one remote's snapshot would decide another remote's removal (A26g4 pins
    # both that anchor and the `$2 == r` term in the matcher). A remote name can carry no space for
    # the same reason the `A`/`R` records are space-separated: `best` is chosen as a prefix of a real
    # `refs/remotes/<remote>/<branch>` refname, and a refname component cannot contain one
    # (`check-ref-format`; note `git remote add` is what usually enforces the name, and a
    # hand-written `git config remote."a b".url` is accepted and IS listed by `git remote`).
    grep -qxF -- "R $remote" "$REMOTE_ADV_FILE" 2>/dev/null && return 0
    if ! run_bounded "$REAP_WT_GIT_TIMEOUT" "$GIT_OUT" "$GIT_BIN" -C "$REPO_CANON" \
            ls-remote --heads "$remote"; then
        # 124 = timed out, anything else = the probe failed. Either way the remote is unusable for
        # the REST of this pass — remembering that is fail-closed and saves N-1 timeouts.
        remote_mark_dead "$remote"
        return 1
    fi
    # `A <remote> <sha> <refname>` per advertised head.
    # ⛔ A FAILED WRITE MUST SUPPRESS THE REMOTE, NOT MERELY SKIP THE MARKER (#3371 review cycle 2,
    # P1). Two failure shapes, handled identically:
    #   · the MARKER write fails — without suppression the next candidate re-reads, so a pass that
    #     has run out of disk pays a WHOLE network advertisement per candidate, for ever (the retry
    #     storm, on exactly the ENOSPC box this reaper exists for);
    #   · the `A` append fails — `awk`'s append is BLOCK-BUFFERED, so a short write can seal a
    #     TRUNCATED refname behind its own newline. ⛔ AN EARLIER DRAFT OF THIS COMMENT CLAIMED THAT
    #     TRUNCATION ALWAYS FAILS THE EXACT MATCH, AND THAT IS FALSE: a truncation landing exactly on
    #     another advertised branch's name (`refs/heads/feat/x` cut to `refs/heads/feat`) DOES match
    #     `$4 == want` for a candidate whose branch IS `feat` at the SAME sha — the sha field is
    #     written before the refname, so it survives intact — and the `n == 1` guard never sees it,
    #     because the truncated line is not a duplicate of `want`. That is a FABRICATED
    #     `remote-holds`, i.e. a NO-BACKUP removal on a torn record.
    # So BOTH arms TRUNCATE THE SNAPSHOT FILE and then best-effort `remote_mark_dead`.
    # ⛔ THE TRUNCATION IS THE ACTUAL SAFETY, THE MARK-DEAD IS ONLY THE COST FIX (#3371 review cycle 3,
    # P1). `remote_mark_dead` appends to `$REMOTE_DEAD_FILE`, which sits under the SAME tmpdir: on
    # ENOSPC the one write that just failed will fail again, and it fails SILENTLY (`|| true`), so
    # `remote_is_dead` would answer 1 and the matcher would read the torn snapshot after all — a
    # closure that needs a write to succeed immediately after a write failed is not a closure. A
    # truncate needs no free space (it RELEASES blocks), so `: >file` is the one operation that still
    # works on a FULL disk. It discards EVERY remote's snapshot, not just this one; the others are
    # simply re-advertised, which is cost, never safety.
    # ⛔ STATED RESIDUAL (#3371 review cycle 4, P2): this closure holds under ENOSPC. It does NOT hold
    # under EROFS/EIO — a tmpdir remounted read-only after an I/O error fails the truncate too, and
    # then the file keeps `R <remote>` plus its torn `A` lines while `remote_mark_dead` also fails
    # silently. Closing THAT needs the reader not to depend on any write succeeding (a marker written
    # LAST carrying the count of the lines it summarises, so a torn set fails the count and PRESERVEs).
    # Do not read the paragraphs above as a proof immune to a read-only filesystem.
    # ⛔ And the retry storm is only PARTLY closed — say so, because the paragraphs above explain why
    # `remote_mark_dead` fails on exactly this box (#3371 review cycle 7, P3): on ENOSPC the
    # mark-dead write fails too, so the suppression does not bind and the truncation has just wiped
    # every remote's marker, i.e. one full advertisement per remaining candidate. The truncate holds
    # the SAFETY (nothing torn is read); the COST fix is best-effort on the one condition it was
    # written for. They are not independent, and calling them independent was the false claim.
    if ! printf 'R %s\n' "$remote" >>"$REMOTE_ADV_FILE" 2>/dev/null; then
        : >"$REMOTE_ADV_FILE" 2>/dev/null || true
        remote_mark_dead "$remote"
        return 1
    fi
    if ! awk -v r="$remote" 'NF >= 2 { printf "A %s %s %s\n", r, $1, $2 }' "$GIT_OUT" \
            >>"$REMOTE_ADV_FILE" 2>/dev/null; then
        : >"$REMOTE_ADV_FILE" 2>/dev/null || true
        remote_mark_dead "$remote"
        return 1
    fi
    return 0
}

remote_holds_probe() { # <sha> <refs/remotes/*-holder> -> "remote-holds:<remote>/<branch>" | ""
    local sha="$1" ref="$2" rest remote branch best out
    [ -n "$sha" ] || return 0
    case "$ref" in refs/remotes/*) ;; *) return 0 ;; esac
    rest="${ref#refs/remotes/}"
    # The remote is the LONGEST configured remote name that prefixes the ref, not the first path
    # segment: a remote name may itself contain a slash, and git resolves refs/remotes/<x>/… by
    # matching KNOWN remotes, so splitting at the first slash can probe the wrong remote.
    run_bounded "$REAP_WT_GIT_TIMEOUT" "$GIT_OUT" "$GIT_BIN" -C "$REPO_CANON" remote
    [ $? = 0 ] || return 0
    best=""
    while IFS= read -r remote; do
        [ -n "$remote" ] || continue
        case "$rest" in
            "$remote"/*) if [ "${#remote}" -gt "${#best}" ]; then best="$remote"; fi ;;
        esac
    done <"$GIT_OUT"
    [ -n "$best" ] || return 0
    branch="${rest#"$best"/}"
    [ -n "$branch" ] || return 0
    remote_is_dead "$best" && return 0
    # ONE advertisement per remote per pass (#3371 — see `remote_advertise`). A remote whose
    # advertisement cannot be read is NOT evidence for a removal: the caller keeps
    # `remote-only-ref` exactly as it did when a targeted probe failed.
    remote_advertise "$best" || return 0
    # EXACT MATCH, or nothing — and the reason is the TAIL, not a glob (#3058 review, P2).
    # `ls-remote <remote> <pattern>` matches the pattern against the TAIL of each refname, from the
    # start of the ref OR from a slash separator (git-ls-remote(1) <patterns>, gitglossary(7) "glob"),
    # so the pattern `refs/heads/foo` ALSO selects an advertised ref `refs/heads/x/refs/heads/foo` —
    # measured: `git ls-remote --heads origin refs/heads/foo` returns exactly that ref, and the branch
    # `refs/heads/foo` itself does not exist. That is why the advertised refname is compared
    # LITERALLY, in full, exactly once. ⛔ A refname can never carry a glob metacharacter to widen the
    # match with (check-ref-format rule 5 forbids `?`, `*`, `[` and `\\`), so the widening this guards
    # is the SLASH-TAIL one — do not "simplify" the literal compare away after checking the impossible
    # premise. Its sha must also be this HEAD: a remote branch pointing somewhere else is the
    # STALE-CACHE case — the local tracking ref lied — and it PRESERVES.
    # The match is over the CACHED advertisement, and it is the same literal refname+sha compare:
    # `ls-remote --heads` prints `<sha>\t<refname>`, which the cache stores as `A <remote> <sha>
    # <refname>`. The `n == 1` clause keeps the SLASH-TAIL guard above intact: a snapshot that
    # carries the wanted refname twice (it cannot, but the guard is what the widening was about)
    # still answers nothing rather than picking one.
    out="$(awk -v r="$best" -v want="refs/heads/$branch" -v sha="$sha" '
        $1 == "A" && $2 == r && $4 == want { n++; if ($3 == sha) hit = 1 }
        END { if (n == 1 && hit == 1) print "yes" }' "$REMOTE_ADV_FILE" 2>/dev/null)"
    [ "$out" = "yes" ] || return 0
    printf 'remote-holds:%s/%s\n' "$best" "$branch"
}

# remote_holds_recheck <path> <sha> <reason> -> 0 to proceed with the removal, 2 to PRESERVE.
#
# ⛔ THE SNAPSHOT IS CLASSIFICATION EVIDENCE, NEVER REMOVAL EVIDENCE (#3371 review, P1).
# `remote_advertise` takes each remote's advertisement ONCE per pass and every candidate is answered
# from it, so a row classified late in a pass reads a snapshot that can be minutes old. That is fine
# for a CLASSIFICATION (the row only becomes a candidate), and it is not fine for the act: this class
# is removed with NO backup (`_need_bk` covers only abandoned-wip/interrupted-add), and its whole
# warrant is "the remote still advertises this head, so `git fetch <remote> <branch>` restores it".
# A branch auto-deleted by the remote on merge — the ordinary squash-merge+auto-delete — between the
# snapshot and the fork makes that sentence false at the instant it is printed, and the commit then
# dies on the next `fetch --prune`. So the removal path re-takes the SAME evidence the pre-#3371 code
# took per candidate: one targeted `ls-remote --heads <remote> refs/heads/<branch>`, exact refname +
# exactly this sha. ⛔ The cost is ONE targeted probe per `remote-holds` CANDIDATE at classification,
# plus a SECOND at the fork for a candidate that reaches re-check #3 — so a removal pays two, and a
# preserve at `clean_gate` #1/#2, gate (b), the evidence ladder or re-check #0's `holder_recheck` pays
# ONE, while a preserve AT THE FORK (by `remote_holds_recheck` or `holder_recheck` #3) has already paid
# two. The `remote-only-ref` half of the population became free; the `remote-holds` half did not. The
# per-remote advertisement is still once per pass.
# FAIL-CLOSED: an unreadable remote list, a failed/timed-out probe, an unadvertised refname or a
# different sha all return 2, and 2 is the file's existing "preserved, nothing removed" arm — never
# an exit 4. (The branch is re-derived from the reason token rather than passed in because the probe
# that minted it ran inside a command substitution, so its globals never reach this point.)
remote_holds_recheck() { # <path> <sha> <reason> [phase] -> 0 to proceed, 2 to PRESERVE
    local path="$1" sha="$2" why="$3" phase="${4:-at the fork}" rest remote branch best out rc
    case "$why" in remote-holds:*) ;; *) return 0 ;; esac
    [ -n "$sha" ] || return 2
    rest="${why#remote-holds:}"
    # The remote is the LONGEST configured name that prefixes the token, exactly as the probe
    # resolved it (a remote name may itself contain a slash).
    run_bounded "$REAP_WT_GIT_TIMEOUT" "$GIT_OUT" "$GIT_BIN" -C "$REPO_CANON" remote || return 2
    best=""
    while IFS= read -r remote; do
        [ -n "$remote" ] || continue
        case "$rest" in
            "$remote"/*) if [ "${#remote}" -gt "${#best}" ]; then best="$remote"; fi ;;
        esac
    done <"$GIT_OUT"
    [ -n "$best" ] || return 2
    branch="${rest#"$best"/}"
    [ -n "$branch" ] || return 2
    run_bounded "$REAP_WT_GIT_TIMEOUT" "$GIT_OUT" "$GIT_BIN" -C "$REPO_CANON" \
        ls-remote --heads "$best" "refs/heads/$branch"; rc=$?
    # ⛔ A TRANSPORT FAILURE IS REMEMBERED, exactly as the classification probe remembers it (#3371
    # review cycle 2, P2). A remote that dies mid-pass then costs at most ONE extra
    # REAP_WT_GIT_TIMEOUT: `remote_is_dead` is read at `remote_holds_probe` BEFORE the advertisement, so
    # every later candidate for that remote short-circuits with ZERO probes. ⛔ An earlier version of
    # this comment claimed "seven or eight such removals are the whole budget" — that is UNREACHABLE,
    # because the first timeout marks the remote and the second row never probes at all. What this arm
    # actually buys is bounding a dead remote to one timeout per pass (the pre-#3371 shape, which paid
    # it per candidate). ⛔ `rc` IS CAPTURED ON THE LINE AFTER THE CALL (#3371 review cycle 4, P3):
    # the invariant "only a non-zero rc marks it dead" is exactly what a future edit in between would
    # break silently. ⛔ ONLY a non-zero rc marks it dead: a branch DELETED on the remote answers rc 0
    # with an empty advertisement, which is a legitimate "not advertised" => preserve, never "dead".
    if [ "$rc" != 0 ]; then
        remote_mark_dead "$best"
        return 2
    fi
    out="$(awk -v want="refs/heads/$branch" -v sha="$sha" '
        NF >= 2 && $2 == want { n++; if ($1 == sha) hit = 1 }
        END { if (n == 1 && hit == 1) print "yes" }' "$GIT_OUT" 2>/dev/null)"
    [ "$out" = "yes" ] || return 2
    # ⛔ THE AUDIT LINE NAMES THE PHASE (#3371 review cycle 3, P2). For a no-backup removal the log IS
    # the proof, and this function is called up to twice per row; a single message meaning "proved"
    # would let a reader take the classify-time read as the decisive one.
    log "REMOVE-RECHECK $path remote-holds re-proved $phase: $best refs/heads/$branch=$sha"
    return 0
}

# commits_survive <sha> <branch> [probe] -> prints the survival mechanism, or "" when
# deleting the checkout could orphan the commit. This is the REACHABLE gate and
# it is applied to EVERY removal path, including the vanished-directory one:
# the admin record's HEAD is itself the last ref holding a detached commit, so
# pruning it can orphan that commit (verified).
#
# [probe] enables the #3041 remote-holds probe, and ONLY the present-directory caller asks for
# it: it is called after the dirty / live-cwd / live-process gates have already passed, so those
# keep absolute precedence, and a gone-directory record keeps today's answer because pruning it
# reclaims no disk — there is nothing to buy by relaxing its preserve rule.
commits_survive() {
    local sha="$1" branch="$2" probe="${3:-0}" holds="" merged=0 containing="" revocable="" rc=0
    if [ -n "$sha" ]; then
        # The RESOLVED main first, the local ref chain second (see is_ancestor_of_main). ANY outcome
        # other than 0 (1 = not an ancestor, 124 = timeout, 128 = unknown object) leaves merged=0 and
        # the arms below decide. Nothing here can turn an unverifiable merge into a removal on its own.
        if is_ancestor_of_main "$sha"; then merged=1; fi
    fi
    if [ "$merged" = 1 ]; then printf 'merged\n'; return 0; fi


    if [ "$branch" != "-" ]; then
        # A named branch is a survival mechanism ONLY when the ref RESOLVES.
        # `git worktree list --porcelain` keeps emitting `branch refs/heads/X`
        # after X is force-deleted (with HEAD 0000…0), so the label is not proof
        # — trusting it reports a survival mechanism that does not exist.
        run_bounded "$REAP_WT_GIT_TIMEOUT" "$GIT_OUT" \
            "$GIT_BIN" -C "$REPO_CANON" rev-parse --verify -q "$branch"
        rc=$?
        if [ "$rc" = 0 ]; then
            printf 'branch-retained:%s\n' "${branch#refs/heads/}"
            return 0
        fi
        # 124 = could not verify => preserve. Otherwise the ref is GONE, so the
        # label lied and the commit must be held by some OTHER ref (below) or it
        # is orphaned.
        [ "$rc" = 124 ] && { printf ''; return 0; }
    fi

    # Detached HEAD — or a named branch whose ref no longer resolves.
    #
    # SURVIVAL MUST NOT BE REVOCABLE (F3 / #1104, re-opened for tags by review).
    # The first fix blacklisted refs/remotes/*, because `git fetch --prune`
    # drops a remote-tracking ref once the remote branch is gone — routinely,
    # e.g. after a squash-merge with branch auto-delete. A blacklist cannot be
    # completed: `git fetch --prune --prune-tags` (or fetch.pruneTags=true)
    # deletes a LOCAL-ONLY tag too, `git stash drop`/`clear` revokes
    # refs/stash, and `git bisect reset` revokes refs/bisect/*. Any of those
    # leaves the commit on no ref, i.e. gc-eligible, with no record left.
    # So the test is an ALLOWLIST, not a blacklist: only refs/heads/* — which
    # `fetch` never writes and only an explicit `git branch -D` removes, a
    # command this script never calls — counts as a survival mechanism.
    #
    # The merged arm ABOVE is deliberately untouched, and that is why this is
    # not a rejection of remote refs: it is ancestor-based and MAIN_REF is
    # normally refs/remotes/origin/main, so `main` still fast-paths to
    # `refs=merged` (pinned by A20c). The allowlist applies only to the
    # containment fallback for a detached HEAD that is NOT on main.
    #
    # A holder outside refs/heads/* prints a `<reason>:<refname>` marker, which
    # classify_one turns into PRESERVE with the revocable ref NAMED so the
    # operator can judge it (`remote-only-ref` for refs/remotes/*, the common
    # case; `revocable-ref` otherwise).
    #
    # One bounded probe, then partition by prefix; the 64-ref output bound
    # cannot cause a removal a larger bound would not: if the sample is all
    # revocable refs and a refs/heads/* holder sat beyond it, the outcome is
    # PRESERVE. The bound errs toward preservation. (Walk cost is unchanged —
    # git does not short-circuit the containment walk for --count=1 either.)
    run_bounded "$REAP_WT_GIT_TIMEOUT" "$GIT_OUT" "$GIT_BIN" -C "$REPO_CANON" \
        for-each-ref --contains="$sha" --count=64 --format='%(refname)'
    # A failure here (incl. 129 for a zero/unknown sha) is "cannot establish",
    # which is a PRESERVE, never a pass.
    [ $? = 0 ] || { printf ''; return 0; }
    while IFS= read -r containing; do
        [ -n "$containing" ] || continue
        case "$containing" in
            refs/heads/*) printf 'reachable-from:%s\n' "$containing"; return 0 ;;
            *) [ -n "$revocable" ] || revocable="$containing" ;;
        esac
    done <"$GIT_OUT"
    if [ -n "$revocable" ]; then
        case "$revocable" in
            refs/remotes/*)
                # The remote-tracking ref is a CACHE; the REMOTE is the evidence (#3041). Only a
                # present-directory caller probes (`$probe`), and anything short of an exact
                # refname+sha answer leaves the pre-#3041 verdict untouched.
                if [ "$probe" = 1 ]; then
                    holds="$(remote_holds_probe "$sha" "$revocable")"
                    if [ -n "$holds" ]; then printf '%s\n' "$holds"; return 0; fi
                fi
                printf 'remote-only-ref:%s\n' "$revocable" ;;
            *)              printf 'revocable-ref:%s\n' "$revocable" ;;
        esac
        return 0
    fi
    printf ''
    return 0
}

# ── lane residue: the claim registry, and the helpers the classes rest on (#2033) ──
# Why the claim registry is consulted at all: a worktree created by a dispatch SECONDS ago is
# clean, 0 commits ahead of main and its branch is lane-owned — i.e. it is indistinguishable from
# a ghost by every datum this script had. What distinguishes it is that the issue is CLAIMED.
# Without this veto the new ghost class would reap a live dispatch's worktree out from under it
# (and, with the branch half, delete the branch the lane is about to push). The registry is the
# fleet's existing cross-box truth (`claims.sh`), read here — never written.
CLAIMS_STATE=unknown   # ok | na | unavailable (na = origin cannot carry claims)
CLAIM_MAP=""           # "<issue>\t<live|expired>" lines, built once per pass

# lane_issue_of <branch-ref> -> the issue number the branch names, or ""
# The harness names a lane branch `feat/<issue>-tm`; other fleet branches carry the issue after a
# `/` too (`fix/1234-…`). Digits only, and "" when there are none — a branch with no issue number
# is not a lane branch and is never claim-gated.
lane_issue_of() {
    local ref="$1" tail
    case "$ref" in refs/heads/*) : ;; *) return 0 ;; esac
    tail="${ref##*/}"
    case "$tail" in
        [0-9]*) printf '%s\n' "$tail" | sed -n 's/^\([0-9][0-9]*\).*/\1/p' ;;
        *) printf '' ;;
    esac
}

is_lane_branch() { # <branch-ref> -> 0 when the harness itself created this branch name
    case "$1" in refs/heads/*) : ;; *) return 1 ;; esac
    grep -Eq -- "$REAP_WT_LANE_BRANCH_RE" <<<"$1"
}

# stalled_tok <class> <issue> <age-with-unit|?> <floor-with-unit> <why> — the STALLED LIST's token (#2179).
# ⛔ IT RIDES ON THE ROW'S DETAIL FIELD, not on a shell global, and that is forced by the caller's
# shape: `classify_one` runs inside `crumb="$(classify_one …)"`, i.e. a COMMAND SUBSTITUTION, so every
# variable it sets dies with that subshell. A token in the row is the only channel that survives, and
# it is the same channel the parent already reads for `refs=remote-holds:`. `<floor>` is the class
# floor the record is PAST — every caller applies that floor before emitting (review round 2,
# PR #3881: a floor quoted for a record that cannot be dated states a bound that was never applied).
# ⛔ `<age>` ARRIVES ALREADY SUFFIXED (`26h`, `5430s`) BECAUSE THE UNIT IS THE CLASS'S floor unit
# (review round 7, PR #3881): an age printed in hours cannot be compared with a sub-hour floor, and
# rounding that floor UP to an hour would hide the fact that the record is past it. A caller whose
# floor is in hours passes `"${_st_age}h"`; the interrupted-add arm passes its own seconds, which it
# already has (`init_age`) and its floor is stated in.
# age_h_ceil <now> <ts> — whole hours PAST-ROUNDED. ⛔ EVERY stalled row whose floor is in HOURS uses
# it, because the floor tests in `classify_one` compare SECONDS while the row prints HOURS: truncated, a
# record 24h30m old
# printed `age=24h floor=24h` — indistinguishable from a record AT its floor, which is NOT listed, so
# the row could not show the one thing it exists to state (that it is PAST the floor). Review rounds
# 3 and 4 (#3881) each found an emitter still truncating; one helper is what stops a fourth site
# being written by hand.
age_h_ceil() { local d=$(( $1 - $2 )); [ "$d" -gt 0 ] || d=0; printf '%s\n' "$(( (d + 3599) / 3600 ))"; }

stalled_tok() {
    # ⛔ AN EMPTY ISSUE PRINTS `?`, NEVER A BARE `#` (review, PR #3881): `issue=#` is a field an
    # operator cannot read and a test cannot match. ⛔ ALL FIVE EMITTERS ARE LANE-GATED, BUT THAT DOES
    # NOT MAKE AN ISSUE GUARANTEED: `is_lane_branch` is a REGEX MEMBERSHIP test over
    # `REAP_WT_LANE_BRANCH_RE` while the issue is LEADING DIGITS in the branch tail (`lane_issue_of`),
    # and the two coincide only at the DEFAULT pattern (`feat/<N>-tm`). A fork that overrides the
    # pattern (`:816`, "overridable so a fork that names its lanes differently is a config change") to
    # something like `^refs/heads/lane/` gets `issue=?` on a genuine lane row — honestly so: the record
    # IS residue, the issue just cannot be named. The legend says that out loud. (An earlier revision
    # of this comment claimed an empty issue could "only mean the branch parser was handed something
    # else"; the override makes that false — review round 10, PR #3881.) The interrupted-add arm was
    # ALSO the one emitter missing the lane gate entirely until round 9; if a sixth is added, it needs
    # the gate too.
    local iss="${2:-}"
    [ -n "$iss" ] && iss="#$iss" || iss="?"
    printf 'stalled=1 class=%s issue=%s age=%s floor=%s why=%s' \
        "$1" "$iss" "${3:-?}" "$4" "$5"
}

# claims_load — ONE bounded fetch of the registry into this pass's own namespace.
# The destination is `refs/pireap-claims/*`, never `refs/claims/*`: a fetch INTO the registry's
# namespace would look like an acquisition to every reader on every box. `--prune` is scoped to
# that destination pattern, so the only refs it can drop are ones this pass created.
claims_load() {
    local out rc ref issue lease now
    CLAIM_MAP="$(mktemp "${TMPDIR:-/tmp}/pi-reap-claims.XXXXXX")" || { CLAIMS_STATE="unavailable"; return 1; }
    out="$(mktemp "${TMPDIR:-/tmp}/pi-reap-claims-out.XXXXXX")" || { CLAIMS_STATE="unavailable"; return 1; }
    # NO ORIGIN IS *NOT* AN UNREADABLE REGISTRY. `git remote get-url origin` exits 2 when the remote
    # does not exist, and that is a decidable answer: claims live in the TARGET repo's origin, so a
    # repo without one cannot have a registry — every issue is genuinely unclaimed (`na`). Anything
    # else (a probe failure, a timeout) means the gate cannot be evaluated, which is `unavailable`
    # and makes the lane-residue classes abstain — the same fail-closed split the open-PR gate uses,
    # and for the same reason: reading an empty answer as "nobody holds it" is how a live dispatch
    # loses its worktree.
    run_bounded "$REAP_WT_GIT_TIMEOUT" "$out" "$GIT_BIN" -C "$REPO_CANON" remote get-url origin
    case "$?" in
        0) : ;;
        2) CLAIMS_STATE="na"; log "CLAIMS n/a (no origin remote) — no issue can be claimed here"; rm -f "$out"; return 0 ;;
        *) CLAIMS_STATE="unavailable"; log "CLAIMS unavailable (origin probe failed)"; rm -f "$out"; return 1 ;;
    esac
    run_bounded "$REAP_WT_GIT_TIMEOUT" "$out" \
        "$GIT_BIN" -C "$REPO_CANON" fetch -q --no-tags --no-write-fetch-head --prune origin \
        "+${REAP_WT_CLAIM_NS}/issue-*:${REAP_WT_CLAIM_TMP_NS}/issue-*"
    rc=$?
    if [ "$rc" != 0 ]; then
        CLAIMS_STATE="unavailable"
        log "CLAIMS unavailable (fetch rc=$rc) — lane-residue reaping abstains this pass"
        rm -f "$out"
        return 1
    fi
    run_bounded "$REAP_WT_GIT_TIMEOUT" "$out" \
        "$GIT_BIN" -C "$REPO_CANON" for-each-ref --format='%(refname)' "$REAP_WT_CLAIM_TMP_NS"
    if [ $? != 0 ]; then
        CLAIMS_STATE="unavailable"; log "CLAIMS unavailable (for-each-ref failed)"; rm -f "$out"; return 1
    fi
    now="$(now_epoch)"
    # ⛔ THE LIST IS READ INTO MEMORY BEFORE THE LOOP, and that is a correctness requirement, not
    # tidiness: the lease read below runs `run_bounded`, which TRUNCATES its output file — and `$out`
    # is the very file this loop would otherwise be reading. Measured on a two-claim fixture: the
    # loop ended after the first ref, the second claim was invisible, and a lane-owned branch with a
    # LIVE claim would have been classified `claim=absent`. Bounded at 500 refs (a registry larger
    # than that is a defect of its own; the extras are simply not consulted, which preserves).
    CLAIM_LIST="$(head -500 "$out" 2>/dev/null)"
    while IFS= read -r ref; do
        [ -n "$ref" ] || continue
        issue="${ref##*issue-}"
        case "$issue" in ''|*[!0-9]*) continue ;; esac
        if ! run_bounded "$REAP_WT_GIT_TIMEOUT" "$out" \
            "$GIT_BIN" -C "$REPO_CANON" log -1 --format=%B "$ref"; then
            # A claim whose lease cannot be READ is LIVE (claims.sh's own polarity, below).
            printf '%s\tlive\n' "$issue" >>"$CLAIM_MAP"
            continue
        fi
        lease="$(sed -n 's/.*lease_until=\([0-9]*\).*/\1/p' "$out" | head -1)"
        # POLARITY — claims.sh's `_lease_is_live`, copied deliberately rather than re-derived: an
        # absent, zero, non-numeric or 19+-digit lease is LIVE (never free). A second derivation of
        # this is how a live claim gets stolen; see that function's comment for the 2**63 incident.
        case "${lease:-}" in
            ''|0|*[!0-9]*) printf '%s\tlive\n' "$issue" >>"$CLAIM_MAP"; continue ;;
        esac
        if [ "${#lease}" -gt 18 ]; then printf '%s\tlive\n' "$issue" >>"$CLAIM_MAP"; continue; fi
        if [ "$now" -le "$lease" ]; then
            printf '%s\tlive\n' "$issue" >>"$CLAIM_MAP"
        else
            printf '%s\texpired\n' "$issue" >>"$CLAIM_MAP"
        fi
    done <<EOF
$CLAIM_LIST
EOF
    rm -f "$out"
    CLAIMS_STATE="ok"
    return 0
}

claim_verdict() { # <issue> -> live | expired | absent | unknown
    local issue="$1" v
    case "${issue:-}" in ''|*[!0-9]*) printf 'absent\n'; return 0 ;; esac
    case "$CLAIMS_STATE" in
        ok) ;;
        na) printf 'absent\n'; return 0 ;;
        *) printf 'unknown\n'; return 0 ;;
    esac
    v="$(awk -F'\t' -v i="$issue" '$1 == i { print $2; exit }' "$CLAIM_MAP" 2>/dev/null)"
    printf '%s\n' "${v:-absent}"
}

# init_lock_age <path> [timeout] -> the age in seconds of a lock whose reason is `initializing`, else ""
# git writes `<admin>/worktrees/<name>/locked` = `initializing` for the DURATION of `worktree add`
# and removes it when the checkout completes. A surviving one is therefore positive evidence the
# add never returned — the only datum that separates a partial materialisation (which cannot hold
# work) from a checkout an operator locked on purpose. Measured on the residue: three interrupted
# adds, all `locked` + `initializing`, all with a partial tree.
init_lock_age() {
    local path="$1" gd f reason mtime
    run_bounded "${2:-$REAP_WT_GIT_TIMEOUT}" "$GIT_OUT" \
        "$GIT_BIN" -C "$path" rev-parse --path-format=absolute --git-dir || return 0
    gd="$(head -1 "$GIT_OUT" 2>/dev/null)"
    [ -n "$gd" ] || return 0
    f="$gd/locked"
    [ -f "$f" ] || return 0
    reason="$(cat "$f" 2>/dev/null)" || return 0
    [ "$reason" = "initializing" ] || return 0
    # ⛔ GNU `stat -c %Y` FIRST, THEN BSD `stat -f %m` — NEVER the reverse (agent-infra#2102 review §1;
    # the same ladder wt-lifecycle.sh and orch-loop.sh carry). GNU coreutils reads `-f` as
    # "filesystem status" and `%m` as a second FILENAME: it prints a whole filesystem block to stdout
    # AND exits 1, so the `||` branch runs but its output is APPENDED to the same command
    # substitution — `$mtime` became "<filesystem block>\n<epoch>" and the numeric guard below then
    # rejected it on EVERY input. Consequence on GNU/Linux (ubuntu CI, the cloud cells): this function
    # returned "" always, so classify_one's locked arm always fell through to `preserve
    # worktree-locked` and the `interrupted-add` class — its knob and its registry row — was DEAD
    # CODE. Measured on GNU coreutils 9.4: `stat -f %m f` prints the block, rc=1, and the combined
    # substitution yields a non-numeric blob. Fail-closed (nothing destroyed), but inert.
    mtime="$(stat -c %Y "$f" 2>/dev/null || true)"
    case "$mtime" in ''|*[!0-9]*) mtime="" ;; esac
    if [ -z "$mtime" ]; then
        mtime="$(/usr/bin/stat -f %m "$f" 2>/dev/null || true)"
        case "$mtime" in ''|*[!0-9]*) mtime="" ;; esac
    fi
    [ -n "$mtime" ] || return 0
    local now; now="$(now_epoch)"
    [ "$now" -gt "$mtime" ] || return 0
    printf '%s\n' "$((now - mtime))"
}

# Use the same exclusions during capture and revalidation. Sets the caller's nu.
backup_file_list() {
    local path="$1" out="$2" listf="$3" limit="$4" entry rc
    # Untracked files — the half a patch cannot carry. Declared-ephemeral ROOT entries are excluded
    # (they are reproducible from the manifests, and tarring a `.venv` is how a backup becomes 2 GB of
    # noise).
    #
    # ⛔ AND IGNORED, NON-REGENERABLE DATA IS TAKEN TOO (agent-infra#2102 review §2). `--exclude-standard`
    # MEANS "apply the ignore rules", so the previous call captured untracked-AND-NOT-IGNORED files
    # only, and `git diff` cannot carry an untracked file at all — the comment that stood here
    # ("everything else is taken, including ignored-but-not-ephemeral data") claimed the exact opposite
    # of what the command does. The reachable cost was not cosmetic: `clean_gate` returns `dirty` as
    # soon as ANY tracked/untracked entry exists and DISCARDS its ignored list in that case, so a lane
    # worktree holding one modified tracked file plus a gitignored `.env` classified `dirty` →
    # `remove abandoned-wip backup=required` → the backup verified on the diff → `worktree remove
    # --force` (remove_one_forced) deleted the `.env`. The pass logged `BACKUP ok` over a destroyed
    # file, on the one path whose stated purpose is "the ONLY way uncommitted work is ever destroyed".
    # `--directory` keeps the enumeration BOUNDED and is what makes the filter correct: an ignored
    # `.venv/` or `node_modules/` collapses to ONE entry, which `is_regenerable_ignored` then drops,
    # instead of listing every file inside it (whose basename would not be recognised as regenerable).
    run_bounded "$limit" "$out" "$GIT_BIN" -C "$path" \
        ls-files -z --others --exclude-standard
    rc=$?
    if [ "$rc" != 0 ]; then log "BACKUP-FAIL $path ls-files rc=$rc"; return 1; fi
    : >"$listf" || return 1
    nu=0
    while IFS= read -r -d '' entry; do
        [ -n "$entry" ] || continue
        case "${entry%/}" in
            */*) : ;;                    # nested: always taken
            *) is_ephemeral_name "${entry%/}" && continue ;;
        esac
        printf '%s\0' "$entry" >>"$listf" || return 1
        nu=$((nu + 1))
    done <"$out" || return 1
    # The ignored half. An entry whose basename is a declared-regenerable artifact is skipped; anything
    # else (a `.env`, an ignored `data/`, a `*.pem`) is operator data and MUST be captured, because the
    # forced removal that follows this verified backup deletes the whole checkout.
    run_bounded "$limit" "$out" "$GIT_BIN" -C "$path" \
        ls-files -z --others --ignored --exclude-standard --directory
    rc=$?
    if [ "$rc" != 0 ]; then log "BACKUP-FAIL $path ls-files --ignored rc=$rc"; return 1; fi
    while IFS= read -r -d '' entry; do
        [ -n "$entry" ] || continue
        is_regenerable_ignored "$entry" && continue
        printf '%s\0' "$entry" >>"$listf" || return 1
        nu=$((nu + 1))
    done <"$out"
}

# A normal diff can omit local edits under assume-unchanged or skip-worktree.
backup_index_visible() {
    local path="$1" out="$2" limit="$3"
    run_bounded "$limit" "$out" "$GIT_BIN" -C "$path" ls-files -v -z || return 1
    tb_timeout "$limit" "$PYTHON_BIN" -I -c '
import sys
with open(sys.argv[1], "rb") as f:
    records = f.read().split(b"\0")
if records.pop() or any(not row.startswith(b"H ") for row in records):
    sys.exit(1)
' "$out" 2>/dev/null
}

# Rebuild the payload after the holder census. Compare the tar stream without
# gzip headers or a second archive on disk. Bound each read to keep the census fresh.
backup_matches() {
    local path="$1" prefix="$2" out="$3" listf="$4" nu
    backup_file_list "$path" "$out" "$listf" 1 || return 1
    if [ "$nu" -gt 0 ]; then
        [ -s "$prefix.untracked.tar.gz" ] || return 1
        # The portable watchdog disconnects stdin, so run both ends under one bound.
        tb_timeout 1 "$PYTHON_BIN" -c '
import gzip, subprocess, sys
with gzip.open(sys.argv[1], "rb") as saved, subprocess.Popen(sys.argv[2:], stdout=subprocess.PIPE) as tar:
    while True:
        chunk = tar.stdout.read(65536)
        if chunk != saved.read(65536):
            sys.exit(1)
        if not chunk:
            break
    sys.exit(tar.wait())
' "$prefix.untracked.tar.gz" "${TAR_BIN:-tar}" -cf - -C "$path" --null -T "$listf" 2>/dev/null || return 1
    elif [ -e "$prefix.untracked.tar.gz" ]; then
        return 1
    fi
    run_bounded 1 "$out" "$GIT_BIN" -C "$path" ls-files --unmerged -z || return 1
    [ ! -s "$out" ] || return 1
    backup_index_visible "$path" "$out" 1 || return 1
    run_bounded 1 "$out" "$GIT_BIN" -C "$path" diff --cached --binary --no-ext-diff --no-textconv "$MAIN_REF" -- &&
        tb_timeout 1 cmp -s "$out" "$prefix.index.patch" &&
        run_bounded 1 "$out" "$GIT_BIN" -C "$path" diff --binary --no-ext-diff --no-textconv "$MAIN_REF" -- &&
        tb_timeout 1 cmp -s "$out" "$prefix.patch"
}

backup_recheck() (
    local scratch
    scratch="$(mktemp -d "${TMPDIR:-/tmp}/pi-reap-verify.XXXXXX")" || return 1
    trap 'rm -f "$scratch/out" "$scratch/list"; rmdir "$scratch"' EXIT
    backup_matches "$1" "$2" "$scratch/out" "$scratch/list"
)

# backup_before_removal <path> <branch> <sha> <reason> — the ONLY way uncommitted work is ever destroyed.
# Writes into $REAP_WT_BACKUP_DIR/<UTC date>/<unique directory>/:
#   <slug>.patch          `git diff <MAIN_REF>` — the working tree (staged AND unstaged) vs main, so
#                         a lane that never committed is fully captured. `format-patch` is also
#                         written when commits are ahead, but for the 0-ahead residue class it is
#                         EMPTY BY CONSTRUCTION — that is why the diff is the substantive half and
#                         why "the patch is non-empty" is asserted against the diff, not the format.
#   <slug>.index.patch    staged content can differ from both the worktree and main.
#   <slug>.untracked.tar.gz  untracked and non-regenerable ignored files.
#   <slug>.manifest       what was captured, from which sha, why — the operator's index.
# Returns 0 only when the capture VERIFIES; anything else is 1 and the caller must not remove.
backup_before_removal() { # <path> <branch> <sha> <reason>
    local path="$1" br="$2" sha="$3" why="$4" slug day dir out patch tarf listf ahead nt nu n_ent rc
    slug="$(printf '%s' "${br#refs/heads/}" | tr '/' '_')"
    day="$("$DATE_BIN" -u +%Y-%m-%d 2>/dev/null)" || day="undated"
    dir="$REAP_WT_BACKUP_DIR/$day"
    mkdir -p "$dir" || { log "BACKUP-FAIL $path cannot create $dir"; return 1; }
    # Allocate the entire set atomically. One branch's .index.patch can be another's .patch.
    dir="$(mktemp -d "$dir/$slug.XXXXXX")" || return 1
    # Pin the new directory until stampable_backup returns, even if its name is reused.
    exec 7<"$dir" || return 1
    _bk="$dir/$slug"
    patch="$dir/$slug.patch"
    tarf="$dir/$slug.untracked.tar.gz"
    listf="$(mktemp "${TMPDIR:-/tmp}/pi-reap-bk-list.XXXXXX")" || return 1
    out="$(mktemp "${TMPDIR:-/tmp}/pi-reap-bk.XXXXXX")" || { rm -f "$listf"; return 1; }

    # How many commits does the branch hold that main does not? (For the residue class: none.)
    ahead=""
    if [ -n "$MAIN_REF" ]; then
        run_bounded "$REAP_WT_GIT_TIMEOUT" "$out" "$GIT_BIN" -C "$REPO_CANON" \
            rev-list --count "$MAIN_REF..$br" && ahead="$(head -1 "$out")"
    fi
    case "${ahead:-}" in ''|*[!0-9]*) ahead="?" ;; esac
    if [ "$ahead" != 0 ] && [ "$ahead" != "?" ]; then
        run_bounded "$REAP_WT_GIT_TIMEOUT" "$out" "$GIT_BIN" -C "$path" \
            format-patch "$MAIN_REF" --stdout
        if [ $? = 0 ]; then cp "$out" "$dir/$slug.commits.patch" 2>/dev/null || true; fi
    fi

    # The working tree, tracked changes only.
    # `git diff` (no `--stdout` — that is a `format-patch` option; passing it here makes git exit 129
    # and, measured, turned every backup into BACKUP-FAIL, i.e. nothing was ever reaped).
    run_bounded "$REAP_WT_REMOVE_TIMEOUT" "$out" "$GIT_BIN" -C "$path" diff --binary --no-ext-diff --no-textconv "$MAIN_REF" --
    rc=$?
    if [ "$rc" != 0 ]; then log "BACKUP-FAIL $path git diff rc=$rc"; rm -f "$out" "$listf"; return 1; fi
    cp "$out" "$patch" || { rm -f "$out" "$listf"; return 1; }

    # A cached diff cannot reconstruct the individual stages of a conflict.
    if ! run_bounded "$REAP_WT_REMOVE_TIMEOUT" "$out" "$GIT_BIN" -C "$path" ls-files --unmerged -z || [ -s "$out" ]; then
        log "BACKUP-FAIL $path unmerged index entries cannot be backed up"
        rm -f "$out" "$listf"; return 1
    fi
    if ! backup_index_visible "$path" "$out" "$REAP_WT_REMOVE_TIMEOUT"; then
        log "BACKUP-FAIL $path concealed index entries cannot be backed up"
        rm -f "$out" "$listf"; return 1
    fi
    if ! run_bounded "$REAP_WT_REMOVE_TIMEOUT" "$dir/$slug.index.patch" "$GIT_BIN" -C "$path" \
            diff --cached --binary --no-ext-diff --no-textconv "$MAIN_REF" --; then
        log "BACKUP-FAIL $path cannot capture index"
        rm -f "$out" "$listf"; return 1
    fi

    if ! backup_file_list "$path" "$out" "$listf" "$REAP_WT_REMOVE_TIMEOUT"; then
        rm -f "$out" "$listf"; return 1
    fi
    if [ "$nu" -gt 0 ]; then
        if ! command -v "${TAR_BIN:-tar}" >/dev/null 2>&1; then
            log "BACKUP-FAIL $path ${nu} untracked/ignored file(s) and no tar to capture them"
            rm -f "$out" "$listf"; return 1
        fi
        run_bounded "$REAP_WT_REMOVE_TIMEOUT" "$out" "${TAR_BIN:-tar}" -czf "$tarf" -C "$path" --null -T "$listf"
        rc=$?
        if [ "$rc" != 0 ]; then log "BACKUP-FAIL $path tar rc=$rc"; rm -f "$out" "$listf"; return 1; fi
    fi

    # ── VERIFICATION. Nothing is removed unless every component that SHOULD have content has it. ──
    # Tracked changes need a worktree or index patch, including staged-only edits.
    nt=0
    run_bounded "$REAP_WT_STATUS_TIMEOUT" "$out" "$GIT_BIN" -C "$path" status --porcelain --untracked-files=no
    if [ $? != 0 ]; then
        log "BACKUP-UNVERIFIED $path tracked status unavailable"
        rm -f "$out" "$listf"; return 1
    fi
    nt="$(awk 'END { print NR }' "$out")" || { rm -f "$out" "$listf"; return 1; }
    if [ "$nt" -gt 0 ] && [ ! -s "$patch" ] && [ ! -s "$dir/$slug.index.patch" ]; then
        log "BACKUP-UNVERIFIED $path $nt tracked change(s) but the patch is EMPTY"
        rm -f "$out" "$listf"; return 1
    fi
    if [ "$nu" -gt 0 ]; then
        if [ ! -s "$tarf" ]; then
            log "BACKUP-UNVERIFIED $path $nu untracked/ignored entry(ies) but the tarball is empty"
            rm -f "$out" "$listf"; return 1
        fi
        if ! run_bounded "$REAP_WT_REMOVE_TIMEOUT" "$out" "${TAR_BIN:-tar}" -tzf "$tarf"; then
            log "BACKUP-UNVERIFIED $path the tarball does not list"
            rm -f "$out" "$listf"; return 1
        fi
        n_ent="$(grep -c . "$out" 2>/dev/null || true)"
        case "${n_ent:-}" in ''|*[!0-9]*) n_ent=0 ;; esac
        if [ "$n_ent" -lt "$nu" ]; then
            log "BACKUP-UNVERIFIED $path tarball lists $n_ent entries for $nu untracked/ignored entry(ies)"
            rm -f "$out" "$listf"; return 1
        fi
    fi
    if [ "$nt" -eq 0 ] && [ "$nu" -eq 0 ]; then
        # The classification said DIRTY; the backup finds nothing. Two probes disagree => abstain.
        log "BACKUP-UNVERIFIED $path classified dirty but no tracked/untracked evidence was captured"
        rm -f "$out" "$listf"; return 1
    fi
    {
        printf 'branch=%s\nsha=%s\nreason=%s\ncommits_ahead=%s\ntracked_changes=%s\nuntracked_entries=%s\npatch=%s\nindex_patch=%s\ntarball=%s\n' \
            "$br" "$sha" "$why" "$ahead" "$nt" "$nu" "$patch" "$dir/$slug.index.patch" "$([ "$nu" -gt 0 ] && printf '%s' "$tarf" || printf 'none')"
        printf 'created=%s\n' "$("$DATE_BIN" -u +%Y-%m-%dT%H:%M:%SZ 2>/dev/null)"
    } >"$dir/$slug.manifest.pending" 2>/dev/null || { rm -f "$out" "$listf"; return 1; }
    log "BACKUP captured $path (tracked=$nt untracked=$nu ahead=$ahead)"
    rm -f "$out" "$listf"
    return 0
}

# Discard only this capture. Never follow a replaced date or private directory,
# recurse into unexpected entries, or remove the shared date bucket.
discard_unstampable_backup() {
    tb_timeout "$REAP_WT_REMOVE_TIMEOUT" "$PYTHON_BIN" -I -c '
import os, re, sys
root, prefix = sys.argv[1:]
directory, slug = os.path.split(prefix)
bucket, private = os.path.split(directory)
day = os.path.basename(bucket)
if (prefix != root + "/" + day + "/" + private + "/" + slug
        or not re.fullmatch(r"[0-9]{4}-[0-9]{2}-[0-9]{2}|undated", day)
        or not slug or not re.fullmatch(re.escape(slug) + r"\..{6}", private)):
    sys.exit(1)
flags = os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW
day_fd = os.open(day, flags, dir_fd=os.open(root, os.O_RDONLY | os.O_DIRECTORY))
fd = os.open(private, flags, dir_fd=day_fd)
if not os.path.samestat(os.fstat(7), os.fstat(fd)):
    sys.exit(1)
for suffix in (".patch", ".index.patch", ".commits.patch", ".untracked.tar.gz", ".manifest.pending"):
    try:
        os.unlink(slug + suffix, dir_fd=fd)
    except FileNotFoundError:
        pass
if not os.path.samestat(os.fstat(fd), os.stat(private, dir_fd=day_fd, follow_symlinks=False)):
    sys.exit(1)
os.rmdir(private, dir_fd=day_fd)
' "$REAP_WT_BACKUP_DIR" "$1" 2>/dev/null
}

# Compare complete recovery sets, including staged and commit patches. The
# manifest records its own paths and timestamp, which differ between captures.
# Only published manifests qualify, so overlapping captures cannot discard each other.
equivalent_backup() {
    tb_timeout "$REAP_WT_CWD_TIMEOUT" "$PYTHON_BIN" -I -c '
import filecmp, gzip, os, re, sys
from pathlib import Path

root, fresh = map(Path, sys.argv[1:])
slug = fresh.name

def manifest(prefix, suffix=".manifest"):
    rows = Path(str(prefix) + suffix).read_bytes().splitlines()
    paths = (
        (b"patch", ".patch"),
        (b"index_patch", ".index.patch"),
        (b"tarball", ".untracked.tar.gz"),
    )
    if len(rows) != 10 or not rows[9].startswith(b"created="):
        raise ValueError("invalid manifest")
    for row, (key, extension) in zip(rows[6:9], paths):
        recorded_key, separator, value = row.partition(b"=")
        expected = os.fsencode(str(prefix) + extension)
        if key == b"tarball" and not os.path.exists(expected):
            expected = b"none"
        if expected != b"none":
            value, expected = os.path.realpath(value), os.path.realpath(expected)
        if recorded_key != key or not separator or value != expected:
            raise ValueError("invalid manifest path")
    return rows[:6]

def same_archive(a, b):
    with gzip.open(a, "rb") as left, gzip.open(b, "rb") as right:
        while True:
            chunk = left.read(65536)
            if chunk != right.read(65536):
                return False
            if not chunk:
                return True

suffixes = (".patch", ".index.patch", ".commits.patch", ".untracked.tar.gz")
fresh_manifest = manifest(fresh, ".manifest.pending")
for day in root.iterdir():
    if day.is_symlink() or not day.is_dir() or not re.fullmatch(r"[0-9]{4}-[0-9]{2}-[0-9]{2}|undated", day.name):
        continue
    try:
        directories = list(day.iterdir())
    except OSError:
        continue
    for directory in directories:
        if not re.fullmatch(re.escape(slug) + r"\..{6}", directory.name):
            continue
        if directory == fresh.parent or directory.is_symlink() or not directory.is_dir():
            continue
        prior = directory / slug
        try:
            pairs = [(Path(str(prior) + suffix), Path(str(fresh) + suffix)) for suffix in suffixes]
            if any(a.is_symlink() or (a.exists() and not a.is_file()) or a.exists() != b.exists()
                   for a, b in pairs) or Path(str(prior) + ".manifest").is_symlink() or manifest(prior) != fresh_manifest:
                continue
            if all(not b.exists() or (same_archive(a, b) if b.name.endswith(".tar.gz")
                                      else filecmp.cmp(a, b, shallow=False))
                   for a, b in pairs):
                print(prior)
                sys.exit(0)
        except (OSError, ValueError, EOFError):
            continue
sys.exit(1)
' "$REAP_WT_BACKUP_DIR" "$1" 2>/dev/null
}

# Keep descriptor 7 local to this subshell. Only publish a usable prefix.
stampable_backup() (
    local p="$1" _gd="$5" _bk="" prior rc=0
    if ! backup_before_removal "$p" "$2" "$3" "$4"; then
        rc=1
    elif ! payload_stamp "$p" "$_bk" "$_gd" "$4" >/dev/null; then
        rc=2
    else
        if prior="$(equivalent_backup "$_bk")" && [ -n "$prior" ] &&
                payload_stamp "$p" "$prior" "$_gd" "$4" >/dev/null; then
            discard_unstampable_backup "$_bk" || {
                log "BACKUP-CLEANUP-FAIL $p ${_bk%/*}"
                return 1
            }
            _bk="$prior"
        elif ! mv "$_bk.manifest.pending" "$_bk.manifest"; then
            discard_unstampable_backup "$_bk" || log "BACKUP-CLEANUP-FAIL $p ${_bk%/*}"
            return 1
        fi
        printf '%s\n' "$_bk"
        return 0
    fi
    if [ -n "$_bk" ]; then
        discard_unstampable_backup "$_bk" || log "BACKUP-CLEANUP-FAIL $p ${_bk%/*}"
    fi
    return "$rc"
)

# delete_lane_branch <branch-ref> <expected-oid> — remove the BRANCH half of a lane-residue record.
# Prints the outcome; 0 = deleted, 1 = kept (with the reason on stdout, so the caller reports it).
# This is NOT a general branch reaper: only a ref matching REAP_WT_LANE_BRANCH_RE, only while its tip
# is still an ancestor of the main ref (0 commits ahead => no commit can be lost), and only via the
# atomic compare-and-delete. `git branch -D` is never called and `--force` is never passed.
delete_lane_branch() {
    local ref="$1" oid="$2" br
    is_lane_branch "$ref" || { printf 'not-a-lane-branch\n'; return 1; }
    br="${ref#refs/heads/}"
    [ -n "$oid" ] || { printf 'no-oid\n'; return 1; }
    [ -n "$MAIN_REF" ] || { printf 'no-main-ref\n'; return 1; }
    run_bounded "$REAP_WT_GIT_TIMEOUT" "$GIT_OUT" \
        "$GIT_BIN" -C "$REPO_CANON" merge-base --is-ancestor "$oid" "$MAIN_REF"
    if [ $? != 0 ]; then
        # Re-proven AT THE MOMENT OF DELETION (TOCTOU, the same discipline as remove_one): a commit
        # that appeared since classification makes this a branch WITH work, and work is kept.
        printf 'moved-or-not-ancestor-of-main\n'
        return 1
    fi
    if run_bounded "$REAP_WT_GIT_TIMEOUT" "$GIT_OUT" \
        "$GIT_BIN" -C "$REPO_CANON" update-ref -d "$ref" "$oid"; then
        # `update-ref -d` leaves `branch.<name>.*` config behind (git branch -D does not). Remove it
        # best-effort so a re-created branch does not inherit a stale upstream.
        "$GIT_BIN" -C "$REPO_CANON" config --remove-section "branch.$br" >/dev/null 2>&1 || true
        printf 'deleted\n'
        return 0
    fi
    # ⛔ DISTINGUISH "THE REF MOVED" FROM "GIT REFUSED" (measured while merging origin/main, #2033).
    # `update-ref -d <ref> <old-oid>` is itself a compare-and-delete, so it fails when the ref no
    # longer points at the oid we classified. That is the SAME race the re-proof above exists for, one
    # step later: the old oid stays an ancestor of main after a peer commits ON TOP of it, so the
    # ancestry re-proof legitimately passes and only the CAS can see the move. It is a BENIGN KEEP —
    # the branch grew work — and reporting it as a failed pass (exit 4, BRANCH_KEPT) turns every such
    # race into a false alarm. Only a refusal with the ref UNCHANGED is a real failure.
    local now_oid
    if run_bounded "$REAP_WT_GIT_TIMEOUT" "$GIT_OUT" \
        "$GIT_BIN" -C "$REPO_CANON" rev-parse --verify -q "$ref"; then
        now_oid="$(head -1 "$GIT_OUT" 2>/dev/null)"
    else
        now_oid=""
    fi
    if [ "$now_oid" != "$oid" ]; then
        printf 'moved-or-not-ancestor-of-main\n'
        return 1
    fi
    printf 'update-ref-refused\n'
    return 1
}

# patch_equivalent <sha> — the SQUASH-MERGE evidence (#2354), and ONLY an age-floor signal.
#
# ⛔ THIS IS NOT A SURVIVAL PROOF, and must never be returned by commits_survive (review of
# #2354). `git cherry <main> <sha>` answers "does an equal patch-id appear in main's HISTORY",
# which is neither reachability nor present state: measured on a fixture where the squash was
# later REVERTED, `git cherry` still prints `-` while `main` no longer contains the change; and
# patch-id is whitespace-insensitive, so a branch adding `x = 1` matches main's `x  =  1`. A
# detached head on no ref would then be "survives" and be removed, orphaning the commit — the
# exact P0 `detached-unreachable` exists to prevent. Reachability stays with commits_survive
# (ancestor, or a refs/heads/* holder); this predicate only shortens the AGE floor, where the
# branch ref already proves the commit cannot be orphaned.
patch_equivalent() { # <sha> -> 0 when every commit it adds has a patch-id twin on MAIN_REF
    local sha="$1"
    [ -n "$MAIN_REF" ] && [ -n "$sha" ] || return 1
    run_bounded "$REAP_WT_GIT_TIMEOUT" "$GIT_OUT" \
        "$GIT_BIN" -C "$REPO_CANON" cherry "$MAIN_REF" "$sha" || return 1
    # An EMPTY range is not this class (the head is an ancestor of MAIN_REF).
    [ -s "$GIT_OUT" ] || return 1
    ! grep -q '^+' "$GIT_OUT"
}

# ── classification ─────────────────────────────────────────────────────
# ── finished-proof probes (merged ⇒ age-exempt; gates 3 and 4) ──────────
# Both probes read REPO-GLOBAL state, so the expensive half is loaded ONCE per
# pass and the per-worktree half is a bounded single probe (or a scan of an
# already-read file). Neither ever shells out to `git stash`: the register is
# read through `git log --walk-reflogs -g refs/stash`, because a bare `git
# stash` mutates the repo-global stash stack that every lane in this repo
# shares (the #8051 lane_stash hazard, reproduced in tools/lane_stash.py).
STASH_OUT=""
STASH_STATE="unknown"   # ok | empty | unreadable
REMOTE_STATE="unknown"  # present | absent | unreadable

# stash_index_load — ONE bounded read of the stash register: "<selector>\t<subject>".
# An ABSENT refs/stash is a decided `empty`, not an error; any OTHER failure is
# `unreadable`, and an unreadable register fails CLOSED at the gate below (a
# register we cannot read is not a register we can say is clear).
stash_index_load() {
    STASH_OUT="$(mktemp "${TMPDIR:-/tmp}/pi-reap-stash.XXXXXX" 2>/dev/null)" || { STASH_OUT=""; STASH_STATE="unreadable"; return 0; }
    # BOUNDED like every other probe: this script's contract is that NO git probe
    # runs unwatched, and an unbounded `rev-parse` on a hung mount would hold the
    # pass lock past its own staleness horizon. rc 1 = the ref genuinely does not
    # exist ("no stashes"); 124 = timeout and anything else = a probe we could
    # not evaluate. Only the FIRST is a decided empty register.
    run_bounded "$REAP_WT_GIT_TIMEOUT" "$GIT_OUT" \
        "$GIT_BIN" -C "$REPO_CANON" rev-parse --verify -q refs/stash
    case "$?" in
        0) ;;
        1) STASH_STATE="empty"; return 0 ;;
        *) STASH_STATE="unreadable"; return 0 ;;
    esac
    if ! run_bounded "$REAP_WT_GIT_TIMEOUT" "$STASH_OUT" \
        "$GIT_BIN" -C "$REPO_CANON" log --walk-reflogs -g refs/stash --format='%gd%x09%gs'; then
        STASH_STATE="unreadable"; return 0
    fi
    # ⛔ AN EXISTING refs/stash THAT LISTED NOTHING IS NOT A CLEAR REGISTER
    # (agent-infra#2541 review, reproduced). `rev-parse --verify -q refs/stash`
    # answers for the REF, but the register is the REFLOG: on a repo whose
    # refs/stash was written without one (`git update-ref refs/stash <sha>`, or a
    # cloned/transferred ref), `log --walk-reflogs -g refs/stash` exits 0 with
    # EMPTY output. Reading that as `ok` + an empty file turned "there is a stash
    # ref here and I cannot list it" into "no entry for this branch" — the
    # CANNOT-READ => CLEAR direction the unreadable arm exists to forbid. A stash
    # REF with no readable entry is unreadable, full stop.
    if [ ! -s "$STASH_OUT" ]; then
        STASH_STATE="unreadable"; return 0
    fi
    STASH_STATE="ok"
    return 0
}

# remote_state_load — ONE probe: does this repo have any remote at all?
# A repo with NO remote has no notion of "pushed", and treating every commit as
# unpushed would hold the whole estate forever (a fresh `git init`, and every
# hermetic test fixture, is exactly that). Decided once; fail-closed when the
# probe itself cannot be evaluated.
remote_state_load() {
    # "Pushed" is defined by REMOTE-TRACKING REFS, not by configured remotes: a
    # repo whose `remote.origin` was renamed/unset keeps its refs/remotes/*, and
    # deciding `absent` from the config alone would silently switch gate 3 off
    # for the whole pass. So `absent` requires BOTH to be empty.
    if ! run_bounded "$REAP_WT_GIT_TIMEOUT" "$GIT_OUT" "$GIT_BIN" -C "$REPO_CANON" remote; then
        REMOTE_STATE="unreadable"; return 0
    fi
    [ -r "$GIT_OUT" ] || { REMOTE_STATE="unreadable"; return 0; }
    if [ -n "$(tr -d '[:space:]' <"$GIT_OUT")" ]; then
        REMOTE_STATE="present"; return 0
    fi
    if ! run_bounded "$REAP_WT_GIT_TIMEOUT" "$GIT_OUT" \
        "$GIT_BIN" -C "$REPO_CANON" for-each-ref --count=1 --format='%(refname)' refs/remotes; then
        REMOTE_STATE="unreadable"; return 0
    fi
    [ -r "$GIT_OUT" ] || { REMOTE_STATE="unreadable"; return 0; }
    if [ -n "$(tr -d '[:space:]' <"$GIT_OUT")" ]; then
        REMOTE_STATE="present"
    else
        REMOTE_STATE="absent"
    fi
    return 0
}

# unpushed_ahead <path> -> prints the count of commits on HEAD reachable from no
# remote ref. rc 0 = verified, rc 1 = UNVERIFIABLE (the caller must PRESERVE).
# `--not --remotes` is the only definition that can see the dangerous shape:
# a branch whose landed tip is on main while the checkout carries a further
# LOCAL commit — ancestry calls that "not merged", and branch retention hides
# the fact that the commit exists in exactly one place.
unpushed_ahead() {
    local path="$1" n
    case "$REMOTE_STATE" in
        absent) printf '0\n'; return 0 ;;
        present) ;;
        *) return 1 ;;
    esac
    if ! run_bounded "$REAP_WT_GIT_TIMEOUT" "$GIT_OUT" \
        "$GIT_BIN" -C "$path" rev-list --count HEAD --not --remotes; then
        return 1
    fi
    n="$(head -1 "$GIT_OUT" 2>/dev/null)"
    case "$n" in ''|*[!0-9]*) return 1 ;; esac
    printf '%s\n' "$n"; return 0
}

# stranded_stash_for <branch-ref> -> prints the matching "<selector>\t<subject>"
# when the stash register names an entry for exactly this branch. Matched on the
# reflog subject's own form (`On <branch>: …` / `WIP on <branch>: …`), so a
# PREFIX branch (`feat/x` vs `feat/x2`) cannot match.
# A DETACHED row (`-`) never matches: its stash entry records `On (no branch):`,
# so gate 4 cannot see it. That is not a data-loss gap — `git worktree remove`
# never touches refs/stash — but it is why a detached row is decided by
# `commits_survive` alone, and it is called out rather than left implicit.
stranded_stash_for() {
    local ref="$1" bn line subj
    [ "$ref" = "-" ] && return 1
    bn="${ref#refs/heads/}"
    case "$STASH_STATE" in
        empty) return 1 ;;
        ok) ;;
        *) return 1 ;;   # unreadable is handled by the caller as fail-closed
    esac
    [ -s "$STASH_OUT" ] || return 1
    while IFS= read -r line; do
        # `$'\t'` is the ONLY tab here: inside a `case` pattern a quoted "\t"
        # is a literal backslash-t and silently matches nothing.
        subj="${line#*$'\t'}"
        case "$subj" in
            "On $bn:"*|"WIP on $bn:"*) printf '%s\n' "$line"; return 0 ;;
        esac
    done <"$STASH_OUT"
    return 1
}

# rotate_records <records> <offset> — rotate a newline-separated record list so
# that record <offset> comes first, wrapping. The pass budget is only checked
# BETWEEN records, and `git worktree list` order is stable, so a budget-limited
# pass classified a fixed HEAD of the list and deferred the same TAIL on every
# run: the newest worktrees — appended last, and the ones a pass exists to reap —
# were never reached. Measured 2026-10-22 on the live estate: 12 consecutive
# scheduled passes deferred 208-434 of ~540 worktrees, always the same tail, and
# the count only grew.
#
# HONEST LIMIT: the offset advances by what the pass CONSUMED, so it reaches any
# given tail across successive passes only while the estate stops growing faster
# than the budget consumes. A list growing faster than ~rows-per-pass can still
# outrun the offset. This narrows the starvation hole; it does not close it
# against unbounded growth.
rotate_records() {
    local records="$1" n off
    n="$(printf '%s\n' "$records" | sed '/^$/d' | wc -l | tr -d ' ')"
    [ "$n" -gt 1 ] || { printf '%s\n' "$records"; return 0; }
    off=$((${2:-0} % n))
    [ "$off" -gt 0 ] || { printf '%s\n' "$records"; return 0; }
    printf '%s\n' "$records" | sed '/^$/d' |
        awk -v o="$off" 'NR>o{print} {a[NR]=$0} END{for(i=1;i<=o;i++) print a[i]}'
}

# abstain_gate <path> <branch> <refs> <landing-proved> — the two gates of #2541
# that OUTRANK A REMOVAL and NOTHING ELSE. Returns 0 having PRINTED the preserve
# row when the row must be kept; returns 1 when the removal may proceed.
#
# ⛔ WHY "OUTRANK A REMOVAL" AND NOT "OUTRANK EVERY RULE": a generic veto placed
# before rules 5/6 does not protect anything — it RENAMES those rows, and it voids
# the classes main's own suite pins (a CLOSED PR row must read pr-closed-unmerged, a
# no-PR row must read no-pr, and an aged no-PR checkout must stay reclaimable, the
# recorded #1095 decision). So the gates decide only the rows that are otherwise
# being DELETED, and `landing-proved=1` (ancestry to MAIN_REF, or a MERGED PR whose
# headRefOid IS this commit) exempts a row from the unpushed arm entirely: its
# commits are held by a ref this tool cannot lose, so "unpushed" is not evidence of
# anything. Without that exemption the routine squash-merge shape (merge + branch
# auto-delete + `fetch --prune`, so the tracking ref is GONE while the work is
# provably landed) would be frozen forever.
abstain_gate() {
    local path="$1" branch="$2" refs="$3" proved="${4:-0}" hit unp
    # <5>: the STALLED token (#2179) the CALLER supplies when the record it is deciding is 0-commits
    # lane residue — the caller is the only frame that knows the class and its floor. It is appended to
    # each preserve row, so a withholding gate on that class is NAMED on the review list rather than
    # reading as a routine preserve. `${st:+ $st}` emits NOTHING when the argument is absent, so every
    # other call site's row text is byte-identical to before this change.
    local st="${5:-}"
    # A stash register entry naming this branch is the most specific evidence of
    # parked work there is, and an UNREADABLE register fails closed.
    case "$STASH_STATE" in
        unreadable)
            # ⛔ NO STALLED TOKEN HERE (review round 3, PR #3881): `STASH_STATE=unreadable` is a
            # TRANSIENT probe failure (a `mktemp` failure or a bounded-read timeout) and
            # `stash_index_load` re-reads the register at the top of every pass — exactly the shape
            # round 2 removed `claim-unverified` for. A stalled entry must be a state NO later pass
            # resolves; this one resolves itself.
            printf 'preserve\tstranded-stash-unverifiable\t\trule=P proof=stash-register:unreadable cannot read the stash register — a register we cannot read is not a clear register\n'
            return 0 ;;
    esac
    if hit="$(stranded_stash_for "$branch")"; then
        # ⛔ THIS IS THE ONLY ABSTENTION THAT EARNS THE TOKEN (#3881 review round 3): a stash ENTRY
        # naming this branch is DURABLE parked work — a later pass re-reads the same register and
        # finds the same entry, so nothing releases it without an operator. The probe-failure arms
        # around it are transient and self-resolving, so they carry nothing.
        printf 'preserve\tstranded-stash\t\trule=P proof=stash-register:%s the stash register holds work for %s%s\n' "${hit%%$'\t'*}" "${branch#refs/heads/}" "${st:+ $st}"
        return 0
    fi
    [ "$proved" = 1 ] && { UNPUSHED_NOTE=""; return 1; }
    if ! unp="$(unpushed_ahead "$path")"; then
        # ⛔ NO TOKEN HERE EITHER, for the same reason as the unreadable register above: an
        # unanswerable `rev-list` is a probe failure the next pass re-takes.
        printf 'preserve\tunpushed-unverifiable\t\trule=P proof=git rev-list --count HEAD --not --remotes:unreadable cannot evaluate whether this head is pushed — abstaining\n'
        return 0
    fi
    # ⛔ IT DOES NOT VETO AN UNPUSHED HEAD, AND THAT IS A RECORDED DECISION, not an
    # omission. The #1095 policy this file implements removes a clean, holder-free,
    # non-open-PR checkout whose commits SURVIVE the removal, and it names
    # `refs/heads/*` as the survival mechanism ("`git worktree remove` deletes the
    # CHECKOUT, never a ref"). An unpushed head's commits are held by exactly such a
    # ref, so vetoing them would silently void the whole `branch-retained` class the
    # policy exists to reclaim — measured on the live estate as the #1095 aged class
    # (48 rows), and re-pinned in main by the seven-rule table (#2721: rule 6 keeps
    # the row inside the window, and past the floor the aged rule still governs).
    # Reversing that is a REOPEN of #1095, not a merge-time change, so this gate
    # REPORTS the count (`unpushed=N` travels on the removal row) and decides nothing.
    # What it does keep is the fail-closed ABOVE: a probe that cannot be evaluated is
    # not a clear answer, and an unanswerable question never removes anything.
    UNPUSHED_NOTE=""
    [ "$unp" = 0 ] || UNPUSHED_NOTE=" unpushed=$unp"
    return 1
}

# classify_one <path> <sha> <branch> <flags> <now>
# Emits one row: "<verdict>\t<reason>\t<ephemeral>\t<detail>" (ephemeral is
# third so the free-text detail, which may embed a path containing a tab, is
# absorbed by cut -f4-).
# holders_live <canon> <recorded-path> <sha> -> 0 when a holder that is NOT a demoted idle shell
# exists (HL_VERDICT/HL_DETAIL name it), 1 when every holder was demoted (HL_STALE lists them) or
# there was none.
#
# ⛔ EVERY HOLDER IS EXAMINED, NOT JUST THE FIRST (agent-infra#2721): a worktree routinely holds an
# idle shell left over from an earlier lane AND a live lane's own process, so taking the first hit
# decides the whole checkout from whichever pid the probe happened to list first (reproduced while
# writing this: one stale shell masked a busy lane's shell). The scan carries a per-record EXCLUDE
# LIST rather than rewriting the probe output, so one verdict cannot change the evidence the next
# one sees, and the cap makes a probe that keeps returning the same pid terminate instead of spin.
# ── IS THIS CHECKOUT A HARNESS PIN TREE? (#10114) ────────────────────────────────────────────────
# A harness PIN TREE is the tree a box EXECUTES: `<pin root>/<sha12>/scripts/orchestrator-harness`,
# recorded in a `.harness-path` file beside the sha record `HARNESS-PIN`. It is created as a
# `git worktree` of the agent-infra checkout, so it is IN SCOPE for this pass — and rule 3
# (ancestor-of-main) convicts it BY CONSTRUCTION, because a pin tree's HEAD *is* the tip of main.
# The box's most important checkout is therefore the most removable thing in the fleet by that rule.
#
# MEASURED 2026-11-03 on the cmux cell (agent-infra#3323 / tortoise#10114): `/tmp/cell-home/harness`
# and its `<sha12>` children were worktrees of `/tmp/cell-ai`; the harness-apply pass at 09:01:56
# read `pin_tree=5b1b09aad2c1`, the disk-reaper pass at 09:02:31 classified them under rule 3, and
# `/tmp/cell-home/harness` held NOTHING at 09:02:44. From 09:12:53 every tick read `pin_tree=none`
# and exited 23 cannot-verify — the box's own scheduled pass could not say what it was RUNNING for
# 2h17m, because a reaper deleted the tree it executes. Nothing was logged as an error: the reaper
# was acting BY ITS OWN RULES, which is what makes this class invisible.
#
# A pin record is a HOLDER that /proc cannot show: between passes nothing has the tree as its cwd,
# and the record is the ONLY thing that says the box needs the bytes. So this veto outranks every
# REMOVE rule THAT CAN FIRE ON A TREE THAT STILL EXISTS, exactly like `live-claim` — and, like it,
# it is a preserve that can never remove. The one `remove` ABOVE it (`prunable`) fires only on a
# directory already gone, and `unreadable-path` is a PRESERVE. ⛔ NOT an enumeration to keep: rule 5
# is a KEEP (`preserve pr-closed-unmerged`), the removal set is wider than any list written here,
# and the authority is the code — `grep -n -F "printf 'remove\t" scripts/pi-reap-worktrees.sh` (the
# escape is LITERAL in the format string) `| grep -v ':#'`. ⛔ THREE FORMS, NOT ONE — collapsing them
# is how this sentence was false TWICE. FILTERED `-F` yields the removal sites and NOTHING else:
# `-n` prints a comment as `NNN:#…`, so `:#` drops every line quoting the pattern (this paragraph
# included); the UNFILTERED `-F` form is what adds those back. Only the PLAIN `grep "printf 'remove"`
# additionally lists the counters `printf 'remove=%s`/`printf 'removed=%s`, which cannot match `-F`
# (`printf 'remove=%s` lacks `printf 'remove\t`). The precedence header at the top states this correctly.
#
# TWO PROBES, and the second exists because the first can be silent:
#   (a) RECORD-BASED — the four record sources named in `pin_tree_match` below, each of which a
#       DISCRIMINATING fixture drives: `$HARNESS_PIN_FILE` G15p · `$CELL_HOME` G15n · `$HOME`
#       G15k/G15l · derived-from-the-sha-record G15m. Accepted in EITHER direction, because the record
#       names a DESCENDANT of the worktree (`<tree>/scripts/orchestrator-harness`). ⛔ THESE FOUR
#       ARE NOT AN EXHAUSTIVE SET OF ROOTS and the code does not claim they are: a `.harness-path`
#       under a fifth root is a SILENT MISS here (the residual, measured and named by
#       `check-farm-drift.sh:161-208`).
#   (b) SHAPE BACKSTOP — a checkout under a directory named `harness`/`harness-next`. A pin tree
#       whose record is unreadable (another HOME, a lost record) still matches, and every false
#       positive here costs DISK, never work: this probe can only PRESERVE.
PIN_VERDICT=""; PIN_PROOF=""
pin_tree_match() { # <canon-path> -> 0 when it is (or contains) a recorded harness pin tree
    local canon="$1" rec rec_t rec_c _t _rdir
    [ -n "$canon" ] || return 1
    PIN_VERDICT=""; PIN_PROOF=""
    # ⛔ `$HOME` IS GUARDED, AND THAT IS LOAD-BEARING (#10114 review P1). This file runs
    # `set -uo pipefail`, and `${CELL_HOME:-$HOME}` does NOT guard `$HOME` — with HOME unset the whole
    # expansion aborts, the classifier's subshell returns an EMPTY row, and the caller counts a
    # blank row as a PRESERVE. The measured effect on the shipped parent: `remove=0 preserved=48`,
    # exit 0, `verdict=idle` — a pass that removes nothing and reports the HEALTHY verdict. The
    # parent commit carries zero bare `$HOME` in this file; every sibling uses `${HOME:-…}`.
    local home="${HOME:-}"
    # ⛔ AN EMPTY PREFIX MUST NOT PROBE THE ROOT (review P2). `${home:+"$home/.harness-path"}` guards the
    # THIRD entry only; the second, `${CELL_HOME:-$home}/.harness-path`, has NO such guard, so with BOTH
    # `CELL_HOME` and `HOME` unset-or-empty it expands to `/.harness-path` and this file probes it —
    # exactly the shape the note claims the loop refuses. The consequence is bounded (a root-path
    # record can only ever PRESERVE), but it is a READ no caller asked for, taken in the one function
    # whose whole subject is not taking reads it was not given. So the entry is built only when a
    # prefix exists, and an empty one is skipped by the same `[ -n "$rec" ]` every other empty gets.
    local cellpin=""
    if [ -n "${CELL_HOME:-}" ] || [ -n "$home" ]; then
        cellpin="${CELL_HOME:-$home}/.harness-path"
    fi
    # ⛔ A PIN IS TWO RECORDS AND THE DIR RECORD IS NOT ALWAYS UNDER `$CELL_HOME` OR `$HOME` —
    # check-farm-drift.sh:161-208 already MEASURED that, and derives the `.harness-path` root from the
    # `HARNESS-PIN` sha record's OWN root because a `CELL_HOME`-rooted `.harness-path` beside a
    # `$HOME`-rooted sha record made its LOST-PIN arm answer `OK`/rc=0 with the pin identity
    # unverified (the false PASS at `14683c442`). The same derivation belongs HERE, where a silent miss
    # is worse than a false PASS: a pin tree this box EXECUTES that no record source names falls
    # through to rule 3 and is REMOVED. So the sha record is read when the caller names it, and its
    # root contributes a fourth candidate.
    # `$HARNESS_PIN` is `install.sh:838`'s and `harness-apply-pass.sh:206`'s own name for the sha
    # record. ⛔ THIS ARM IS **LIVE**, NOT INERT — an earlier draft of this paragraph claimed otherwise
    # and that claim was FALSE (2026-11-05 review; the reader it endangered is the one who deletes
    # "dead" code, which reopens exactly this PR's failure mode). The measured reach: the installer
    # RENDERS `HARNESS_PIN` into the launchd job (`scripts/orchestrator-harness/launchd.plist.template:117-118`,
    # filled from the `install.sh:838` default at `install.sh:1373`) and `launchd-controller.sh:148` lists
    # it in `CONTROLLER_ENV`, forwarding it ON PRESENCE at `:175-182` — so every process the controller
    # spawns sees it, and `dispatch-merge.sh` literally hands such a lane the reaper command in its own
    # report line — `(bash scripts/pi-reap-worktrees.sh --repo '$REPO' reports it)` — NAMED, not cited,
    # because this edit moves the lines under it.
    # ⛔ AND THE FIRST DRAFT OF THIS SENTENCE NAMED THE WRONG PROCESS, which is the same failure again
    # and is why the boundary below is measured rather than argued. It claimed `pr-repair-loop.sh:422`'s
    # `"$SCRIPTS/pi-reap-worktrees.sh" --apply`. It DOES invoke the reaper (that much was right), but it
    # is NOT a child of the controller: `eldato-pr-repair.service` is a SEPARATE systemd unit whose
    # `Environment=` carries `HOME`/`CELL_HOME`/`ENV_FILE`/`PATH`/`O` and NOT this key, and neither that
    # unit nor `pr-repair-loop.sh` names `HARNESS_PIN` at all. Its separateness is a recorded DECISION,
    # not an accident (`templates/systemd/eldato-pr-repair.service`, "they stay separate units with
    # separate names and separate installers"). So the two production invokers of the reaper do NOT
    # carry `HARNESS_PIN`: the repair unit, which neither names it nor hands it to the reaper. THE
    # DOCTOR'S REACH IS UNMEASURED, and must not be claimed either way: the doctor resolves its pin from
    # `$HARNESS_PIN_DIR` and never names `$HARNESS_PIN_FILE`, but it is started BY THE SUPERVISOR
    # (`cloud-cell-supervisor.sh` `start_doctor_loop`), and the supervisor DOES read `$HARNESS_PIN` — so
    # "the doctor never names it" is not evidence about the environment the reaper inherits from it. ⛔ NOT an enumeration: a "the only
    # readers of that one are …" draft was FALSE (a `grep` also puts `harness-refresh.sh`,
    # `check-deployed-drift.sh`, `orchestrator-bringup.sh`, `cloud-cell-supervisor.sh`, `harness-exec.sh`
    # and `orch-pin-exec.sh` among the readers), and a false enumeration here is the defect class this
    # PR exists to remove. The claim is about the DOCTOR, so it is stated as one.
    # What is true of the two scripts named above is only that neither EXPORTS it; the plist is the
    # exporter, so "neither exports it" is not evidence about the reaper's environment. It IS inert in
    # exactly two measured contexts: the plist-launched scheduled disk reaper, whose WHOLE
    # `EnvironmentVariables` dict (`templates/launchd/reaper/com.eldato.disk-reaper.plist:57-98`)
    # carries NO `HARNESS_PIN` — it sets `HOME`, `PATH` and the reaper's own state/delegate keys —
    # and a cell, which names the same
    # sha record `HARNESS_PIN_RECORD` (`cloud-cell-bringup.sh:90`). Where it IS set but keeps the
    # installer's default it derives `$HOME`, contributing the same candidate as the third source — so
    # the arm earns its place on the box that points the sha record somewhere ELSE, which
    # is exactly the box the shape backstop cannot save, because `HARNESS_PIN_DIR` is operator-settable
    # and a custom pin root need not be named `harness`.
    # ⛔ ITS BOUNDARY, DECLARED RATHER THAN IMPLIED — and MEASURED, because the first two drafts of this
    # paragraph were both wrong in opposite directions. The arm REQUIRES an absolute path BEFORE it
    # normalises — a relative spelling is discarded before anything reads it, so it never reaches the
    # strips below — and the normalisation is the same trailing-slash strip and `//` collapse
    # `check-farm-drift.sh` needed and does above its `:201`. THAT requirement is the departure:
    # `check-farm-drift.sh` keeps a RELATIVE spelling by rooting it at `.` (`./.pi/agent|.pi/agent)
    # _pin_root="."` at `:201`) because `--pin-file` is "documented with no absoluteness requirement"
    # (`:182-183`); but for this requirement the same spelling HERE would derive a CWD-RELATIVE
    # candidate that is actually READ, so requiring absoluteness is the deliberate departure.
    # Without the collapse a `//`-spelled record strips to `<root>/.pi/agent/`, the `/.pi/agent`
    # strip below then does not fire, and the derived candidate becomes `<root>/.pi/agent//.harness-path`
    # — a path the PRODUCTION layout never writes (the dir record lives at `<root>/.harness-path`), so the
    # box is a SILENT MISS and rule 3 removes the tree it executes. Without the trailing-slash strip the
    # same miss happens by a shorter route. Without the absolute requirement a RELATIVE spelling derives
    # `.pi/agent`, a CWD-relative candidate that IS read — an input whose verdict depends on the reaper's
    # working directory. Both odd spellings are now pinned by G15m rather than left as prose, because a
    # spelling no fixture drives is the defect class this PR exists to remove.
    # What still derives NOTHING, by construction: a `$HARNESS_PIN` that is not `…/state/HARNESS-PIN` at
    # all (a bare directory, a different file name), and any relative spelling. Those fall back to the
    # other three sources — the declared residual, not a covered case.
    # ⛔ BUT A SPELLING THAT IS THE RIGHT FILE NAME PLUS JUNK IS NOT "A DIFFERENT FILE NAME" (#10114
    # cycle 6, P2 — IN SURFACE, and the SAME class the record-content arm was just fixed for). `/` and
    # `//` are normalised below, yet a trailing SPACE (or tab/CR) makes the final `*/state/HARNESS-PIN`
    # test fail, so the arm silently assigns `pin_root=""` and the fourth record source DISAPPEARS — no
    # fail-closed arm, no proof text. Reproduced: with the derived source the only one that can name the
    # tree, `HARNESS_PIN=<root>/state/HARNESS-PIN` preserves and the SAME value plus one trailing space
    # is `remove … rule=3`. The sha-record spelling WOULD have named the tree, so this is the declared
    # surface verbatim, and the residual above reads as SHAPE-only ("a different file name") when the
    # real gap is SPELLING.
    # ⛔ REFUSED, NOT TRIMMED — the same polarity as the record-content arm, for the same reason: a
    # path may legitimately end in a space, so trimming would trade one wrong verdict for another.
    # G15y drives it, `no-pin-root-trailing-junk` deletes the arm and G15-M15 asserts the mutant reclaims.
    # ⛔ JUNK AT EITHER END (#10114 cycle 7, P2 — same class, the OTHER end). Cycle 6 refused a value that
    # ENDS in junk and left the FRONT open, so a leading blank took the very path that finding was about:
    # the `/?*` guard below fails, `pin_root=""` is assigned in silence, the fourth source disappears and
    # rule 3 fires. Measured: clean spelling preserves; one LEADING SPACE, or a leading TAB, is
    # `remove … rule=3` on an intact pin tree. The asymmetry was internal, not declared — the SAME junk at
    # the front of a record content preserves, so this variable was the only input in the group that
    # failed open. Both ends are now the same test.
    local pin_root="${HARNESS_PIN:-}"
    case "$pin_root" in
        [[:space:]]*|[[:cntrl:]]*|*[[:space:]]|*[[:cntrl:]])
            PIN_VERDICT="pin-tree"
            PIN_PROOF="\$HARNESS_PIN ('$pin_root') starts or ends with whitespace or a control character, so the record root it would derive cannot be placed — it will not be TRIMMED (a real path may begin or end with a space); 'cannot place it' is not 'names something else'; failed CLOSED"
            return 0 ;;
    esac
    case "$pin_root" in /?*) : ;; *) pin_root="" ;; esac
    if [ -n "$pin_root" ]; then
        pin_root="$(printf '%s' "$pin_root" | tr -s '/')"   # collapse `//` — POSIX, no bashism
        while [ "${pin_root%/}" != "$pin_root" ]; do pin_root="${pin_root%/}"; done
    fi
    # ⛔ A RECOGNISED SPELLING THAT DERIVES AN EMPTY ROOT IS NOT A DIFFERENT FILE NAME (#10114
    # cycle 7). TWO strips below can empty the root, and the first draft guarded only the first of
    # them: `/.pi/agent/state/HARNESS-PIN` — the spelling `pi-bootstrap/setup.sh:1109` writes
    # (`--pin-file "$DEST/state/HARNESS-PIN"`, `DEST=$HOME/.pi/agent`) — becomes `/.pi/agent` at the
    # sha-record strip and "" at the `.pi/agent` strip, so a guard sitting BETWEEN them let it
    # through. Measured: `remove … rule=3` on an intact pin tree, i.e. the box reaped the harness it
    # EXECUTES. With the root empty the `${pin_root:+…}` guard in the source list SKIPS the derived
    # source entirely and the arm fails OPEN.
    # ⛔ THE REFUSAL IS BOUND TO `pin_matched`, NOT TO EMPTINESS. A `$HARNESS_PIN` that is not this
    # spelling at all reaches the `*)` arm on purpose and MUST still fall back to the other three
    # sources; refusing on a bare `-z` after the strips would turn every unrelated spelling into a
    # box-wide preserve. The root is EMPTY, NOT ABSENT only on the matched path.
    local pin_matched=0
    case "$pin_root" in
        */state/HARNESS-PIN) pin_matched=1; pin_root="${pin_root%/state/HARNESS-PIN}" ;;
        *)                   pin_root="" ;;
    esac
    case "$pin_root" in
        */.pi/agent) pin_root="${pin_root%/.pi/agent}" ;;
    esac
    if [ "$pin_matched" = 1 ] && [ -z "$pin_root" ]; then
        PIN_VERDICT="pin-tree"
        PIN_PROOF="\$HARNESS_PIN ('$HARNESS_PIN') is a recognised sha-record spelling whose root strips to EMPTY — the pin root is '/', so the dir record it derives is '/.harness-path'; this probe will not synthesise that candidate from an empty root; 'cannot place it' is not 'names something else'; failed CLOSED"
        return 0
    fi
    # THE FOUR SOURCES, and each one is DISCRIMINATINGLY exercised by a fixture (G15p, G15n, G15k,
    # G15m — plus G15a/G15l for the co-rooted and whitespace-HOME spellings of the `$HOME` element):
    #   `${HARNESS_PIN_FILE}`  the production variable — `cloud-cell-bringup.sh:89` and
    #                          `cloud-cell-supervisor.sh:1775` ROOT it at `$CELL_HOME/.harness-path`
    #                          (`${HARNESS_PIN_FILE:-…}`, a default, not a write), `install.sh:837`
    #                          roots it at `$HOME`, and `orchestrator-bringup.sh:449` is what PERSISTS
    #                          it into the cell ENV_FILE. The writers are `install.sh:1072`
    #                          (`pin_write_record`), `cloud-cell-bringup.sh:1034` and
    #                          `cloud-cell-supervisor.sh:2316`;
    #   `$CELL_HOME/…`         `harness-apply-pass.sh:207` CONSUMES the DIR record and roots its own
    #                          default at `$CELL_HOME/.harness-path` — the co-rooting that makes this
    #                          source real on a box whose `CELL_HOME` is not `$HOME` (its two CONTENT
    #                          reads are `:555` and `:1159`; it never writes it — it also assigns,
    #                          `-f`/`-s`-tests and re-exports it, so "its uses are reads" would be the
    #                          over-broad form of a claim that only needs to be about writing).
    #                          ⛔ G15n is the ONLY fixture where this element is the sole candidate:
    #                          in G15a `cell` IS `$HOME` (so the third element names the same file and
    #                          masks it), and G15k/G15l point `CELL_HOME` at a record-less home. Measured
    #                          before G15n existed: deleting just this element left all 21 G15 rows
    #                          GREEN, i.e. the coverage this comment claimed did not exist;
    #   `$HOME/…`              pi-bootstrap/setup.sh:26 (`DEST=$HOME/.pi/agent`), which passes
    #                          `--pin-file "$DEST/state/HARNESS-PIN"` at `:1109`;
    #   derived                from the sha record's own root, as above.
    # ⛔ MEASURED, BECAUSE THE REVIEW'S SECOND CLAIM ABOUT THIS LINE IS FALSE (2026-11-04). The review
    # reported that `${home:+"$home/.harness-path"}` is unquoted and so word-splits on a HOME containing
    # whitespace, turning the record into a relative path that matches nothing. That is NOT what bash
    # does: the value is quoted INSIDE the alternate word, so the expansion is already one word.
    #   for x in ${h:+"$h/.p"};  do echo "[$x]"; done   # h='/a b'  ->  [/a b/.p]     (one word)
    #   for x in ${h:+$h/.p};    do echo "[$x]"; done   # h='/a b'  ->  [/a] [b/.p]    (splits)
    # The hazard is dropping the INNER quoting, not the outer: `${home:+$home/.harness-path}` splits and
    # the record is skipped in silence, which is the silent-miss class this veto exists to close.
    # ⛔ ONLY THE INNER QUOTING IS LOAD-BEARING. The outer quotes below are cosmetic and NOTHING pins
    # them — that is measured, not assumed: a mutant of the outer quotes ALONE stays GREEN (it is how
    # the round-2 claim was falsified), so G15l's mutation leg `home-expansion-unquoted` drives the
    # INNER spelling, which is the one that actually splits.
    for rec in "${HARNESS_PIN_FILE:-}" "$cellpin" "${home:+"$home/.harness-path"}" "${pin_root:+"$pin_root/.harness-path"}"; do

        [ -n "$rec" ] || continue
        # ⛔ AN UNREADABLE RECORD IS NOT AN ABSENT ONE (#10114 review cycle 5, P2). A bare
        # `[ -r "$rec" ] || continue` made the two indistinguishable, so the ONE thing that says the
        # box needs these bytes read as "no evidence" the moment it could not be read — and rule 3 then
        # removed the tree the box EXECUTES. That is the fail-open this PR exists to close, one step
        # further out: `unreadable-path` is a PRESERVE in BOTH arms of `classify_one`'s empty-`$canon`
        # block — NAMED, NOT CITED BY LINE, for the same reason stated under THE RECORD'S OWN CONTENT
        # below: the first draft of this comment cited those two printf line numbers, which were correct
        # when it was written and were already wrong at the head that shipped it, because the lines this
        # same edit added above them pushed them down.
        # and `holders_live` was fixed to the same polarity when a TRUNCATED scan read as "no holder".
        # A probe that cannot answer is not a NEGATIVE answer.
        # ⛔ THE ASYMMETRY IS DELIBERATE: a record that is genuinely ABSENT still falls through. Its
        # absence is EVIDENCE this probe is allowed to act on (it is what lets G15f reclaim a plain
        # merged worktree, and preserving on absence would make the reaper inert). An UNREADABLE record
        # is not evidence of anything, so it PRESERVES — a false positive here costs disk, never work.
        # ⛔ AND ITS BLAST RADIUS IS EVERY CANDIDATE, NOT THE TREE THE RECORD NAMES — stated here
        # because it is a real operating consequence and nothing else says it. THREE arms do this: the
        # `$HARNESS_PIN` junk arm ABOVE the record loop (which reads no record at all), this arm, and
        # the placement arm below — all return before any per-record comparison. So ONE unreadable /
        # empty / relative / trailing-junk record — or one junk `$HARNESS_PIN` — answers PRESERVE for
        # EVERY worktree the pass examines, all
        # labelled `reason=pin-tree`, and the pass reclaims nothing box-wide. Measured: with an empty
        # `$HOME/.harness-path`, an unrelated plain worktree moves from `remove … rule=3` (on main and
        # on this branch with the record ABSENT) to `preserve … reason=pin-tree … names NOTHING`. That
        # is the deliberate trade — the alternative is deleting the tree the box EXECUTES — and it is
        # RECOVERABLE (a re-pin) and VISIBLE (the proof text says which arm fired, and
        # `reap-ineffective` reds once free space drops under the floor). What it is NOT is
        # self-describing: `reasons=pin-tree:N` attributes a box-wide stall to a class that is false for
        # most of those N trees. A distinct token for these arms (e.g. `pin-record-unplaceable`) would
        # make one cause read as one cause instead of N; it is left as a follow-up rather than widened
        # into this change, because it moves an operator-facing vocabulary with no consumer to update.
        # The fourth test covers the shape `-e` cannot see: a record under a directory that exists but
        # cannot be searched (the TCC-protected / mixed-root case), where `[ -e ]` answers false for a
        # path that is really there.
        # ⛔ AND `-r` IS NOT "READABLE AS A RECORD" (#10114 review, P1). It tests READ PERMISSION, so it
        # is TRUE for a DIRECTORY, a symlink to one, and a FIFO — the arm above is then never entered,
        # `head -n 1 <dir>` yields nothing and the PRE-FIX `[ -n "$rec_t" ] || continue` re-created the
        # very reading the arm was added to forbid ("cannot read it" ⇒ "no record"), so rule 3 removed
        # the tree the box EXECUTES. (That one-liner is gone — the placement arm below replaced it — so
        # this is stated as the pre-fix form, not as a citation to code that is no longer there.) Measured: a `.harness-path` that is a DIRECTORY reclaims the pin
        # tree, while the identical path holding a regular file preserves it. A FIFO is worse again —
        # `[ -r ]` passes and `head` BLOCKS, hanging the classifier. The `[ -e ]` disjunct inside is
        # already TRUE for a directory, so the code knew the record was there and convicted anyway.
        # ⛔ THE SIBLING RECORD READER ALREADY SETTLED THIS PREDICATE and refuses by name —
        # `orchestrator-harness/install.sh`, "A RECORD THAT IS NOT A FILE IS CANNOT-VERIFY, NOT AN EMPTY
        # PIN" (its two `[ ! -f … ]` refusals). NAMED, NOT CITED BY LINE, per THE RECORD'S OWN CONTENT
        # below: this edit moves every line under it. Preserving is the reaper's analogue of that
        # refusal — "an unreadable record is never an absent one" — so this costs disk, never work.
        # ⛔ AND AN ABSENT RECORD STILL FALLS THROUGH, exactly as before: `-e`, `-L` and the parent test
        # are all false for a path that is not there, so the `[ -f ]` disjunct adds a shape, not a
        # blanket preserve. `G15f` (a plain merged worktree with neither record nor shape) still
        # reclaims; `G15u` drives the directory record, `no-record-unreadable-notfile` deletes this
        # disjunct and reds it.
        if [ ! -r "$rec" ] || [ ! -f "$rec" ]; then
            _rdir="$(dirname "$rec")"
            if [ -e "$rec" ] || [ -L "$rec" ] || { [ -d "$_rdir" ] && [ ! -x "$_rdir" ]; }; then
                PIN_VERDICT="pin-tree"
                PIN_PROOF="pin record $rec exists but is UNREADABLE — not a regular file, or not readable (permissions?); it may name this tree, and 'cannot read' is not 'names something else'; failed CLOSED"
                return 0
            fi
            continue
        fi
        rec_t="$(head -n 1 "$rec" 2>/dev/null)"
        # ⛔ THE RECORD'S OWN CONTENT IS HELD TO THE SAME FAIL-CLOSED RULE AS EVERY OTHER WAY THIS
        # PROBE CAN FAIL TO PLACE IT (#10114 review P1, then cycle 3 P2/P3). `$canon` is absolute
        # (`pwd -P`), so content this probe cannot place in space ABSOLUTELY cannot be answered
        # negative: a RELATIVE spelling can only ever match through `rec_c`, and `rec_c` resolves it
        # with `cd "$(dirname …)"`, i.e. against the REAPER'S WORKING DIRECTORY — one box, one record,
        # two cwds, two verdicts. Resolving it by guesswork is therefore out; and NEGATIVE is not the
        # other option, because "cannot place it" is not "names something else" — the same rule the
        # empty arm is here for.
        # ⛔ AND AN EMPTY RECORD IS A MEASURED PRODUCTION STATE, NOT A HYPOTHETICAL. The dir record is
        # written NON-ATOMICALLY by `cloud-cell-supervisor.sh` (`printf … > "$HARNESS_PIN_FILE"`), which
        # is why `cloud-cell-bringup.sh` states the consequence in its own comment: "a concurrent
        # `status`/`start` can `head -1` an EMPTY pin, and a write that fails after the redirect leaves
        # a previously valid pin EMPTY … (the measured `pinned=none`-with-a-pin-file state)". Reading
        # that as "no record" makes the reaper remove the tree the box EXECUTES in exactly the state
        # the bringup was hardened against. The sibling reader refuses on the same input — install.sh's
        # "Empty means 'no usable record', never 'current'" — and preserving is this probe's analogue
        # of that refusal, so it costs disk, never work.
        # ⛔ ONE ARM, TWO SHAPES, DELIBERATELY: a `*`-arm that preserved for the EMPTY case alone would
        # leave whitespace-only and relative content answered NEGATIVE one line later — a triad of
        # cannot-answer inputs, split across two polarities, which is what the review objected to. The
        # empty/relative distinction is carried by the PROOF, not by the verdict. `no-record-absoluteness`
        # deletes this arm and G15-M7/G15-M13 prove both are discriminating; the fixture path carries no
        # `harness` component, so the shape backstop cannot mask it.
        # NAMED, NOT CITED BY LINE: this reference has now been wrong TWICE, both times because the
        # reference itself had moved — `:2702` was the guard on the pre-rebase commit, and the fix for
        # that (`:3127`) was falsified by the 14 comment lines that same fix ADDED above it, which put
        # the guard at `:3141`. A line number in a file this edit amends is a citation that cannot
        # survive its own repair.
        case "$rec_t" in
            /?*[[:space:]]|/?*[[:cntrl:]])
                # ⛔ AN ABSOLUTE PATH WITH TRAILING JUNK IS UNPLACEABLE TOO (#10114 cycle 5, P1 — IN
                # SURFACE). The arms below test only the PREFIX (`/?*`), so content that STARTS `/` and
                # ends in a space, tab or CR sails past them and is then compared VERBATIM, where it
                # cannot match `$canon` — and `rec_c` cannot rescue it either, because `dirname` and
                # `basename` of a path with trailing space give a DIFFERENT path. Reproduced: the
                # ROOT form `<tree>` + one trailing space is `remove … rule=3`, while the DESCENDANT
                # form is safe only by accident (the `"$canon"/*` arm absorbs trailing junk). The root
                # form is PRODUCTION-WRITTEN: `install.sh:954-955` accepts an explicit `HARNESS` — the
                # tree the JOB EXECs, NOT the pin root (`HARNESS_PIN_DIR` is a different variable: the root
                # the per-commit worktrees are created under) — and records it with `pin_write_record` at
                # `:1072`. The ROUTINE writer records the DESCENDANT form instead
                # (`cloud-cell-supervisor.sh:2314-2316`), so the ROOT form arrives only through that
                # explicit operator override — and that same box is the one the shape backstop cannot
                # save, since a custom pin root need not be named `harness`.
                # ⛔ NOT TRIMMED. A path may legitimately END in a space (G15l's spaced home is why this
                # file never word-splits a record), so trimming would trade one wrong verdict for
                # another. "Cannot place it as written" is a cannot-answer — and a probe that cannot
                # answer is not a NEGATIVE answer. G15x drives it, `no-record-trailing-junk` deletes
                # this arm and G15-M14 asserts the mutant reclaims.
                PIN_VERDICT="pin-tree"
                PIN_PROOF="pin record $rec names '$rec_t', which ends in whitespace or a control character — this probe will not TRIM a path and will not place it as written; 'cannot place it' is not 'names something else'; failed CLOSED"
                return 0 ;;
            /?*) : ;;
            *)
                PIN_VERDICT="pin-tree"
                case "$rec_t" in
                    "")  PIN_PROOF="pin record $rec is READABLE but names NOTHING — empty, or a write that failed after the redirect; 'no content' is not 'names something else'; failed CLOSED" ;;
                    # ⛔ A SHORT ABSOLUTE — only `/` can land here, because the outer guard is `/?*` and
                    # that needs two characters — was never cwd-RESOLVED, so its proof must not say it
                    # was. Fail closed either way; the proof text is the only thing that differs, and a
                    # proof naming a mechanism that did not run is the class this PR exists to remove.
                    # ⛔ THE FIRST DRAFT OF THIS ARM TESTED `/?*` ON A VALUE THAT HAD ALREADY FAILED `/?*`
                    # ONE LINE ABOVE, so it was DEAD and the false proof it was added to remove still
                    # shipped (cycle 7 measured it). `/*` is the pattern that matches `/`. G15x asserts
                    # this proof text, so the arm cannot go dead again without reddening.
                    /*)   PIN_PROOF="pin record $rec names '$rec_t', an absolute path this probe cannot place as written; 'cannot place it' is not 'names something else'; failed CLOSED" ;;
                    *)    PIN_PROOF="pin record $rec names '$rec_t', which this probe will not resolve against its own cwd — 'cannot place it' is not 'names something else'; failed CLOSED" ;;
                esac
                return 0 ;;
        esac
        # ⛔ THE RECORD IS NORMALISED BEFORE IT IS COMPARED (#10114 review P1). `$canon` comes from
        # `pwd -P`, but a record is taken VERBATIM — so a record spelled through a symlink never
        # matched, and only the shape backstop masked it. That is the shipped Darwin spelling
        # (`/tmp` is `/private/tmp`), and `HARNESS_PIN_DIR` is operator-settable, so a custom pin
        # root had NO coverage at all: a silent miss, and a silent miss here deletes the tree.
        rec_c="$(cd "$(dirname "$rec_t")" 2>/dev/null && pwd -P)" || rec_c=""
        [ -n "$rec_c" ] && rec_c="$rec_c/$(basename "$rec_t")"
        for _t in "$rec_t" "$rec_c"; do
            [ -n "$_t" ] || continue
            case "$_t" in
                "$canon"|"$canon"/*)
                    PIN_VERDICT="pin-tree"
                    PIN_PROOF="pin record $rec names $_t — this box EXECUTES it"
                    return 0 ;;
            esac
            case "$canon" in
                "$_t"|"$_t"/*)
                    PIN_VERDICT="pin-tree"
                    PIN_PROOF="pin record $rec names $_t — this box EXECUTES it"
                    return 0 ;;
            esac
        done
    done
    # ⛔ THE ROOT FORMS ARE INCLUDED (#10114 review P1). `<root>/harness` is ITSELF a registered
    # worktree in the legacy FLAT pin (`cloud-cell-supervisor.sh` `cmd_prune` has a branch for it),
    # and on the affected cell it was listed as one — so matching only DESCENDANTS left exactly the
    # root unguarded, and an empty clean root at main's tip is removed by rule 3.
    case "$canon" in
        */harness|*/harness/*|*/harness-next|*/harness-next/*)
            PIN_VERDICT="pin-tree-shape"
            PIN_PROOF="a checkout at or under $(dirname "$canon") — the harness pin-tree shape; a pin tree is the code this box RUNS and nothing has it as a cwd between passes"
            return 0 ;;
    esac
    return 1
}

holders_live() {
    local canon="$1" recorded="$2" sha="$3" pid seen="" n=0 cap
    HL_VERDICT=""; HL_DETAIL=""; HL_STALE=""; HL_PROOF=""
    cap=$(( $(wc -l <"${PS_OUT:-/dev/null}" 2>/dev/null || echo 0) + $(wc -l <"${CWD_OUT:-/dev/null}" 2>/dev/null || echo 0) + 4 ))
    [ "$cap" -ge 4 ] || cap=4
    # ⛐ THE CAP HAS A TEST SEAM (`REAP_WT_SCAN_CAP`) for the same reason as its venv twin: the default
    # exceeds any reachable holder count, so the exhaustion branch is unreachable in a healthy pass and
    # its POLARITY (`truncated => LIVE`, never "no holder") was unpinned — reverting it kept the suite
    # green while a truncated scan would read as unheld and the checkout deleted (review round 8, P2).
    if is_pos_int "${REAP_WT_SCAN_CAP:-}" && [ "${REAP_WT_SCAN_CAP}" -ge 1 ]; then cap="$REAP_WT_SCAN_CAP"; fi
    while pid="$(live_process_for "$canon" "$recorded" "$seen")"; do
        n=$((n + 1))
        if [ "$n" -gt "$cap" ]; then
            # ⛔ FAIL CLOSED ON EXHAUSTION (review round 3, P2): `break` fell through to `return 1`,
            # which BOTH callers read as "every holder was demoted, or there was none" — so a holder
            # the scan could not reach was reported as no holder and its checkout deleted. The
            # sibling venv reaper has always treated this as LIVE; same rule, same polarity here.
            log "STALE-SHELL-SCAN TRUNCATED at $cap holders — treating pid $pid as LIVE (fail-closed); report it"
            HL_VERDICT="live-process"; HL_DETAIL="$pid"
            HL_PROOF="proof=ps-argv:pid=$pid holds the path"; return 0
        fi
        seen="$seen $pid"
        if stale_shell_for "$pid" "$sha"; then
            HL_STALE="$HL_STALE pid=$pid(argv)"
            log "STALE-SHELL pid=$pid (argv) — an idle shell predating HEAD is not a live lane (#2721)"
            continue
        fi
        HL_VERDICT="live-process"; HL_DETAIL="$pid"
        HL_PROOF="proof=ps-argv:pid=$pid holds the path"; return 0
    done
    seen=""; n=0
    while pid="$(live_cwd_for "$canon" "$recorded" "$seen")"; do
        n=$((n + 1))
        if [ "$n" -gt "$cap" ]; then
            log "STALE-SHELL-SCAN TRUNCATED at $cap holders — treating pid $pid as LIVE (fail-closed); report it"
            HL_VERDICT="live-cwd"; HL_DETAIL="$pid"
            HL_PROOF="proof=lsof-cwd-prefix:pid=$pid has cwd inside the path"; return 0
        fi
        seen="$seen $pid"
        if stale_shell_for "$pid" "$sha"; then
            HL_STALE="$HL_STALE pid=$pid(cwd)"
            log "STALE-SHELL pid=$pid (cwd) — an idle shell predating HEAD is not a live lane (#2721)"
            continue
        fi
        HL_VERDICT="live-cwd"; HL_DETAIL="$pid"
        HL_PROOF="proof=lsof-cwd-prefix:pid=$pid has cwd inside the path"; return 0
    done
    return 1
}

# All removal classes share the cached veto and the per-head fallback.
# Leave the PR fields in classify_one for its later history rules.
open_pr_veto() {
    local branch="$1" sha="$2"
    local pr_open_row="" pr_ore=""
    pr_state=""; pr_num=""; pr_oid=""; pr_key=""; pr_other=""
    subj="head ${sha:0:12}"
    [ "$branch" != "-" ] && subj="branch ${branch#refs/heads/}"
    prnum_note=""

    # ── Step B: the FAST OPEN-PR VETO (0 historical calls) ────────────────────────────────────────
    # `pr_row_best … 1` restricts the match to OPEN rows: a CLOSED/MERGED row cached on the same branch
    # name must not mask the fact that a PR on THIS head is open. Both keys are checked — `headRefName`
    # and `headRefOid` — because a DETACHED checkout of an open PR's head has no branch name to match
    # (G14e). Include any newer OPEN rows learned by earlier per-head reads.
    if [ "$PR_APPLICABLE" = 1 ]; then
        if ! pr_open_for_head "$branch" "$sha"; then
            printf 'preserve\tpr-unverifiable\t\trule=P proof=row-store-unreadable\n'
            return 0
        fi
        if [ -n "$pr_open_row" ]; then
            pr_ore="${pr_open_row#*$'\t'}"
            case "${pr_ore%%$'\t'*}" in
                ''|*[!0-9]*) prnum_note="" ;;
                *) prnum_note=" (#${pr_ore%%$'\t'*})" ;;
            esac
            printf 'preserve\topen-pr\t\trule=P proof=gh-state %s is an open PR head%s\n' "$subj" "$prnum_note"
            return 0
        fi
    fi

    # ── Step C: a TRUNCATED open snapshot is answered PER HEAD, before Rule 3 ─────────────────────
    # Check individual heads before the ancestry shortcut whenever the initial list hit its limit.
    if [ "$PR_APPLICABLE" = 1 ] && [ "$PR_OPEN_COMPLETE" != 1 ]; then
        pr_lookup_for_head "$branch" "$sha"
        case "$pr_state" in
            "$PR_UNVERIFIED")
                # ⛔ UNVERIFIABLE IS NOT ABSENCE. A head the gate could not answer is PRESERVED with the
                # reason named: the aged rule must never see "could not ask" as "no PR", or a failed read
                # becomes a deletion of unlanded work.
                printf 'preserve\tpr-unverifiable\t\trule=6 proof=gh:per-head-unverifiable %s\n' \
                    "${pr_why:-gh-unverifiable}"
                return 0 ;;
            OPEN)
                printf 'preserve\topen-pr\t\trule=P proof=gh-state %s is an open PR head%s\n' "$subj" "$prnum_note"
                return 0 ;;
        esac
    fi
    return 1
}

classify_one() {
    local path="$1" sha="$2" branch="$3" flags="$4" now="$5"
    local canon detail crumb cverdict cpay eph="" exists=0 refs="" parent leaf proof_txt=""
    local head_ts tree_ts witness wname age_s young age_floor aged_note floor_s floor_src disp_s floor_note floor_label
    local pr_state pr_num pr_oid pr_key pr_other subj prnum_note pr_floor no_pr_proof pr_why
    local issue="" claim="absent" init_age="" wt_ts="" wt_ok=0
    local unp stash_hit _ia_st=""
    UNPUSHED_NOTE=""
    case ",$flags," in *,poison,*)  printf 'preserve\tunparseable-path\t\trule=P proof=worktree-list --porcelain record had a tab/newline in the path — abstaining (fail-closed)\n'; return 0 ;; esac
    if [ "$branch" = "BARE" ]; then printf 'preserve\tbare\t\trule=P proof=worktree-list bare repository\n'; return 0; fi
    { [ -e "$path" ] || [ -L "$path" ]; } && exists=1
    canon="$(canonicalize "$path")"

    if [ -n "$canon" ] && [ "$canon" = "$MAIN_CANON" ]; then
        printf 'preserve\tmain-checkout\t\trule=P proof=worktree-list:first-entry %s\n' "$canon"; return 0
    fi
    if [ -n "$canon" ] && is_self_or_ancestor "$canon"; then
        printf 'preserve\tself-checkout\t\trule=P proof=cwd-prefix:%s contains the reaper cwd\n' "$SELF_CWD_CANON"; return 0
    fi
    # `locked` is checked BEFORE the gone-directory branch, deliberately: git
    # itself refuses to prune a locked record, so a locked worktree whose
    # checkout has vanished is still a PRESERVE — classifying it `prunable`
    # would claim (and count) a removal git will not perform.
    #
    # EXCEPT a lock that reads `initializing` (#2033): that is git's own marker for an add that has
    # not returned yet, and a surviving one older than the floor proves the add never did — so the
    # record cannot hold work. 24 of the measured residue records were interrupted adds, and the
    # old rule preserved every one of them for ever (a partial checkout also reads `dirty`, so it was
    # preserved twice over). The lock age only DETECTS the class here: the removal decision is
    # emitted further down, AFTER the live-process / live-cwd / claim gates, because those are the
    # gates that know whether something is still using the checkout.
    case ",$flags," in
        *,locked,*)
            if [ "$exists" = 1 ]; then init_age="$(init_lock_age "$path")"; fi
            if is_pos_int "$init_age" && [ "$init_age" -ge "$REAP_WT_STALE_INIT_SECONDS" ]; then
                :   # fall through: an interrupted add, not a deliberate lock
            else
                printf 'preserve\tworktree-locked\t\trule=P proof=worktree-list:locked git worktree lock is set\n'; return 0
            fi ;;
    esac
    if [ -z "$canon" ]; then
        # `canonicalize` failing means "cannot resolve", NOT "directory gone":
        # an existing-but-inaccessible checkout must never be treated as prunable
        # (that would deregister a live worktree and could orphan a detached
        # commit). A leaf stat is NOT sufficient to tell the two apart: with an
        # untraversable ANCESTOR (permissions) or an absent mount, `[ -e ]` and
        # `[ -L ]` are both false for a checkout that is still on disk, so the
        # leaf test alone reproduced `remove / reason=prunable` +
        # `REMOVED=1` on a LIVE worktree (cycle-8 review; A9b). Absence is only
        # proven by a REACHABLE parent that genuinely lacks the leaf — anything
        # else (unresolvable parent, or a leaf that is still there) is
        # `unreadable-path`: preserve, and prune-blocked.
        if [ "$exists" = 1 ]; then
            printf 'preserve\tunreadable-path\t\trule=P proof=stat:present,realpath:failed exists but cannot be resolved (permissions?)\n'; return 0
        fi
        parent="$(canonicalize "$(dirname "$path")")"
        leaf="${path##*/}"
        if [ -z "$parent" ] || [ -e "$parent/$leaf" ] || [ -L "$parent/$leaf" ]; then
            printf 'preserve\tunreadable-path\t\trule=P proof=parent:%s lacks the leaf; cannot prove the checkout is absent (unresolvable parent: %s)\n' "${parent:-<none>}" "${parent:-<none>}"
            return 0
        fi
        refs="$(commits_survive "$sha" "$branch")"
        case "$refs" in
            remote-only-ref:*|revocable-ref:*)
                printf 'preserve\t%s\t\trule=P proof=for-each-ref --contains %s sha %s is held only by %s (checkout already gone); that ref is revocable (`fetch --prune[--prune-tags]`, `stash drop`, `bisect reset`), so pruning the record would ORPHAN it\n' "${refs%%:*}" "${sha:-?}" "${sha:-?}" "${refs#*:}"
                return 0 ;;
            '')
                printf 'preserve\tdetached-unreachable\t\trule=P proof=for-each-ref --contains %s:no-ref sha %s is on no ref (checkout already gone) — pruning the record would ORPHAN it\n' "${sha:-?}" "${sha:-?}"
                return 0 ;;
        esac
        printf 'remove\tprunable\t\trule=P proof=git-worktree-prunable(directory already absent) commits-survive-via=%s\n' "$refs"
        return 0
    fi

    # ── THE HOLDERS, EXAMINED ONE BY ONE (agent-infra#2721) ────────────────────────────────────
    # ⛔ EVERY holder is examined, not just the first, and that is load-bearing: a worktree routinely
    # holds an idle shell left over from an earlier lane AND a live lane's own process, so taking the
    # first hit decides the whole checkout from whichever pid the probe happened to list first
    # (reproduced while writing this: one stale shell masked a busy lane's shell, and the rule then
    # demoted the wrong way). A holder that IS an idle shell predating HEAD is NAMED in the log and
    # the scan moves to the next one; the other gates (clean/reachable/open-pr/age) still decide.
    # ⛔ THE SAME EVIDENCE IS CONSULTED AT REMOVAL TIME (review round 1, P3). `classify_one` decides
    # from holders that existed minutes ago on a big box, so a demoted shell that got a child in the
    # meantime — i.e. started working again — must be able to STOP the removal, not just have been
    # right once. `holders_live` is shared by both call sites for exactly that reason.
    # The row keeps main's `rule=1 proof=…` convention: `holders_live` names the evidence it returned
    # (ps-argv or lsof-cwd-prefix), so a reader can tell which probe convicted the holder.
    # A demoted holder is carried into the row, so a reader can see WHY a checkout that looked live
    # was reclaimed — and can tell a genuine idle-shell demotion from a lane that was still working.
    local stale_txt=""
    if holders_live "$canon" "$path" "$sha"; then
        printf 'preserve\t%s\t\trule=1 %s\n' "$HL_VERDICT" "$HL_PROOF"; return 0
    fi
    [ -n "$HL_STALE" ] && stale_txt="stale-shell:$HL_STALE"

    # ── THE PIN TREE OUTRANKS EVERY REMOVAL RULE THAT CAN FIRE ON AN EXISTING TREE (#10114) ──────
    # Placed HERE, with the other vetoes and before rule 3, because the reason it must run first is
    # the one that failed: a pin tree is ALWAYS an ancestor of main, so rule 3 fires on it every
    # single pass unless something says what it is. See `pin_tree_match` for the measurement.
    # ⛔ NOT "EVERY REMOVAL RULE" WITHOUT THAT QUALIFIER: this function already emitted one `remove`
    # row above (the `prunable` arm, reachable only when `canonicalize` came back EMPTY because the
    # directory is already absent). That arm cannot destroy a pin tree — there are no bytes left to
    # destroy — but a claim it contradicts is a claim a reader has to reconcile, so it is stated here.
    if pin_tree_match "$canon"; then
        printf 'preserve\t%s\t\trule=P %s\n' "$PIN_VERDICT" "$PIN_PROOF"
        return 0
    fi

    # ── the issue this record belongs to, and whether the fleet says it is IN FLIGHT (#2033) ──
    # A record created seconds ago by a dispatch is clean, 0 commits ahead and lane-owned: without
    # this veto it is a ghost by every datum below. LIVE is the only answer that needs to be read as
    # a preserve for EVERY class; `unknown` is applied only where a class would otherwise REMOVE a
    # lane-owned record (below), so an unreadable registry cannot change any pre-existing verdict.
    issue="$(lane_issue_of "$branch")"
    if [ -n "$issue" ]; then
        claim="$(claim_verdict "$issue")"
        if [ "$claim" = "live" ]; then
            printf 'preserve\tlive-claim\t\tissue #%s is claimed live on origin (%s/issue-%s) — in flight, not residue\n' \
                "$issue" "$REAP_WT_CLAIM_NS" "$issue"
            return 0
        fi
    fi
    if is_pos_int "$init_age" && [ "$init_age" -ge "$REAP_WT_STALE_INIT_SECONDS" ]; then
        # An interrupted add. It cannot hold work (the add never returned), so the clean gate is not
        # consulted at all — a partial checkout reads `dirty` for every file git had not written yet.
        refs="$(commits_survive "$sha" "$branch")"
        # ⛔ `case`, NOT `[ "$refs" != branch-retained:* ]` (#2102 review P3): `test`'s `!=` is a
        # LITERAL compare, so that form let every real `branch-retained:<name>` fall into the preserve
        # arm and the allowance never applied — an interrupted add whose branch still retained commits
        # was preserved for ever, on the one path that names it.
        case "$refs" in
            merged|branch-retained:*) : ;;
            *) printf 'preserve\tinterrupted-add-unreachable\t\tlock=initializing age=%ss but the HEAD commit is not provably on main (refs=%s) — kept\n' "$init_age" "${refs:-none}"
               return 0 ;;
        esac
        if [ "$claim" = "unknown" ]; then
            printf 'preserve\tclaim-unverified\t\tthe claim registry is unreadable and issue #%s could be in flight — abstaining (fail-closed)\n' "${issue:-?}"
            return 0
        fi
        # ⛔ #2541's ABSTENTION PAIR RUNS ON THIS CLASS TOO (the merge's rule: a lane-residue class may
        # never remove a checkout that a safety gate would preserve). `landing-proved=0` is the HONEST
        # value: the surviving refs above only promise the commits are RETAINED on a branch, which is
        # not the same claim as "landed on main" — so the unpushed arm is allowed to fail closed here.
        # A stash the register names for this branch is parked lane work, and it outranks the class.
        # ⛔ THE `refs=merged` HALF IS NAMED ON THE LIST (review round 7, PR #3881). The rule stated at
        # the top of this file is "0-commits-ahead lane residue, past its class floor, that this pass
        # could not release is ON THE LIST", and an interrupted add is not released by anything: the
        # stash entry that withheld it is re-read by `stranded_stash_for` on every later pass. It was
        # the ONE lane-residue arm that neither released nor listed a withheld record, so a pass that
        # left the issue un-dispatchable printed `stalled=0` — the false "all clear" the list exists
        # to prevent. ⛔ ROUND 3's JUDGEMENT IS NOT REVERSED: `branch-retained:*` still holds commits,
        # so it is not 0-ahead residue and gets no token; only `merged` (the tip is an ancestor of
        # main) is named. Both fields are SECONDS here because `init_age` already is and so is this
        # class's floor (`REAP_WT_STALE_INIT_SECONDS`) — see `stalled_tok` for why the unit is not
        # rounded into hours.
        #
        # `_ia_st` is DECLARED (and emptied) with the other locals at the top of this function, because
        # `abstain_gate` is called with it UNCONDITIONALLY below — a `set -u` bang there is what a local
        # declaration prevents. It is assigned exactly once, on the `refs=merged` half only.
        # ⛔ LANE-GATED, LIKE EVERY SIBLING (review, PR #3881 round 9). `refs=merged` alone is NOT the
        # list's class: the header scopes it to "0-commits-ahead LANE residue" and the legend says each
        # row "names the ISSUE its branch holds out of dispatch", while this arm is entered from
        # `init_lock_age` alone (no branch-shape test above it). Without the gate an interrupted
        # `worktree add` on any branch at all — a `topic/foo` checkout whose register holds a stash
        # naming it — was published as `stalled=1 class=interrupted-add issue=? …` under a header
        # reading "the 0-commits-ahead lane class". The FOUR sibling emitters all gate (unarmed dirty,
        # armed abandoned-wip, ignored-artifact, ghost-zero-ahead), so this was the one gap — five
        # emitters in total once this one is counted.
        # No verdict changes: the record is preserved either way, it is simply no longer NAMED as a
        # lane's residue when it is not a lane branch.
        if [ "$refs" = merged ] && is_lane_branch "$branch"; then
            _ia_st="$(stalled_tok interrupted-add "$issue" "${init_age}s" \
                "${REAP_WT_STALE_INIT_SECONDS}s" withheld-by-abstention)"
        fi
        abstain_gate "$path" "$branch" "$refs" 0 "$_ia_st" && return 0
        open_pr_veto "$branch" "$sha" && return 0
        printf 'remove\tinterrupted-add\t%s\trule=L lock=initializing age=%ss refs=%s claim=%s — an add that never returned; nothing was materialised into it\n' \
            "" "$init_age" "$refs" "$claim"
        return 0
    fi

    # ── RULE 7's witnesses, computed BEFORE any removal rule can act ─────
    # ⛔ MOVED AHEAD OF `clean_gate` (#2033): the dirty arm below needs the checkout's AGE to decide
    # `abandoned-wip`, and main's comment already requires these witnesses before any removal rule
    # fires. Two independent watchdosed reads, so moving them earlier changes no verdict.
    # A hung commit-graph read must not wedge the pass: the budget is only
    # checked between records, so this probe is watchdosed and a failure is
    # `unreadable-head` (PRESERVE).
    if ! run_bounded "$REAP_WT_GIT_TIMEOUT" "$GIT_OUT" \
        "$GIT_BIN" -C "$REPO_CANON" log -1 --format=%ct "$sha"; then
        printf 'preserve\tunreadable-head\t\trule=P proof=git log -1 --format=%%ct %s:probe-failed cannot date HEAD %s\n' "${sha:-?}" "${sha:-?}"
        return 0
    fi
    head_ts="$(head -1 "$GIT_OUT" 2>/dev/null)"
    case "$head_ts" in
        ''|*[!0-9]*) printf 'preserve\tunreadable-head\t\trule=P proof=git log -1 --format=%%ct %s:unparseable cannot date HEAD %s\n' "${sha:-?}" "${sha:-?}"; return 0 ;;
    esac
    # The checkout's OWN ctime is the second witness (path_ctime): a checkout
    # created minutes ago from an hours-old main has an hours-old HEAD, so the
    # commit date alone does not measure the tree's age. The YOUNGER of the two
    # decides, because "young" is the safe direction. A timestamp in the FUTURE
    # of the pass clock cannot witness age (it would make every checkout
    # infinitely young, and the reaper would then reclaim nothing at all), so it
    # is ignored rather than trusted.
    # ⛔ THIS IS ALSO THE DATUM THE TWO NEW HOUR-FLOORS READ (#2102 review §4). Both lane-residue
    # floors used to read the HEAD COMMIT's date, which for a `refs=merged` record IS the base
    # commit's date — so a checkout created seconds ago from an old main inherited main's age and the
    # floor could never fire. `age_s` is the younger of the commit date and the checkout's own ctime,
    # which is what "how long has this checkout existed" actually needs.
    witness="$head_ts"; wname="head-commit"
    tree_ts="$(path_ctime "$path")"
    case "$tree_ts" in
        ''|*[!0-9]*) : ;;
        *) if [ "$tree_ts" -le "$now" ] && [ "$tree_ts" -gt "$witness" ]; then
               witness="$tree_ts"; wname="worktree-ctime"
           fi ;;
    esac
    age_s="$((now - witness))"
    young=0
    [ "$age_s" -lt "$((REAP_WT_MIN_AGE_MINUTES * 60))" ] && young=1

    # ⛔ AND THE RECORD'S OWN AGE, for the two LANE-RESIDUE floors only (agent-infra#2102 review §4).
    # `age_s` above is main's rule-7 witness (the younger of the HEAD COMMIT date and the checkout's
    # ctime). Both new classes require `refs=merged`, i.e. the tip IS the base commit, so the COMMIT
    # half of that witness is `main`'s tip age — a checkout created ten seconds ago inherits it, and on
    # any repo whose main tip is older than 2 h (ghost) or 24 h (wip) the floor could NEVER fire. The
    # datum those floors were written to bound is the RECORD's own age, and `wt_created_ts` reads the
    # admin record `<common>/.git/worktrees/<name>` — created by `worktree add` and by nothing else, so
    # it does not move when the checkout root is chmod-ed the way a directory ctime does. An unreadable
    # or FUTURE record age is `wt_ok=0`, and both arms then PRESERVE rather than reap on the wrong datum.
    wt_ts="$(wt_created_ts "$path")" || wt_ts=""
    if is_pos_int "$wt_ts"; then wt_ok=1; fi

    crumb="$(clean_gate "$path")"
    cverdict="${crumb%%$'\t'*}"
    cpay="${crumb#*$'\t'}"
    case "$cverdict" in
        clean) eph="$cpay" ;;
        dirty)
            # ── STALLED (#2179): 0-commits-ahead LANE residue this pass cannot release ───────────
            # This arm exists because the class was INVISIBLE: with `--reap-abandoned-wip` unarmed
            # (the shipped default, and what the sweep wrapper runs) a dirty, 0-commits-ahead,
            # lane-owned record fell through to the generic rule-2 preserve below, which carries no
            # AGE, no CLASS and no ISSUE — so the record held its issue out of dispatch for ever and
            # the pass reported nothing an operator could act on. `refs=merged` IS the 0-ahead test
            # (the tip is an ancestor of the main ref), i.e. the branch holds no commit main does not.
            # ⛔ IT CHANGES NO VERDICT — the row is `preserve` before and after, and it is placed
            # BEFORE the opt-in arm so the armed path's own rows (removal, its floors, its abstentions)
            # are untouched. It only NAMES the class and the reason it cannot move.
            if [ "$REAP_WT_WIP" != 1 ] && is_lane_branch "$branch" \
                    && [ "$(commits_survive "$sha" "$branch")" = "merged" ]; then
                # ⛔ AN UNREADABLE REGISTRY IS NEVER STALLED RESIDUE — NOT IN THIS ARM EITHER
                # (review round 6, PR #3881). This was the ONE lane-residue arm that never consulted
                # `claim`: on a pass whose registry probe failed (`CLAIMS_STATE=unavailable`, logged
                # as `CLAIMS abstain this pass` by the run loop) `claim_verdict` answers `unknown` for
                # every issue, so the `claim=live` early return above cannot fire and EVERY dirty
                # 0-ahead lane record — including one a live lease actually holds — was published on
                # the list with `why=opt-in-off`. The next pass re-reads the registry and those rows
                # vanish, which is the flapping the header forbids. Same preserve the ARMED arm takes:
                # the state is NAMED, and no token is emitted.
                if [ "$claim" = "unknown" ]; then
                    printf 'preserve\tclaim-unverified\t\tthe claim registry is unreadable and issue #%s could be in flight — abstaining (fail-closed)\n' "${issue:-?}"
                    return 0
                fi
                # ⛔ A RECORD THAT CANNOT BE DATED CANNOT BE "PAST ITS FLOOR" (review round 2,
                # PR #3881): listing it would state a floor that was never applied. The row names
                # the state; the class is preserved exactly as before.
                # ⟳ The `_st_age="?"` assignment that used to sit ABOVE this guard was DEAD (review
                # round 7, PR #3881): every path that reaches the emitter reassigns it below, so it
                # was an initialiser that read like a guard.
                if [ "$wt_ok" != 1 ]; then
                    printf 'preserve\tdirty\t\trule=2 proof=git-status --porcelain %s (cannot date the checkout, so the %sh abandoned-wip floor cannot be applied)\n' \
                        "$cpay" "$REAP_WT_WIP_AGE_HOURS"
                    return 0
                fi
                # ⛔ `wt_ok` IS PROVEN HERE — the `!= 1` early return above is the only path that
                # reaches this line with an undated checkout, so there is no second guard to write
                # and none to leave behind: an `if [ "$wt_ok" = 1 ]` (or a bare `if :`) wrapper here
                # reads as a floor guard while testing nothing (review round 3, PR #3881).
                _st_age="$(age_h_ceil "$now" "$wt_ts")"
                # ⛔ THE CLASS FLOOR STILL APPLIES WITH THE SWITCH OFF (review, PR #3881). It is
                # what covers `worktree add` -> first commit: without it a lane's FIRST uncommitted
                # edit (0 commits, dirty, no live claim) was published as stale residue on the very
                # next sweep, and #2179 §Required 2 scopes the list to records PAST their floor for
                # exactly that reason. What the switch changes is the CONSEQUENCE of reaching the
                # floor — releasable (armed) vs REVIEWABLE (unarmed), which `why=opt-in-off` says.
                if [ "$((now - wt_ts))" -le "$((REAP_WT_WIP_AGE_HOURS * 3600))" ]; then
                    printf 'preserve\tdirty\t\trule=2 proof=git-status --porcelain %s (inside the %sh abandoned-wip floor; nothing to review yet)\n' \
                        "$cpay" "$REAP_WT_WIP_AGE_HOURS"
                    return 0
                fi
                printf 'preserve\tdirty\t\trule=2 proof=git-status --porcelain %s %s\n' "$cpay" \
                    "$(stalled_tok abandoned-wip "$issue" "${_st_age}h" "${REAP_WT_WIP_AGE_HOURS}h" opt-in-off)"
                return 0
            fi
            # ── abandoned WIP, OPT-IN (#2033): 0 commits ahead, dirty, lane-owned ──────────────
            # 24 of these were measured in one repo: a lane that never made its first commit, so the
            # ONLY copy of its work is this working tree. A normal pass PRESERVES it (`dirty` is rule
            # 2 above), and it is only ever removed when an operator armed `--reap-abandoned-wip` —
            # and even then the removal is gated on a VERIFIED backup (`backup_before_removal`, which
            # the run loop runs BEFORE `remove_one_forced`). Nothing here is default behaviour.
            if [ "$REAP_WT_WIP" = 1 ] && is_lane_branch "$branch"; then
                if [ "$claim" = "unknown" ]; then
                    # ⛔ NOT ON THE STALLED LIST (review round 2, PR #3881): this gate runs before the
                    # class-floor test below, and `claims_load` re-reads the registry every pass — so
                    # both the "past its floor" qualifier and the "no later pass can resolve it" test
                    # fail here. Nothing is emitted but the abstention itself.
                    printf 'preserve\tclaim-unverified\t\tthe claim registry is unreadable and issue #%s could be in flight — abstaining (fail-closed)\n' "${issue:-?}"
                    return 0
                fi
                refs="$(commits_survive "$sha" "$branch")"
                case "$refs" in
                    merged) : ;;
                    *)
                        # Commits exist that main does not have: the tree is dirty AND the branch
                        # holds work. That is not residue, it is a lane mid-flight. Preserve, as before.
                        printf 'preserve\tdirty\t\trule=2 proof=git-status --porcelain %s (and refs=%s: the branch holds commits)\n' "$cpay" "$refs"
                        return 0 ;;
                esac
                if [ "$wt_ok" != 1 ]; then
                    # The floor exists to protect a checkout someone may still be working in. If the
                    # CHECKOUT's age cannot be read, that floor cannot be applied — abstain rather than
                    # reap on the base commit's date, which is what made the floor decorative.
                    # ⛔ NOT LISTED (review round 2, PR #3881): the token would print a floor for a
                    # record whose age could not be read, i.e. a bound that cannot be applied to it.
                    printf 'preserve\tunreadable-worktree-age\t\trule=P cannot date the checkout at %s (REAP_WT_WIP_AGE_HOURS cannot be applied)\n' "$path"
                    return 0
                fi
                if [ "$((now - wt_ts))" -le "$((REAP_WT_WIP_AGE_HOURS * 3600))" ]; then
                    printf 'preserve\ttoo-recent\t\trule=P WIP age %sh ≤ %sh (REAP_WT_WIP_AGE_HOURS) witness=worktree-record\n' \
                        "$(((now - wt_ts) / 3600))" "$REAP_WT_WIP_AGE_HOURS"
                    return 0
                fi
                # ⛔ #2541's ABSTENTION PAIR RUNS HERE (merge of #2033 × #2541): the class is "dirty,
                # 0 ahead, lane-owned, old", and a stash naming this branch is exactly the parked work
                # the dirty tree cannot show. `landing-proved=1` — the `refs=merged` case above is an
                # ancestry proof for THIS head, the same exemption rule 3 takes on the same datum.
                abstain_gate "$path" "$branch" "$refs" 1 "$(stalled_tok abandoned-wip "$issue" "$(age_h_ceil "$now" "$wt_ts")h" "${REAP_WT_WIP_AGE_HOURS}h" withheld-by-abstention)" && return 0
                open_pr_veto "$branch" "$sha" && return 0
                printf 'remove\tabandoned-wip\t%s\trule=L refs=merged dirty=%s age=%sh claim=%s witness=worktree-record backup=required\n' \
                    "$cpay" "$(((now - wt_ts) / 3600))" "$claim"
                return 0
            fi
            printf 'preserve\tdirty\t\trule=2 proof=git-status --porcelain %s\n' "$cpay"; return 0 ;;
        ignored-artifact)
            # ⛔ THIS ARM IS THE OTHER WAY A RECORD IS BLOCKED FOR EVER, SO IT IS NAMED TOO (review
            # round 5, PR #3881). `rule=2` preserves this class on EVERY pass and NO flag moves it
            # (`--reap-abandoned-wip` only enters the DIRTY case above), so a 0-commits-ahead lane
            # record whose tree holds non-regenerable ignored data blocks its issue indefinitely while
            # the row reads as routine — and `clean_gate`'s own measurement records
            # `ignored-artifact` as the largest preserve bucket in a real pass (`:876-880`).
            # ⛔ IT CHANGES NO VERDICT: the row is `preserve` on both paths; only the detail gains the
            # token. The gates ARE the abandoned-wip arm's — 0 commits ahead (`refs=merged` is the
            # test), lane-owned, past a floor — plus round 2's rule that a TRANSIENT unreadable probe
            # (`claim=unknown`) is resolved by the next pass and so is never listed. The floor is the
            # WIP one, not the 2 h ghost floor: the files this class holds are NOT regenerable, so it
            # is the data-holding class, and it is never auto-released (owner decision, #2179).
            if [ "$claim" != "unknown" ] && is_lane_branch "$branch" && [ "$wt_ok" = 1 ] \
                    && [ "$((now - wt_ts))" -gt "$((REAP_WT_WIP_AGE_HOURS * 3600))" ] \
                    && [ "$(commits_survive "$sha" "$branch")" = "merged" ]; then
                printf 'preserve\tignored-artifact\t\trule=2 proof=git-status --ignored %s %s\n' "$cpay" \
                    "$(stalled_tok ignored-artifact "$issue" "$(age_h_ceil "$now" "$wt_ts")h" "${REAP_WT_WIP_AGE_HOURS}h" ignored-data-held)"
                return 0
            fi
            printf 'preserve\tignored-artifact\t\trule=2 proof=git-status --ignored %s\n' "$cpay"; return 0 ;;
        status-timeout)   printf 'preserve\tstatus-timeout\t\trule=2 proof=git-status:timeout %s\n' "$cpay"; return 0 ;;
        *)                printf 'preserve\tstatus-error\t\trule=2 proof=git-status:error %s\n' "$cpay"; return 0 ;;
    esac

    # ── RULES 4/5/6: PR state, asked in the order that costs the least and risks nothing ────────────
    # The branch name is the natural key; a DETACHED head has none, so its commit sha is matched
    # against the PR's headRefOid instead. That is what makes a squash-merged checkout provable at all:
    # after a squash the branch head is NOT an ancestor of main, and the PR is the only durable record
    # that the work landed. `PR_APPLICABLE=0` (no GitHub origin) means these rules cannot be evaluated
    # and the pre-existing aged policy decides — never rule 6, which would be a claim about a state
    # nobody read.
    #
    # ⛔ THE ORDER IS THE FIX (#4371). The gate used to ask GitHub for the whole repo's PR history
    # BEFORE it looked at `commits_survive`, so every ancestor-of-main checkout — the overwhelming
    # majority, and the class that needs NO network at all — was paid for by an $O(total PRs) read, and
    # on a repo past its bound the read failed before any verdict could be reached. Now:
    #   Step B  the complete `--state open` snapshot vetoes, from the cache, with 0 API calls;
    #   Step C  a TRUNCATED open snapshot is replaced by a per-head read HERE — before Rule 3 — so an
    #           ancestor can never route around an open-PR veto we could not see;
    #   Step D  `commits_survive` (local git) answers the survival question;
    #   Step E  the age floor;
    #   Step F  Rule 3 (`refs=merged`) reclaims with 0 historical PR calls;
    #   Step G  ONLY a clean, non-ancestor candidate pays for history, and exactly once per head;
    #   Step H  the revocable-ref gate (it needs `pr_state`, so it runs after G).
    open_pr_veto "$branch" "$sha" && return 0
    refs="$(commits_survive "$sha" "$branch" 1)"

    # ── THE AGE FLOOR, computed ONCE before any removal rule can act.
    # Three inputs, in this order (#1095, #2354, #2721):
    #   1. a MERGED head (an ancestor of MAIN_REF) needs no review floor at all;
    #   2. PATCH-EQUIVALENCE to MAIN_REF (`git cherry`, #2354) is the squash signal
    #      and lifts the floor exactly like `merged`. It is NOT a survival proof —
    #      see the ⛔ block in the header — so it never appears in `refs=`;
    #   3. a LANE SCRATCH checkout (`wt-*` / `cell-wt-*`) is a throwaway dir, so its
    #      floor is CAPPED at REAP_WT_SCRATCH_AGE_DAYS. The cap only ever LOWERS.
    #   4. RULE D — a CLEAN, holder-free, non-open-PR checkout is DISPOSABLE, so its floor is the
    #      short cooldown REAP_WT_DISPOSABLE_AGE_MINUTES instead of the 7-day abandonment proxy.
    #      It applies ONLY where input 1/2 did not already decide the floor: a MERGED or
    #      patch-equivalent head keeps its own (deliberate, 0-day) floor untouched.
    # `too-young` (rule 7) is a separate, harder minimum applied on top.
    age_floor="$REAP_WT_AGED_DAYS"
    floor_src=aged
    case "$refs" in
        merged) age_floor="$REAP_WT_MERGED_AGE_DAYS"; floor_src=merged ;;
        *)
            if patch_equivalent "$sha"; then
                age_floor="$REAP_WT_MERGED_AGE_DAYS"
                floor_src=merged
                log "CLASSIFY patch-equivalent $path head=$sha"
            fi ;;
    esac
    if [ "$REAP_WT_SCRATCH_AGE_DAYS" -lt "$age_floor" ] && is_scratch_path "$path"; then
        age_floor="$REAP_WT_SCRATCH_AGE_DAYS"
        floor_src=scratch
    fi
    # ── RULE D, applied as a FLOOR in SECONDS so the day-dials and the minute-dial compare in one
    # unit. `floor_s=0` still means "no floor", exactly as `age_floor=0` did — and a floor of 0
    # CANNOT BE LOWERED, so an armed RULE D is INERT on a `REAP_WT_AGED_DAYS=0` box rather than
    # RAISING a 12 h cooldown onto it. (The `-eq 0` disjunct that used to open this test did exactly
    # that: on the box that chose the MOST aggressive age setting it silently produced the opposite
    # policy for eleven hours of every day — the "reaper reclaims nothing" class this rule exists to
    # end. #3888 review F2.)
    # `floor_src` is the gate that keeps RULE D off a MERGED / PATCH-EQUIVALENT head and off a LANE
    # SCRATCH checkout: both already set a floor of their own, and this rule never RE-decides one.
    floor_s=$((age_floor * 86400))
    disp_s=0
    if [ "$floor_src" = aged ] && [ "$REAP_WT_DISPOSABLE_AGE_MINUTES" -gt 0 ]; then
        disp_s=$((REAP_WT_DISPOSABLE_AGE_MINUTES * 60))
        if [ "$disp_s" -lt "$floor_s" ]; then floor_s="$disp_s"; else disp_s=0; fi
    fi
    # The row marker that makes the policy LEGIBLE after the fact: which floor decided this row, and
    # which rule set it. A removal that cites a floor the operator did not expect is the whole
    # complaint this change answers, so the number is on the row, not only in this comment.
    floor_note=" floor=$((floor_s / 60))m($( [ "$disp_s" -gt 0 ] && printf 'ruleD' || printf "$floor_src" ))"
    # The removal row's `proof=` label follows the marker. A row the cooldown decided must not label
    # itself `aged-floor(…)` while its own marker says `ruleD` — two names for one decision is how a
    # reader stops trusting either.
    floor_label=aged-floor
    [ "$disp_s" -gt 0 ] && floor_label=disposable-floor

    # ── rule=P, THE OPEN-PR VETO, has already run: Step B answered it from the complete open snapshot
    # (0 API calls) and Step D answered it per head whenever that snapshot was truncated. Nothing is
    # re-checked here on purpose — a second, differently-shaped veto at this point is how the two copies
    # drift, and the one that would drift silently is the one that deletes live work.
    # The REVOCABLE-REF gate (rule=P for `remote-only-ref:`/`revocable-ref:`) is now Step H, after Step G:
    # it needs `pr_state`, and only a non-ancestor can reach it.

    # ── RULE 3: the commit is already in origin/main ──────────────────────
    # The strongest proof there is: a commit contained in main cannot be lost,
    # whatever else the checkout holds. Fired 31 times on cell-1 (511 MB ->
    # 8.6 GB) against trees logged `no upstream` for most of a day.
    if [ "$refs" = "merged" ]; then
        # ⛔ THE PROOF IS RETAKEN, not re-derived from the inputs: with a resolved remote main the
        # ancestry was proved against THAT oid, and `${MAIN_REF}` (the local cache) can be stale — so a
        # row printing `... ${MAIN_REF}=0` would cite a command that returns 1. See ancestry_proof_text.
        proof_txt="$(ancestry_proof_text "$sha")"
        if [ -z "$proof_txt" ]; then
            # ⛔ `rule=P`, NOT `rule=3`: rule 3 is a REMOVE in the table, and printing a KEEP row as
            # `rule=3` makes `grep 'rule=3'` report preserves as removals — the mirror of the defect the
            # rule-6 preserve row already carries a ⛔ for (#2756 review, P2). The suppressed rule is
            # named in words so the row still says which decision it aborted.
            printf 'preserve\tmain-proof-vanished\t\trule=P would-remove=3 the ancestry proof that put this row in the removal path does NOT reproduce now (tried %s then %s) — a proof that cannot be retaken removes nothing\n' \
                "${RESOLVED_MAIN:-<no-resolved-main>}" "${MAIN_REF:-<no-main-ref>}"
            return 0
        fi
        # ── LANE GHOST (#2033): a clean, 0-commits-ahead LANE branch — residue by construction ──
        # `refs=merged` IS the 0-ahead test (the tip is an ancestor of the main ref), so no extra probe
        # is needed. This record is what the collision pre-flight reads, and removing the checkout while
        # RETAINING the branch — the old behaviour — left the issue undispatchable for ever. It keeps a
        # short floor of its OWN (hours, not the days that made the block permanent), because the whole
        # point is that the block stops recurring, and it is only a ghost when nothing outside this
        # script says the issue is in flight (the claim veto above, which abstains when unreadable).
        # The generic merged floor below is deliberately BYPASSED for this class and only this class:
        # a non-lane branch keeps the operator's full cooldown, so this widens nothing else.
        if is_lane_branch "$branch"; then
            if [ "$claim" = "unknown" ]; then
                # ⛔ NOT ON THE STALLED LIST (review round 2, PR #3881), and two reasons that both
                # matter: (a) this gate runs BEFORE the class-floor test below, so listing here would
                # publish a record that is INSIDE its floor — the qualifier the list is built on; and
                # (b) `claims_load` re-reads the registry at the TOP OF EVERY PASS, so an unreadable
                # registry is resolved by the next sweep with no operator action. A stalled entry is
                # by definition a state no later pass can resolve, and this is not one.
                printf 'preserve\tclaim-unverified\t\tthe claim registry is unreadable and issue #%s could be in flight — abstaining (fail-closed)\n' "${issue:-?}"
                return 0
            fi
            if [ "$wt_ok" != 1 ]; then
                # Same fail-closed rule as abandoned-wip: the ghost floor is the ONLY thing separating a
                # dispatch that started seconds ago from residue, so it must be applied on the
                # checkout's own age or not at all.
                # ⛔ NOT LISTED, and the same two reasons as the claim gate above: it runs before the
                # floor test, and it prints a floor for a record whose age could not be read — i.e. a
                # bound that cannot be applied to it. The row already NAMES the state.
                printf 'preserve\tunreadable-worktree-age\t\trule=P cannot date the checkout at %s (REAP_WT_GHOST_AGE_HOURS cannot be applied)\n' "$path"
                return 0
            fi
            if [ "$((now - wt_ts))" -le "$((REAP_WT_GHOST_AGE_HOURS * 3600))" ]; then
                printf 'preserve\ttoo-recent\t\trule=P ghost age %sh ≤ %sh (REAP_WT_GHOST_AGE_HOURS) witness=worktree-record proof=%s\n' \
                    "$(((now - wt_ts) / 3600))" "$REAP_WT_GHOST_AGE_HOURS" "$proof_txt"
                return 0
            fi
            if [ "$young" = 1 ]; then
                printf 'preserve\ttoo-young\t\trule=7 age=%sm < %sm (witness=%s) proof=%s\n' "$((age_s / 60))" "$REAP_WT_MIN_AGE_MINUTES" "$wname" "$proof_txt"
                return 0
            fi
            # ⛔ #2541's ABSTENTION PAIR RUNS BEFORE THIS REMOVAL (merge of #2033 × #2541), and the
            # order matters: the ghost class deletes the CHECKOUT **and** its 0-ahead branch ref, so a
            # stash the register names for that branch must be able to stop it. `landing-proved=1` is
            # exactly rule 3's exemption — `refs=merged` above is an ancestry proof for this head.
            abstain_gate "$path" "$branch" "$refs" 1 "$(stalled_tok ghost-zero-ahead "$issue" "$(age_h_ceil "$now" "$wt_ts")h" "${REAP_WT_GHOST_AGE_HOURS}h" withheld-by-abstention)" && return 0
            log "CLASSIFY ghost $path issue=${issue:-?} claim=$claim age=$(((now - wt_ts) / 3600))h ghost_floor=${REAP_WT_GHOST_AGE_HOURS}h"
            printf 'remove\tghost-zero-ahead\t%s\trule=L refs=merged proof=%s ghost=lane-branch:%s claim=%s age=%sh witness=worktree-record clean=disposable-only unref=%s,no-open-pr delete_lane_branch=yes\n' \
                "$eph" "$proof_txt" "${issue:-?}" "$claim" "$(((now - wt_ts) / 3600))" "${stale_txt:-no-proc}"
            return 0
        fi
        # `age_floor` already carries the merged floor (computed above).
        # A floor of 0 means "no floor", not "younger than one second": with the
        # ctime witness a checkout can be 0 seconds old, and `age <= 0` would
        # then report the degenerate floor instead of rule 7.
        if [ "$floor_s" -gt 0 ] && [ "$age_s" -le "$floor_s" ]; then
            printf 'preserve\ttoo-recent\t\trule=P age %sd ≤ %sd (merged floor) proof=%s%s\n' "$((age_s / 86400))" "$age_floor" "$proof_txt" "$floor_note"
            return 0
        fi
        if [ "$young" = 1 ]; then
            printf 'preserve\ttoo-young\t\trule=7 age=%sm < %sm (witness=%s) proof=%s\n' "$((age_s / 60))" "$REAP_WT_MIN_AGE_MINUTES" "$wname" "$proof_txt"
            return 0
        fi
        log "CLASSIFY merged-age-floor $path head_age=$((age_s / 86400))d merged_floor=${age_floor}d"
        # #2541: the two abstention gates outrank the REMOVAL, never the rule row.
        # landing-proved=1 here: ancestry to MAIN_REF is proof for this exact head.
        abstain_gate "$path" "$branch" "$refs" 1 && return 0
        printf 'remove\treclaimable\t%s\trule=3 refs=merged proof=%s age=%sm clean=disposable-only unref=%s,no-open-pr%s%s\n' \
            "$eph" "$proof_txt" "$((age_s / 60))" "${stale_txt:-no-proc}" "${UNPUSHED_NOTE:-}" "$floor_note"
        return 0
    fi

    # ── Step G: SELECTIVE HISTORICAL LOOKUP — only what git could not answer ──────────────────────
    # Rule 3 returned already for every ancestor of main, so this point is reached only by a head that
    # is NOT proved landed by ancestry: a squash merge (Rule 4), a closed PR (Rule 5), no PR at all
    # (Rule 6), or a revocable-ref checkout needing the `:4983` waiver. That is the only class that
    # needs history, and each head in it is asked exactly once per pass (PR_SEEN_FILE memoises both
    # answers and failures), so the pass costs $O(open + non-ancestor) rather than $O(total PRs).
    if [ "$refs" != "merged" ] && [ "$PR_APPLICABLE" = 1 ] && [ "$PR_OPEN_COMPLETE" = 1 ]; then
        pr_lookup_for_head "$branch" "$sha"
        case "$pr_state" in
            "$PR_UNVERIFIED")
                printf 'preserve\tpr-unverifiable\t\trule=6 proof=gh:per-head-unverifiable %s\n' \
                    "${pr_why:-gh-unverifiable}"
                return 0 ;;
            OPEN)
                # ⛔ DEFENCE IN DEPTH: a PR opened BETWEEN the pass-start snapshot and this record. The
                # window is now <1 s instead of ~83 s, but "nearly impossible" is not a safety argument
                # for a program that deletes worktrees, and the answer is already in hand.
                printf 'preserve\topen-pr\t\trule=P proof=gh-state %s is an open PR head%s\n' "$subj" "$prnum_note"
                return 0 ;;
        esac
    fi

    # ── Step H: the REVOCABLE-REF gate (formerly rule=P, before Rule 3) ───────────────────────────
    # A revocable ref is not a survival mechanism (F3/#1104). A MERGED PR IS one — GitHub durably holds
    # the commit's head sha — but ONLY when that PR's head IS this commit: a reused branch name can
    # match a PR for older work whose sha GitHub holds and THIS checkout's does not (#2756 review, P0).
    # The oid equality is the whole warrant. It runs AFTER Step G because that equality is `pr_state`,
    # and Step G is the only thing that can supply it for a revocable-ref checkout.
    case "$refs" in
        remote-only-ref:*|revocable-ref:*)
            if [ "$pr_state" != "MERGED" ] || [ "$pr_oid" != "$sha" ]; then
                printf 'preserve\t%s\t\trule=P proof=for-each-ref --contains %s sha %s is held only by %s — that ref is revocable (`fetch --prune[--prune-tags]`, `stash drop`, `bisect reset`); removing the checkout would then ORPHAN it\n' "${refs%%:*}" "${sha:-?}" "${sha:-?}" "${refs#*:}"
                return 0
            fi ;;
    esac

    # ── RULE 4: a MERGED PR for this head, whatever the merge strategy ────
    # Squash merges are the reason this rule exists: the branch head is a
    # non-ancestor of main even though the work is fully landed, so rule 3 can
    # never fire for that class and PR state is the only proof available.
    if [ "$pr_state" = "MERGED" ] && [ "$pr_oid" = "$sha" ]; then
        # The operator's merged cooldown governs here too (#2756 review, P1):
        # REAP_WT_MERGED_AGE_DAYS is the floor for BOTH landed classes, and the
        # scratch cap may only lower it. A PR-merged head is a STRONGER proof than
        # patch-equivalence, so it takes this floor even when `git cherry` could
        # not see the squash (multi-commit branches).
        pr_floor="$REAP_WT_MERGED_AGE_DAYS"
        if [ "$REAP_WT_SCRATCH_AGE_DAYS" -lt "$pr_floor" ] && is_scratch_path "$path"; then
            pr_floor="$REAP_WT_SCRATCH_AGE_DAYS"
        fi
        if [ "$pr_floor" -gt 0 ] && [ "$age_s" -le "$((pr_floor * 86400))" ]; then
            printf 'preserve\ttoo-recent\t\trule=P proof=age:%sd≤%sd(merged floor) pr-merged %s state=MERGED%s head=%s\n' \
                "$((age_s / 86400))" "$pr_floor" "$pr_key" "$prnum_note" "${pr_oid:0:12}"
            return 0
        fi
        if [ "$young" = 1 ]; then
            printf 'preserve\ttoo-young\t\trule=7 proof=age:%sm<%sm(witness=%s) pr-merged %s state=MERGED%s head=%s\n' "$((age_s / 60))" "$REAP_WT_MIN_AGE_MINUTES" "$wname" "$pr_key" "$prnum_note" "${pr_oid:0:12}"
            return 0
        fi
        # landing-proved=1: the PR's headRefOid IS this commit, so GitHub durably
        # holds the sha and the unpushed arm cannot add anything (a squash-merged
        # head is routinely unpushed once `fetch --prune` drops the tracking ref).
        abstain_gate "$path" "$branch" "$refs" 1 && return 0
        printf 'remove\treclaimable\t%s\trule=4 refs=%s proof=pr-merged %s state=MERGED%s head=%s age=%sm clean=disposable-only unref=%s,no-open-pr%s\n' \
            "$eph" "$refs" "$pr_key" "$prnum_note" "${pr_oid:0:12}" "$((age_s / 60))" "${stale_txt:-no-proc}" "${UNPUSHED_NOTE:-}"
        return 0
    fi

    # ── RULE 5: closed without a merge, head not an ancestor — a human's call
    if [ "$pr_state" = "CLOSED" ]; then
        printf 'preserve\tpr-closed-unmerged\t\trule=5 proof=pr-closed %s state=CLOSED%s head-not-in=%s — the work was never merged; branch/refs survive and NOTHING was removed\n' \
            "$pr_key" "$prnum_note" "$(ancestry_candidates_text)"
        return 0
    fi

    # ── RULE 6: no PR at all ───────────────────────────────────────────────
    # "Not merged" is not "abandoned", so this row NAMES itself: it used to
    # read `too-recent` and told the operator nothing about why the checkout
    # could not be proven disposable. Past the aged floor the PRE-EXISTING #1095
    # policy still governs an aged, clean, holder-free checkout whose commits
    # survive on a branch (`git worktree remove` takes the checkout, never the
    # branch). That is a recorded decision and this rule does not reverse it; it
    # makes the window in between legible, which is what was missing.
    # `rule=6` is a KEEP in the table, so it is printed on the PRESERVE row only.
    # A removal past the floor is the PRE-EXISTING aged rule (rule=P) with the
    # no-PR evidence carried as a marker — attributing a removal to a keep-rule
    # made `grep 'rule=6'` report removals (#2756 review, P2).
    aged_note=""
    if [ "$PR_APPLICABLE" = 1 ] && [ -z "$pr_state" ]; then
        # The window is the FLOOR IN FORCE, not always 7d: a lane scratch dir past
        # its 1-day cap, or a patch-equivalent head past the merged floor, is out of
        # the window and falls through to the aged removal below.
        # ⛔ A MERGED PR FOR OTHER WORK IS NOT "NO PR" (#2756 review cycle 2). This
        # arm used to be an `elif` on the same condition, so once `pr_state` was
        # cleared the marker below was unreachable and a REMOVE row told the operator
        # "gh found no PR for this branch" while gh had returned a MERGED PR for it.
        # The proof now states which of the two it is, on BOTH rows.
        if [ -n "$pr_other" ]; then
            no_pr_proof="gh-state:$pr_other-state=MERGED-head=other"
        else
            no_pr_proof="gh-state:no-PR-matches-this-head($subj)"
        fi
        if [ "$floor_s" -gt 0 ] && [ "$age_s" -le "$floor_s" ]; then
            printf 'preserve\tno-pr\t\trule=6 proof=%s (no PR matches this head — cannot prove it is landed)%s refs=%s age=%sm%s\n' \
                "$no_pr_proof" "${pr_other:+ pr-merged-other-head=$pr_other}" "$refs" "$((age_s / 60))" "$floor_note"
            return 0
        fi
        if [ -n "$pr_other" ]; then
            aged_note=" pr-merged-other-head=$pr_other"
        else
            aged_note=" no-pr=gh-state(no PR matches this head: $subj)"
        fi
    fi

    # ── rule=P: the commit is on no ref at all ─────────────────────────────
    # Checked AFTER rules 4-6 so a merged/closed PR is reported as itself, and
    # BEFORE the aged tail so an aged orphan is never removed: its admin record
    # is the commit's last durable handle.
    if [ "$refs" = "" ]; then
        printf 'preserve\tdetached-unreachable\t\trule=P proof=for-each-ref --contains %s:no-ref sha %s is on no ref — removing would orphan it\n' "${sha:-?}" "${sha:-?}"
        return 0
    fi

    # ── the age floor in force (already merged / patch-equivalent / scratch aware)
    # ⛔ `%ss`, NOT `%sms`: the first argument is `$age_s`, i.e. SECONDS. A `ms` literal here
    # mislabels a 2-day-old row as `age:172800ms` — 2.9 minutes to any reader — inside the very field
    # this change exists to make legible (#3888 review 2, finding 3).
    if [ "$floor_s" -gt 0 ] && [ "$age_s" -le "$floor_s" ]; then
        printf 'preserve\ttoo-recent\t\trule=P proof=age:%ss≤%sm(witness=%s) refs=%s%s\n' "$age_s" "$((floor_s / 60))" "$wname" "$refs" "$floor_note"
        return 0
    fi
    if [ "$young" = 1 ]; then
        printf 'preserve\ttoo-young\t\trule=7 proof=age:%sm<%sm(witness=%s) refs=%s\n' "$((age_s / 60))" "$REAP_WT_MIN_AGE_MINUTES" "$wname" "$refs"
        return 0
    fi

    # #2541: the abstention gates. `landing-proved=0` here — this row is the
    # PRE-EXISTING #1095 aged rule, which the recorded policy deliberately applies to
    # an aged, clean, holder-free checkout whose commits survive on a branch. What
    # the gates add is the one thing the aged clock cannot see: a head carrying
    # commits that exist on NO remote ref and that no landed proof covers.
    abstain_gate "$path" "$branch" "$refs" 0 && return 0
    # ⛔ THE ROW NAMES ITS OWN SURVIVAL EVIDENCE (#3041). A `remote-holds` row's proof lives in ONE
    # bounded network read, so `reclaimable` would hide the only fact that warrants the removal:
    # the local ref is a cache and the REMOTE still advertises this head. The reason is therefore the
    # marker itself — and it deliberately does NOT block the end-of-pass prune: see the classify
    # loop's ⛔ block, which argues the opposite (blocking made one long-lived row disable the whole
    # `prunable` reclaim path, i.e. F7) and is pinned from BOTH sides by A26c/A26c2. (#3058 review)
    local rm_reason="reclaimable"
    case "$refs" in remote-holds:*) rm_reason="$refs" ;; esac
    printf 'remove\t%s\t%s\trule=P proof=%s(clean,holder-free,no-open-pr)%s refs=%s age=%sm clean=disposable-only unref=%s,no-open-pr%s%s\n' \
        "$rm_reason" "$eph" "$floor_label" "$aged_note" "$refs" "$((age_s / 60))" "${stale_txt:-no-proc}" "${UNPUSHED_NOTE:-}" "${floor_note:-}"
    return 0
}

# ── removal ────────────────────────────────────────────────────────────
# holder_recheck <path> <sha> <branch> -> 0 when the deletion may proceed, 2 when it must be preserved.
# Re-reads the ps and cwd tables (the pass's are ONE snapshot — re-running the rule over them could
# never observe a change, so it would be an inert gate claiming a check it never ran) and re-applies
# `holders_live`. Sets REMOVE_SKIP_VERDICT and logs on every preserve path.
holder_recheck() {
    local path="$1" rcanon ps_prev cwd_prev cwd_prev_degraded
    rcanon="$(canonicalize "$path")"
    # ⛔ AND THE PREDECESSOR TABLE IS RELEASED (review round 3, P2): `ps_load` mints a NEW table and
    # never removes the old one, and the EXIT trap only removes whatever PS_OUT holds at exit — so
    # every re-check leaked one `pi-reap-ps.*` file (measured 19 in a single suite run) into the very
    # volume this reaper exists to reclaim. The cwd predecessor was already released; this is the pair.
    ps_prev="$PS_OUT"
    if ! ps_load; then
        # ⛔ A FAILED RE-PROBE MUST NOT WEAKEN THE PASS'S WITNESS SET (review round 10, P1).
        # `ps_load` assigns PS_OUT BEFORE it can fail (it mints the new table first, then returns 1 on
        # a timeout or an empty read), so returning here with PS_OUT pointing at the NEW EMPTY table
        # left `ps_prev` — the pass's good table — orphaned, and every LATER row of the pass was then
        # classified against an empty one. `live_process_for` begins `[ -s "$PS_OUT" ] || return 1`, so
        # "empty" reads as "no argv holder": a checkout whose only holder is argv-visible is deleted
        # under a live lane. The file's own loader states the rule this broke (`ps_load` header: an
        # empty table is a probe FAILURE, not "no live processes"). The cwd arm below already restores
        # its predecessor; this is the missing pair, and it also stops the leak of the new table into
        # the volume this reaper exists to reclaim. Reachable, not theoretical: `REAP_WT_PS_TIMEOUT` is
        # operator-settable and `ps -axo` on a cell carrying ~59 checkouts and 20 lanes is exactly the
        # probe that times out — and the pass continues afterwards, by design.
        if [ -n "${PS_OUT:-}" ] && [ "${PS_OUT:-}" != "$ps_prev" ]; then rm -f "$PS_OUT"; fi
        PS_OUT="$ps_prev"
        REMOVE_SKIP_VERDICT="live-probe-unavailable"
        log "REMOVE-SKIP $path the live-holder re-probe could not read the process table — nothing removed, preserved (fail-closed)"
        return 2
    fi
    self_pid_tree_load
    [ -n "$ps_prev" ] && [ "$ps_prev" != "$PS_OUT" ] && rm -f "$ps_prev"
    # ⛔ A DEGRADED CWD RE-READ MUST NOT SILENTLY WEAKEN THE WITNESS SET (review round 2, P1).
    # `cwd_probe_load` ALWAYS returns 0 and ALWAYS reassigns CWD_OUT, setting CWD_DEGRADED when lsof
    # fails — so a failed re-read here would (a) leave `live_cwd_for` reading an empty table, i.e. the
    # removal would proceed on ARGV-ONLY evidence, and (b) clobber the pass's good table for every
    # subsequent classification. A lane's own `pi` has cwd = the worktree and argv = the INSTALLED
    # path, so cwd is that holder's ONLY witness: proceeding would delete a live lane's checkout.
    # The distinction that matters is WHEN it degraded. `CWD_DEGRADED` describes the table in hand
    # NOW (review round 10, P2 — it used to be a latch that was never cleared, so after one transient
    # failure this guard could never fire again), so `cwd_prev_degraded = 0` really does mean "the
    # table we are about to replace is good". A host with NO lsof degrades on every call, so its
    # removal path stays argv-only BY DOCUMENTED DESIGN and the footer says so; a pass that started
    # degraded but has since read a good table is NOT such a host, and this guard stays armed for it.
    cwd_prev="$CWD_OUT"; cwd_prev_degraded="$CWD_DEGRADED"
    cwd_probe_load
    if [ "$cwd_prev_degraded" = 0 ] && { [ "$CWD_DEGRADED" != 0 ] || [ ! -s "${CWD_OUT:-}" ]; }; then
        [ -n "${CWD_OUT:-}" ] && rm -f "$CWD_OUT"
        CWD_OUT="$cwd_prev"; CWD_DEGRADED="$cwd_prev_degraded"
        REMOVE_SKIP_VERDICT="live-probe-unavailable"
        log "REMOVE-SKIP $path the cwd re-probe degraded (lsof failed or returned nothing) AFTER a good pass-start read — nothing removed, preserved (fail-closed)"
        return 2
    fi
    [ -n "$cwd_prev" ] && [ "$cwd_prev" != "$CWD_OUT" ] && rm -f "$cwd_prev"
    if holders_live "$rcanon" "$path" "${2:-}"; then
        REMOVE_SKIP_VERDICT="live-refound"
        log "REMOVE-SKIP $path a holder is live AGAIN (${HL_VERDICT} pid=${HL_DETAIL}) — nothing removed, preserved"
        return 2
    fi
    # ⛔ THE PIN RECORD IS RE-PROBED HERE TOO, NOT ONLY AT CLASSIFICATION (cycle-5 review, P2).
    # `pin_tree_match` had exactly ONE call site — `classify_one` — while this function exists
    # precisely because "classify_one decides from holders that existed minutes ago on a big box"
    # and the same evidence must be consulted AT REMOVAL TIME. `holders_live` was re-applied that
    # way; the pin record was not. It is the one holder `/proc` CANNOT show, and it is a FILE
    # another process writes at arbitrary times (`cloud-cell-supervisor.sh` re-writes
    # $HARNESS_PIN_FILE on `apply`), so a record written inside the removal window named nothing at
    # classification and would be ignored now. For a custom `HARNESS_PIN_DIR` the shape backstop
    # (`*/harness[/…]`) does not cover it — the record is the only protection — and the consequence
    # is the #10114 class: this box's executable tree deleted.
    if pin_tree_match "$rcanon"; then
        REMOVE_SKIP_VERDICT="${PIN_VERDICT:-pin-tree}"
        log "REMOVE-SKIP $path it is NOW a ${PIN_VERDICT:-pin-tree} (${PIN_PROOF:-re-probed at removal}) — nothing removed, preserved"
        return 2
    fi
    head_recheck "$path" "$2" "$3"
}

# Verify the commit and symbolic ref after slow probes, including backup comparison.
head_recheck() {
    local path="$1" expected_ref="$3" identity
    [ "$expected_ref" != "-" ] || expected_ref=HEAD
    if [ -z "$expected_ref" ] ||
            ! identity="$(tb_timeout 1 "$GIT_BIN" -C "$path" rev-parse HEAD --symbolic-full-name HEAD 2>/dev/null)" ||
            [ "$identity" != "$2"$'\n'"$expected_ref" ]; then
        REMOVE_SKIP_VERDICT=head-changed
        log "REMOVE-SKIP $path HEAD changed or unreadable since classification"
        return 2
    fi
    return 0
}

# remove_one <path> <sha> [branch] [reason]
# ⛔ `reason` IS NOT OPTIONAL IN PRACTICE (#3371 review cycle 3, P2): the re-check #3 arm passes it to
# `remote_holds_recheck`, which returns 0 = PROCEED when it is empty — so a caller that dropped the
# token would silently disable the network warrant on the one class removed with NO BACKUP.
# Never --force. Deletes the declared-ephemeral ROOT names first, whether
# UNTRACKED (`??`, which git DOES refuse on) or IGNORED (`!!`) — clean_gate's
# root branch collects both, so both are pre-deleted here. NESTED ignored
# regenerable caches are NOT collected and are left to git, which removes them
# with the checkout: `git worktree remove` does not refuse ignored files
# (verified — that fact is the whole reason the ignored gate exists).
# A refusal/timeout is REPORTED as REMOVE-FAILED, never swallowed.
#
# The pre-delete is a recursive filesystem delete over a checkout this script
# does not control, so it runs under the SAME watchdog as the removal — it was
# the last unbounded fork on the removal path. A failure (including a timeout)
# returns 1 => REMOVE-FAILED rather than continuing: an ephemeral that survived
# its deletion is a directory `git worktree remove` will refuse on anyway
# (untracked), so the honest report is available without a second unbounded
# attempt against the same block. The admin record is left intact either way.
#
# TOCTOU (F4 / #1105). The clean gate ran at CLASSIFICATION, and
# `git worktree remove` does NOT refuse IGNORED files, so a gitignored
# non-ephemeral file created in the window would be deleted with the checkout —
# silently, and the row already read `remove`. The window is re-checked HERE,
# twice: before the pre-delete (so a checkout that changed since classification
# is preserved with nothing deleted, not even its own ephemerals) and
# immediately before the destructive `git worktree remove`. A late appearance
# is a PRESERVE (return 2), not a removal and not a failure: nothing was
# removed, nothing failed, and the next pass re-classifies the record. The
# window is narrowed to the fork itself, not closed — closing it would need a
# lock on the checkout — which is exactly why the classification is re-checked
# rather than trusted.
#
# Returns 0 removed · 1 REMOVE-FAILED (a real failure ⇒ exit 4) ·
#         2 the removal-time re-check was not clean, OR lane evidence could not be walked ⇒ PRESERVE
#           (the verdict is left in REMOVE_SKIP_VERDICT for the caller to print; nothing was removed).
remove_one() {
    local ev_archived ev_now ev_before ev_sig_before ev_sig_now sig_rc ev_rc ev_why presv_rc
    local path="$1" sha="$2" br="${3:-}" why="${4:-}" presv=""
    local eph entry target out rc crumb cverdict cpay rcanon cwd_prev cwd_prev_degraded ps_prev
    out="$(mktemp "${TMPDIR:-/tmp}/pi-reap-rm.XXXXXX")" || return 1

    # Re-check #0 — THE HOLDER RULE, again (review round 1), and AGAIN as the LAST step before the
    # fork (review round 3, P2): this early call avoids the deletions when a holder is already back,
    # but the window that matters is the TAIL — two `git status` calls and the ephemeral deletions
    # (up to REAP_WT_REMOVE_TIMEOUT each) sit between here and `git worktree remove`, and a shell
    # demoted as idle can pick up a child inside it. That is exactly "started working again".
    holder_recheck "$path" "$sha" "$br" || { rm -f "$out"; return 2; }

    # Re-check #1 — before ANY deletion. Without this, a checkout that grew an
    # ignored artifact since classification would lose its ephemerals to the
    # pre-delete and then be preserved anyway.
    crumb="$(clean_gate "$path")"
    cverdict="${crumb%%$'\t'*}"
    cpay="${crumb#*$'\t'}"
    if [ "$cverdict" != clean ]; then
        REMOVE_SKIP_VERDICT="$cverdict"
        log "REMOVE-SKIP $path checkout changed since classification ($cverdict: $cpay) — nothing removed, preserved"
        rm -f "$out"; return 2
    fi
    # The FRESH allowlist, not the classification-time one: an ephemeral that
    # appeared is still declared disposable, so it is deleted here rather than
    # left to make `git worktree remove` refuse.
    eph="$cpay"

    for entry in $eph; do
        target="$path/${entry%/}"
        [ -e "$target" ] || [ -L "$target" ] || continue
        if [ -L "$target" ]; then
            run_bounded "$REAP_WT_REMOVE_TIMEOUT" "$out" "$RM_BIN" -f "$target"
        else
            run_bounded "$REAP_WT_REMOVE_TIMEOUT" "$out" "$RM_BIN" -rf "$target"
        fi
        rc=$?
        if [ "$rc" != 0 ]; then
            if [ "$rc" = 124 ]; then
                log "REMOVE-FAIL $path ephemeral ${entry%/} timeout after ${REAP_WT_REMOVE_TIMEOUT}s (admin record left intact)"
            else
                log "REMOVE-FAIL $path ephemeral ${entry%/} rc=$rc"
            fi
            rm -f "$out"
            return 1
        fi
        CLEANUP_TOUCHED=$((CLEANUP_TOUCHED + 1))
        log "EPHEMERAL removed ${entry%/} under $path"
    done

    # Re-check #2 — immediately before the fork that destroys. This is the one
    # that matters: the pre-delete above can run for up to
    # REAP_WT_REMOVE_TIMEOUT, which is the LARGEST part of the old window.
    crumb="$(clean_gate "$path")"
    cverdict="${crumb%%$'\t'*}"
    cpay="${crumb#*$'\t'}"
    if [ "$cverdict" != clean ]; then
        REMOVE_SKIP_VERDICT="$cverdict"
        log "REMOVE-SKIP $path removal-time re-check not clean ($cverdict: $cpay) — nothing removed, preserved"
        rm -f "$out"; return 2
    fi

    # ── GATE (b): PRESERVE, THEN DESTROY ─────────────────────────────────
    # ⛔ IT SITS BETWEEN THE STATUS RE-CHECK AND THE HOLDER RE-CHECK, NOT AFTER BOTH (review of #3405,
    # P2). Re-check #3 exists because review round 3 found the fork uncovered during "the two
    # `git status` calls and the ephemeral deletions … the largest part of the window". The archive is
    # FOUR more bounded forks (tar -czf, tar -tzf, git diff, git status — up to ~4.7 min at the
    # defaults), so putting it after re-check #3 would re-open that same window, one size class worse:
    # a lane that comes back to life during the archive would be destroyed under it. With this order
    # the last liveness probe is still the LAST thing before the fork, and a row preserved by it
    # leaves a harmless archive (a re-run gets a unique sibling — an occupied capture is never
    # rewritten, round 2). A capture that does not verify is a FAILED REMOVAL (rc 1 => `failed=` =>
    # pass exit 4, red), never a removal and never a benign pause: a LANDED checkout can still hold
    # work a human wanted, the lane-evidence tarball is the only copy of the mandatory per-lane report
    # once the tree is gone, and an inert-but-green class is the exact defect this PR removes.
    if [ "${REAP_WT_PRESERVE:-1}" != 0 ]; then
        # The signature is taken BEFORE the archive so it can be compared with the tree AFTER it. An
        # unwalkable evidence tree is a data-specific fail-closed PRESERVE (nothing removed, exit 0),
        # not a pass failure: one unreadable T3 worktree must not turn the hourly pass RED forever
        # (#4906). The checkout stays; the log carries the probe/root/rc detail.
        : >"$out" 2>/dev/null || true
        ev_before="$(EVIDENCE_ERR_FILE="$out" lane_evidence_present "$path")"; ev_rc=$?
        if [ "$ev_rc" = 3 ]; then
            ev_why="$(head -1 "$out" 2>/dev/null)"
            REMOVE_SKIP_VERDICT="evidence-unreadable"
            log "REMOVE-SKIP $path evidence-unreadable: the lane-evidence probe could not answer${ev_why:+ ($ev_why)} — nothing removed, preserved (fail-closed)"
            rm -f "$out"; return 2
        fi
        # normalised to the manifest's own encoding: an EMPTY "no evidence" must not read as a
        # vanished root in the waived-precondition note below (review of #3422 round 12, P3)
        [ -n "$ev_before" ] || ev_before="<none>"
        ev_sig_before=""
        if [ "$ev_before" != "<none>" ]; then
            # shellcheck disable=SC2086
            : >"$out" 2>/dev/null || true
            ev_sig_before="$(EVIDENCE_ERR_FILE="$out" evidence_signature "$path" $ev_before)"; sig_rc=$?
            if [ "$sig_rc" != 0 ]; then
                ev_why="$(head -1 "$out" 2>/dev/null)"
                REMOVE_SKIP_VERDICT="evidence-unreadable"
                log "REMOVE-SKIP $path evidence-unreadable: lane evidence could not be walked before the archive${ev_why:+ ($ev_why)} — nothing removed, preserved (fail-closed)"
                rm -f "$out"; return 2
            fi
        fi
        presv="$(preserve_before_removal "$path" "$sha" "$br" "${why:-reclaimable}")"; presv_rc=$?
        if [ "$presv_rc" != 0 ]; then
            if [ "$presv_rc" = 2 ]; then
                REMOVE_SKIP_VERDICT="evidence-unreadable"
                log "REMOVE-SKIP $path evidence-unreadable: the lane-evidence probe could not answer at capture — nothing removed, preserved (fail-closed)"
                rm -f "$out"; return 2
            fi
            REMOVE_SKIP_VERDICT="preserve-failed"
            # ⛔ A FAILED CAPTURE IS A FAILED REMOVAL, NOT A BENIGN LATE PRESERVE (review of #3405
            # round 2, P1). rc 2 means "the evidence probe could not answer" (above). This is
            # "the gate could not do its job", so it must reach the caller's REMOVE-FAILED arm (rc 1
            # -> FAILED -> exit 4) and go RED. Otherwise an unwritable archive root makes the whole
            # class inert while every gate reads green: the defect this PR exists to remove.
            log "PRESERVE-SKIP $path the pre-removal capture did NOT verify — nothing removed, and this pass is RED"
            rm -f "$out"; return 1
        fi
        log "PRESERVE-OK $path $presv"
        # ⛔ THE ORDER OF THIS BLOCK IS THE GATE, NOT A STYLE CHOICE (review of #3422, P2 — ORDERING).
        # The post-archive cleanliness re-check exists to catch a gitignored NON-EPHEMERAL file that
        # appeared in the window ("would be deleted with the checkout — silently"). Capturing a
        # verdict in the `clean` position below is only worth anything if it is the LAST cleanliness
        # read before the fork — and the evidence ladder ABOVE it is up to NINE bounded probes
        # (the manifest read, `lane_evidence_present` once per tolerated root, and per root a link
        # probe + a directory probe + the walk in `evidence_signature`), EACH at
        # `REAP_WT_REMOVE_TIMEOUT` = 120 s, i.e. up to ~18 min at the defaults. A gate placed BEFORE
        # that ladder is a `clean` verdict a lane's build has ~18 min to falsify by writing a
        # `.env`/`data/`/`.coverage` — the A21e exposure relocated, not closed. So the ladder runs
        # FIRST and `clean_gate` is the last cleanliness read, immediately before `holder_recheck`
        # (which is a LIVENESS probe and cannot see such a file at all) and the fork.
        # ⛔ `clean` ALSO TOLERATES THE LANE EVIDENCE, AND THE TOLERANCE IS SPENT (review of #3422,
        # P2). `clean_gate` admits IGNORED_LANE_EVIDENCE because `preserve_before_removal` is
        # ABOUT TO archive it — a precondition that no longer holds once the archive has run. A
        # `WORKTREE-REPORT.md` that appears during the archive therefore read as `clean`, the removal
        # proceeded, and the lane's mandatory report (the very class gate (b) exists for) was destroyed
        # without ever being captured: measured, same fixture and probe index, `.env` ⇒ PRESERVE,
        # `WORKTREE-REPORT.md` ⇒ REMOVED with `evidence=none`. So the tolerated payload is compared
        # against what the archive ACTUALLY captured: a set that grew is not covered.
        # ⛔ THE READ OF THE MANIFEST IS BOUNDED TOO (review of #3422, P2): `$presv` lives under the
        # archive root, so a bare `sed` on it is the same unbounded open the rest of this block exists
        # to avoid — and it would wedge a oneshot unit with no timeout while the pass lock is held.
        ev_archived="$(fs_bounded_out "$REAP_WT_REMOVE_TIMEOUT" sed -n 's/^lane_evidence=//p' "$presv/manifest.txt" 2>/dev/null | head -1)"
        : >"$out" 2>/dev/null || true
        ev_now="$(EVIDENCE_ERR_FILE="$out" lane_evidence_present "$path")"; ev_rc=$?
        if [ "$ev_rc" = 3 ]; then
            ev_why="$(head -1 "$out" 2>/dev/null)"
            REMOVE_SKIP_VERDICT="evidence-unreadable"
            log "REMOVE-SKIP $path evidence-unreadable: the lane-evidence probe could not answer after the archive${ev_why:+ ($ev_why)} — nothing removed, preserved (the archive is kept)"
            rm -f "$out"; return 2
        fi
        [ -n "$ev_now" ] || ev_now="<none>"
        if [ "$ev_now" != "${ev_archived:-<none>}" ]; then
            REMOVE_SKIP_VERDICT="lane-evidence-appeared"
            log "REMOVE-SKIP $path lane evidence changed after the archive ('${ev_archived:-<none>}' -> '$ev_now') — nothing removed, the archive is kept"
            rm -f "$out"; return 2
        fi
        # ⛔ AND NEITHER ARE THE ROOT NAMES ON THEIR OWN (review of #3422). Two shapes slip past a
        # name comparison: a file created INSIDE a tolerated root (`.worktree-report/late.md`), and a
        # member that already existed and was APPENDED to / rewritten during the archive — the lane's
        # own `run.log` regeneration, which is exactly the data gate (b) exists to keep. Both sides are
        # signatures produced by the SAME function over the SAME tree, so no cross-tool format can
        # differ, and a signature that cannot be taken PRESERVES the checkout (fail-closed) rather than
        # reading as an empty set that compares equal to another empty set.
        if [ "$ev_now" != "<none>" ]; then
            # shellcheck disable=SC2086
            : >"$out" 2>/dev/null || true
            ev_sig_now="$(EVIDENCE_ERR_FILE="$out" evidence_signature "$path" $ev_now)"; sig_rc=$?
            if [ "$sig_rc" != 0 ]; then
                ev_why="$(head -1 "$out" 2>/dev/null)"
                REMOVE_SKIP_VERDICT="evidence-unreadable"
                log "REMOVE-SKIP $path evidence-unreadable: lane evidence could not be walked after the archive${ev_why:+ ($ev_why)} — nothing removed, preserved (the archive is kept)"
                rm -f "$out"; return 2
            fi
            if [ "$ev_sig_now" != "$ev_sig_before" ]; then
                REMOVE_SKIP_VERDICT="lane-evidence-changed"
                log "REMOVE-SKIP $path lane evidence CHANGED during the archive (signature $ev_sig_before -> $ev_sig_now) — nothing removed, the archive is kept"
                rm -f "$out"; return 2
            fi
        elif [ "$ev_before" != "<none>" ]; then
            # NOT silent (review of #3422 round 11, P3). ⛔ NO CLAUSE BEYOND "there was tolerated
            # evidence and there is none now" IS NEEDED, and the round-15 review PROVED the removed
            # `&& [ "$ev_before" != "$ev_archived" ]` clause was a no-op on every REACHABLE state:
            # this branch is only entered when `ev_now` is `<none>`, and getting past the name
            # comparison above with `ev_now == <none>` forces `ev_archived` to be empty or `<none>`,
            # so for any `ev_before != <none>` the second clause is always TRUE. (Enumerated; the one
            # combination where the two forms could differ takes the `if` branch above instead.)
            # ⛔ AND THE CASE IT WAS SAID TO HIDE BEHIND IS NOT SILENT EITHER — evidence present at
            # the signature AND at capture, then removed mid-archive, leaves `ev_now == <none>` while
            # `ev_archived` is set, which the NAME comparison above returns as `REMOVE-SKIP … lane
            # evidence changed after the archive`, not as a note. So the clause was redundant rather
            # than harmful, and this branch is reachable whenever tolerated evidence vanished between
            # capture and now. Nothing is lost (the archive holds what was captured), so this is not
            # a preserve — but it is named.
            log "REMOVE-NOTE $path tolerated lane evidence vanished during the archive (was '$ev_before') — the before-signature is waived; what existed at capture time is in the archive"
        fi
        # ⛔ RE-CHECK #2 AGAIN, AFTER THE ARCHIVE (review of #3405 round 5, P3) — and DELIBERATELY THE
        # LAST CLEANLINESS READ, which is why it sits here and not above the evidence ladder (see the
        # ordering note at the top of this block). Gate (b) spends its bounded forks between re-check
        # #2 and this point, so a lane's build writing `.env`/`data`/`.coverage` during the archive was
        # admitted by a `clean` read taken BEFORE it existed — and the archive's own `git status` does
        # not list ignored entries, so it would not even be recorded as evidence. A `clean` captured in
        # the archive proves the checkout was clean at CAPTURE time; it does not prove it is clean now.
        # Placed here, this narrows the window the archive opened from the ladder's ~18 min down to
        # the `holder_recheck` probes below (~25 s at the defaults: `canonicalize`, the bounded `ps`
        # reads and the bounded cwd probes). It does NOT close that last span — `holder_recheck` is a
        # LIVENESS probe and cannot see a `.env` written during it — so the claim is "the last
        # CLEANLINESS read is last but one", not "the window is closed".
        crumb="$(clean_gate "$path")"
        cverdict="${crumb%%$'\t'*}"
        cpay="${crumb#*$'\t'}"
        if [ "$cverdict" != clean ]; then
            REMOVE_SKIP_VERDICT="$cverdict"
            log "REMOVE-SKIP $path post-archive re-check not clean ($cverdict: $cpay) — nothing removed, the archive is kept"
            rm -f "$out"; return 2
        fi
    fi

    # Re-check #3 — THE HOLDER RULE, as the LAST thing before the fork (review round 3, P2). The
    # comment on re-check #0 called it "right before the delete" while it actually ran first, leaving
    # the two `git status` calls and the ephemeral deletions (up to REAP_WT_REMOVE_TIMEOUT each)
    # uncovered — the largest part of the window, by this file's own reasoning for re-check #2.
    # ⛔ AND THE NETWORK WARRANT IS RE-TAKEN HERE, **BEFORE** THE LIVENESS PROBE — NOT AFTER IT
    # (#3371 review cycle 2 P1; ordering corrected cycle 4 P1). A `remote-holds` row is removed with
    # NO BACKUP on the warrant "the remote still advertises this head", and the classify-loop call is
    # far from this line: `clean_gate` #1 (20 s), gate (b) (the archive, "up to ~4.7 min"), the
    # evidence ladder ("up to ~18 min"), the ephemeral `rm` loop (up to REAP_WT_REMOVE_TIMEOUT=120 s
    # each) and `clean_gate` #2 — so the fact warranting the destruction can be ~25 MINUTES stale here.
    # ⛔ IT MUST GO ABOVE `holder_recheck` EVEN THOUGH IT IS THE MORE EXPENSIVE READ: this function
    # forks `git remote` + `ls-remote`, two bounded commands at REAP_WT_GIT_TIMEOUT each (up to ~40 s
    # at the defaults). Putting them between `holder_recheck` and the fork would make the LAST
    # liveness read ~40 s before the destruction — reopening precisely the window re-check #3 exists
    # to close ("a shell demoted as idle can pick up a child inside it. That is exactly 'started
    # working again'"). The remote fact moves slowly; a resuming lane does not. So: network first,
    # then liveness, then the fork. rc=2 preserves and keeps the archive, and it must NAME its
    # verdict — `REMOVE_SKIP_VERDICT` is what the operator's keep-line prints.
    if ! remote_holds_recheck "$path" "$sha" "$why"; then
        case "$why" in remote-holds:*) REMOVE_SKIP_VERDICT="remote-holds-stale" ;; esac
        rm -f "$out"; return 2
    fi
    # ⛔ THIS ONE STAYS LAST — literally the last code line before the fork (cycle 4 P1).
    holder_recheck "$path" "$sha" "$br" || { rm -f "$out"; return 2; }

    run_bounded "$REAP_WT_REMOVE_TIMEOUT" "$out" "$GIT_BIN" -C "$REPO_CANON" worktree remove "$path"
    rc=$?
    if [ "$rc" = 0 ]; then rm -f "$out"; return 0; fi
    if [ "$rc" = 124 ]; then
        log "REMOVE-FAIL $path timeout after ${REAP_WT_REMOVE_TIMEOUT}s (admin record left intact)"
    else
        log "REMOVE-FAIL $path rc=$rc $(head -1 "$out" 2>/dev/null)"
    fi
    rm -f "$out"
    return 1
}

# Git's unlock is unconditional. Take the marker by rename and verify the
# inode we actually took. The caller puts it back on refusal without clobbering
# any subsequent lock. Git can then veto both move and removal on a new lock.
take_init_lock() {
    local gd
    gd="$(tb_timeout 1 "$GIT_BIN" -C "$1" rev-parse --path-format=absolute --git-dir)" || return 1
    [ "${gd%/*}" = "$COMMON_DIR/worktrees" ] || return 1
    FORCED_LOCK_DIR="$(mktemp -d "$gd/reap-lock.XXXXXX")" || return 1
    tb_timeout 1 "$PYTHON_BIN" -c '
import os, stat, sys
lock, saved, now, floor = sys.argv[1:]
with os.fdopen(os.open(lock, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK), "rb") as f:
    before = os.fstat(f.fileno())
    if (not stat.S_ISREG(before.st_mode) or int(now) - int(before.st_mtime) < int(floor)
            or f.read(32) not in (b"initializing", b"initializing\n")):
        sys.exit(1)
    os.rename(lock, saved)
    taken = os.lstat(saved)
    if not os.path.samestat(before, taken) or before.st_mtime_ns != taken.st_mtime_ns:
        sys.exit(1)
    f.seek(0)
    if f.read(32) not in (b"initializing", b"initializing\n"):
        sys.exit(1)
' "$gd/locked" "$FORCED_LOCK_DIR/locked" "$(now_epoch)" "$REAP_WT_STALE_INIT_SECONDS" 2>/dev/null
}

# An open descriptor follows the rename even if the writer stays idle through
# both stamps. Only a complete, bounded observation can authorize removal.
forced_handle_census() {
    tb_timeout "$REAP_WT_CWD_TIMEOUT" "$PYTHON_BIN" -I -c '
import os, re, subprocess, sys

tree, admin, proc, lsof, ps = sys.argv[1:]
roots = tuple(os.fsencode(os.path.realpath(p)) for p in (tree, admin))
mapping = re.compile(rb"[0-9a-f]+-[0-9a-f]+ [r-][w-][x-][ps] [0-9a-f]+ "
                     rb"[0-9a-f]+:[0-9a-f]+ +([0-9]+)(?: +(.*))?\n")

def check(path):
    for root in roots:
        if path == root or path.startswith(root + b"/") or path == root + b" (deleted)":
            print("held")
            sys.exit(1)

def scan_process(base):
    with open(base + "/stat", "rb") as f:
        fields = f.read().rpartition(b") ")[2].split()
    if int(fields[6]) & 0x00200000:  # PF_KTHREAD
        return
    tasks = base + "/task"
    tids = set(os.listdir(tasks))
    if os.path.basename(base) not in tids or len(tids) != int(fields[17]):
        raise ProcessLookupError()
    if fields[0] == b"Z" and len(tids) == 1:
        return
    # Threads may have private working directories and descriptor tables.
    for tid in tids:
        task = tasks + "/" + tid
        cwd = os.readlink(task + "/cwd")
        if not os.path.isabs(cwd):
            sys.exit(1)
        check(os.fsencode(cwd))
        table = task + "/fd"
        fds_before = set(os.listdir(table))
        targets = {}
        for fd in sorted(fds_before):
            target = os.readlink(table + "/" + fd)
            check(os.fsencode(target))
            targets[fd] = target
        # A writer can move to a new slot or replace a slot already checked.
        fds_after = set(os.listdir(table))
        if fds_after != fds_before:
            raise ProcessLookupError()
        for fd, previous in targets.items():
            target = os.readlink(table + "/" + fd)
            check(os.fsencode(target))
            if target != previous:
                raise ProcessLookupError()
    with open(base + "/stat", "rb") as f:
        fields = f.read().rpartition(b") ")[2].split()
    if set(os.listdir(tasks)) != tids or len(tids) != int(fields[17]):
        raise ProcessLookupError()
    with open(base + "/maps", "rb") as maps:
        for row in maps:
            match = mapping.fullmatch(row)
            if not match:
                sys.exit(1)
            inode, path = match.groups(b"")
            if path.startswith(b"/"):
                check(path)
                check(path.replace(b"\\012", b"\n"))
            elif inode != b"0" or (path and not re.fullmatch(rb"\[.*\]", path)):
                sys.exit(1)
        if not maps.tell():
            raise ProcessLookupError()

def proc_pids():
    pids = {p for p in os.listdir(proc) if p.isdecimal() and int(p) != os.getpid()}
    if not pids:
        sys.exit(1)
    return pids

def scan_proc():
    with open(proc + "/self/mountinfo", "rb") as mounts:
        options = [line.split() for line in mounts if b" - proc " in line]
    if not options or any(opt.startswith(b"hidepid=") and opt != b"hidepid=0"
                          for row in options for opt in row[-1].split(b",")):
        sys.exit(1)
    # A parent can exit after handing its descriptors to a new child.
    # Revisit new groups and unstable thread lists, refusing sustained churn.
    checked = set()
    pids = proc_pids()
    for attempt in range(3):
        for pid in pids - checked:
            try:
                scan_process(proc + "/" + pid)
                checked.add(pid)
            except (FileNotFoundError, ProcessLookupError):
                continue
        pids = proc_pids()
        if pids <= checked:
            return
    sys.exit(1)

def scan_lsof():
    # An unfiltered listing distinguishes a successful census from a failed
    # path query. NUL fields preserve whitespace in file names.
    run = subprocess.run([lsof, "-nP", "-F0pftn"], stdout=subprocess.PIPE,
                         stderr=subprocess.PIPE, check=True)
    if run.stderr or not run.stdout.endswith(b"\0\n"):
        sys.exit(1)
    pid = None
    seen = set()
    for record in run.stdout[:-2].split(b"\0\n"):
        if record.startswith(b"p") and record[1:].isdigit():
            pid = int(record[1:])
            continue
        fd, kind, name = record.split(b"\0")
        if not pid or not fd.startswith(b"f") or not kind.startswith(b"t") or not name.startswith(b"n"):
            sys.exit(1)
        # Darwin reports some lookup failures in NAME, even on exit zero.
        # Only known non-files may lack an absolute path.
        if fd.lower() in (b"fnofd", b"ferr") or len(name) < 2:
            sys.exit(1)
        if not name.startswith(b"n/"):
            if kind not in (b"tIPv4", b"tIPv6", b"tunix", b"tPIPE", b"tKQUEUE",
                            b"tPSXSEM", b"tPSXSHM", b"tsystm", b"tsock", b"tFIFO"):
                sys.exit(1)
        elif pid != os.getpid():
            check(name[1:])
            if fd == b"fcwd":
                seen.add(pid)
    # Darwin lsof can silently omit processes on EPERM. Require a cwd
    # record for every live process still present in an independent list.
    with subprocess.Popen([ps, "-axo", "pid=,stat="], stdout=subprocess.PIPE,
                          stderr=subprocess.PIPE) as listing:
        rows, errors = listing.communicate()
    if listing.returncode or errors or not rows.endswith(b"\n"):
        sys.exit(1)
    live = set()
    for row in rows.splitlines():
        number, state = row.split()
        pid = int(number)
        if pid not in (0, os.getpid(), listing.pid) and not state.startswith(b"Z"):
            live.add(pid)
    if not live or not live <= seen:
        sys.exit(1)

if sys.platform.startswith("linux"):
    scan_proc()
else:
    scan_lsof()
print("clear")
' "$1" "$2" "$REAP_WT_PROC_ROOT" "$LSOF_BIN" "$PS_BIN" 2>/dev/null
}

# A second store through an already dirty shared mapping can leave stat unchanged.
# Count file and symlink bytes across the tree, optional backup and linked Git record.
payload_stamp() {
    tb_timeout 1 "$PYTHON_BIN" -I -c '
import hashlib, os, stat, sys
limit = sys.argv[4]
if not limit.isascii() or not limit.isdecimal() or int(limit) <= 0:
    sys.exit(1)
remaining = int(limit)
digest = hashlib.sha256()

def metadata(s):
    return (s.st_dev, s.st_ino, s.st_mode, s.st_size, s.st_mtime_ns, s.st_ctime_ns)

def consume(data):
    global remaining
    remaining -= len(data)
    if remaining < 0:
        sys.exit(1)
    digest.update(data)

def visit(path):
    s = os.lstat(path)
    digest.update(repr((path, metadata(s))).encode())
    if stat.S_ISDIR(s.st_mode):
        names = sorted(os.listdir(path))
        digest.update(b"D:%d:" % len(names))
        for name in names:
            visit(os.path.join(path, name))
    elif stat.S_ISLNK(s.st_mode):
        target = os.readlink(path)
        digest.update(b"L:%d:" % len(target))
        consume(target)
    elif stat.S_ISREG(s.st_mode):
        if s.st_size > remaining:
            sys.exit(1)
        digest.update(b"F:%d:" % s.st_size)
        fd = os.open(path, os.O_RDONLY | os.O_NONBLOCK | getattr(os, "O_NOFOLLOW", 0))
        try:
            st_open = os.fstat(fd)
            if not stat.S_ISREG(st_open.st_mode) or not os.path.samestat(s, st_open):
                sys.exit(1)
            total = 0
            while True:
                chunk = os.read(fd, 65536)
                if not chunk:
                    break
                total += len(chunk)
                consume(chunk)
            if total != s.st_size or metadata(os.fstat(fd)) != metadata(s):
                sys.exit(1)
        finally:
            os.close(fd)
    else:
        sys.exit(1)

tree, backup, admin = map(os.fsencode, sys.argv[1:4])
visit(tree)
if backup:
    visit(backup)
visit(os.path.join(admin, b"HEAD"))
index = os.path.join(admin, b"index")
admin_before = os.lstat(admin)
try:
    os.lstat(index)
except FileNotFoundError:
    if (sys.argv[5] != "interrupted-add" or not stat.S_ISDIR(admin_before.st_mode)
            or metadata(os.lstat(admin)) != metadata(admin_before)):
        raise
    digest.update(b"index:absent")
else:
    visit(index)
print(digest.hexdigest())
' "$1" "${2%/*}" "$3" "${REAP_WT_PAYLOAD_STAMP_MAX_BYTES-134217728}" "$4" 2>/dev/null
}

remove_one_forced() { # <path> <sha> <branch> <reason> <backup prefix>
    local path="$1" out rc isolated gd before after census final_stamp
    if ! backup_recheck "$path" "$5"; then
        REMOVE_SKIP_VERDICT=backup-changed
        log "REMOVE-SKIP $path backup coverage changed or unreadable"
        return 2
    fi
    head_recheck "$path" "$2" "$3" || return 2

    # Move the registered checkout into a private sibling before the final
    # comparison. Writes through the old name can no longer reach the tree
    # Git removes. Never target the original path for forced deletion.
    FORCED_PATH="$path"
    FORCED_HOLDING="$(mktemp -d "${path%/*}/.pi-reap.XXXXXX")" || return 1
    isolated="$FORCED_HOLDING/checkout"
    out="$FORCED_HOLDING/out"
    rc=2
    if [ "$4" = interrupted-add ] && ! take_init_lock "$path"; then
        REMOVE_SKIP_VERDICT=lock-changed
        log "REMOVE-SKIP $path stale initializing lock changed or unreadable"
    elif ! run_bounded "$REAP_WT_REMOVE_TIMEOUT" "$out" \
            "$GIT_BIN" -C "$REPO_CANON" worktree move "$path" "$isolated"; then
        REMOVE_SKIP_VERDICT=move-refused
        log "REMOVE-SKIP $path cannot isolate checkout at $isolated"
    elif ! gd="$(tb_timeout 1 "$GIT_BIN" -C "$isolated" rev-parse --path-format=absolute --git-dir)" ||
            [ "${gd%/*}" != "$COMMON_DIR/worktrees" ]; then
        REMOVE_SKIP_VERDICT=backup-changed
        log "REMOVE-SKIP $path cannot verify isolated worktree admin directory"
    elif ! census="$(forced_handle_census "$isolated" "$gd")" || [ "$census" != clear ]; then
        REMOVE_SKIP_VERDICT=live-refound
        [ "$census" = held ] || census=unreadable
        log "REMOVE-SKIP $path post-move handle census: $census"
    elif ! before="$(payload_stamp "$isolated" "$5" "$gd" "$4")" || [ -z "$before" ] ||
            ! backup_recheck "$isolated" "$5"; then
        REMOVE_SKIP_VERDICT=backup-changed
        log "REMOVE-SKIP $path isolated checkout differs from backup or unreadable"
    elif head_recheck "$isolated" "$2" "$3"; then
        if ! after="$(payload_stamp "$isolated" "$5" "$gd" "$4")" || [ "$before" != "$after" ]; then
            REMOVE_SKIP_VERDICT=backup-changed
            log "REMOVE-SKIP $path payload changed during verification or unreadable"
        elif ! census="$(forced_handle_census "$isolated" "$gd")" || [ "$census" != clear ]; then
            REMOVE_SKIP_VERDICT=live-refound
            [ "$census" = held ] || census=unreadable
            log "REMOVE-SKIP $path pre-remove handle census: $census"
        elif ! head_recheck "$isolated" "$2" "$3" ||
                ! final_stamp="$(payload_stamp "$isolated" "$5" "$gd" "$4")" ||
                [ "$before" != "$final_stamp" ]; then
            REMOVE_SKIP_VERDICT=backup-changed
            log "REMOVE-SKIP $path payload changed during final census or unreadable"
        elif run_bounded "$REAP_WT_REMOVE_TIMEOUT" "$out" \
                "$GIT_BIN" -C "$REPO_CANON" worktree remove --force "$isolated"; then
            log "REMOVED-FORCED $path"
            rc=0
        else
            log "REMOVE-FAIL $path forced rc=$? at $isolated"
            rc=1
        fi
    fi
    forced_cleanup || rc=1
    return "$rc"
}

# Also called by the pass EXIT trap if a signal interrupts verification.
forced_cleanup() {
    [ -n "$FORCED_HOLDING" ] || return 0
    local path="$FORCED_PATH" holding="$FORCED_HOLDING" rc=0
    local isolated="$holding/checkout" out="$holding/out"
    if [ -d "$isolated" ]; then
        if [ -e "$path" ] || [ -L "$path" ] || ! run_bounded "$REAP_WT_REMOVE_TIMEOUT" "$out" \
                "$GIT_BIN" -C "$REPO_CANON" worktree move "$isolated" "$path"; then
            log "REMOVE-FAIL $path could not restore checkout from $isolated"
            rc=1
        fi
    fi
    if [ -n "$FORCED_LOCK_DIR" ] && [ -d "$FORCED_LOCK_DIR" ]; then
        if [ -e "$FORCED_LOCK_DIR/locked" ]; then
            if ln "$FORCED_LOCK_DIR/locked" "${FORCED_LOCK_DIR%/*}/locked"; then
                rm -f "$FORCED_LOCK_DIR/locked"
            else
                log "REMOVE-FAIL $path could not restore lock from $FORCED_LOCK_DIR"
                rc=1
            fi
        fi
        rmdir "$FORCED_LOCK_DIR" 2>/dev/null || log "Lock retained at $FORCED_LOCK_DIR"
    fi
    rm -f "$out"
    rmdir "$holding" 2>/dev/null || log "Checkout retained at $holding"
    FORCED_HOLDING=""
    FORCED_LOCK_DIR=""
    FORCED_PATH=""
    return "$rc"
}

# ── report ─────────────────────────────────────────────────────────────
report_row() { # <verdict> <path> <reason> <detail>
    if [ -n "${4:-}" ]; then
        printf '%-8s %s\n         reason=%s  %s\n' "$1" "$2" "$3" "$4"
    else
        printf '%-8s %s\n         reason=%s\n' "$1" "$2" "$3"
    fi
}

print_footer() {
    log "MODE=$MODE NOW=$1 AGED_DAYS=$REAP_WT_AGED_DAYS MIN_AGE_MINUTES=$REAP_WT_MIN_AGE_MINUTES WORKTREES=$WT_TOTAL REMOVE=$REMOVE_C PRESERVE=$PRESERVE_C REMOVED=$REMOVED FAILED=$FAILED LATE_PRESERVE=$LATE_PRESERVE DEFERRED=$DEFERRED DEFERRED_REMOVE=$DEFERRED_REMOVE CLASSIFIED=$CLASSIFIED_C BRANCH_DELETED=$BRANCH_DELETED BRANCH_KEPT=$BRANCH_KEPT CLAIMS=$CLAIMS_STATE GH=$GH_STATE CWD_PROBE=$([ "$CWD_DEGRADED" = 1 ] && printf degraded || printf ok) PRUNE_BLOCKED=$PRUNE_BLOCKED MAIN_PROOF=$MAIN_PROOF PR_MERGED=$PR_MERGED_STATE STALLED=$STALLED_N VERDICT=${PASS_VERDICT:-?} FREE_MB=${FREE_MB:-?}"
}

# ── THE PASS VERDICT (#3041) ───────────────────────────────────────────────────────────────────
# measure_free_mb <path> -> MB available on the filesystem holding <path>, or "" when it cannot be
# measured. `df -Pm` (POSIX, megabytes) on the CHECKOUT, not on `/`: a cell's worktrees can live on a
# second volume or a bind mount, and the question is "is THIS box short", not "is root short".
# Bounded by REAP_WT_DF_TIMEOUT because a dead mount blocks `df` exactly as it blocks everything else.
measure_free_mb() {
    local out rc
    if [ -n "$REAP_WT_FREE_MB" ]; then printf '%s\n' "$REAP_WT_FREE_MB"; return 0; fi
    run_bounded "$REAP_WT_DF_TIMEOUT" "$GIT_OUT" "$DF_BIN" -Pm "$1"
    rc=$?
    [ "$rc" = 0 ] || return 0
    # POSIX `df -P` puts every record on ONE line, so the second line's 4th field is Available.
    out="$(awk 'NR == 2 { print $4; exit }' "$GIT_OUT" 2>/dev/null)"
    case "$out" in ''|*[!0-9]*) printf '' ;; *) printf '%s\n' "$out" ;; esac
}

# reap_verdict — set PASS_VERDICT (and FREE_MB when it was measured), and RECORD the verdict when it
# is `reap-ineffective`. ⛔ THE RECORD IS A LIVE ARTIFACT, NOT A LOG LINE: it is written on every pass
# that holds the condition and REMOVED on every pass that does not, because a verdict file that
# outlives its condition is a stale flag that a reader would take for the box's current state.
#
# ⛔ WHY THE CONDITION IS "under the floor" AND NOT JUST "removed nothing": a repo with four
# worktrees legitimately reclaims nothing on a given pass, and a verdict for that is noise that gets
# ignored — which is how an alarm becomes decoration. The measured failure was 52 candidates, zero
# removals, and 0 bytes free. The floor is the same 4096 MB `pr-repair-loop.sh` uses, so "short on
# disk" means one thing across the fleet.
#
# ⛔ EXIT CODES ARE UNCHANGED. This is a diagnosis of an armed pass that SUCCEEDED (exit 0); turning
# it into a failure code would make every wrapper treat "the reaper cannot find anything to reclaim"
# as a fail-closed abort, which it is not.
REAP_VERDICT_FILE_NAME="reap-ineffective"

# reap_verdict_path <state-dir> <repo-canon> -> the record THAT REPO's pass owns.
#
# ⛔ NOT ONE FIXED FILENAME (#3041 review, P1). `disk-reaper.sh` invokes this script once per repo
# with the SAME state dir, so a single `$STATE_DIR/reap-ineffective` is LAST-WRITER-WINS across
# repos: measured in a fixture, an ineffective 12-record repo followed by any repo with room
# reported `verdict=idle` and DELETED the first repo's record — the exact silence this verdict
# exists to end, reintroduced by the multi-repo loop that production runs. A repo's alarm must not
# be another repo's to clear.
#
# The token is readable AND unique: the checkout's basename (so an operator sees which repo) plus a
# checksum of the CANONICAL PATH (so two checkouts named `app` on one box cannot collide, which a
# bare basename would allow). `cksum` is POSIX; `tr -c` keeps the basename filesystem-safe. The
# residual this accepts, stated rather than implied: dropping a repo from `DISK_REAPER_REPOS`
# leaves its last record behind, so the reader compares the record's `epoch=` instead of assuming
# the newest pass rewrote every file.
# repo_state_path <state-dir> <prefix> <repo-canon> -> path ("" when there is no state dir)
# ONE derivation for every per-repo record this script keeps in $STATE_DIR. `reap_verdict_path` and the
# back-off stamp are the same question asked twice — "which repo is this record about?" — and they
# used to be answered by two different code paths, one of which (the back-off) was not keyed at all
# (#4371 R2: one global stamp let repo A's fail-closed abort suppress repo B's healthy pass, and let
# repo B's healthy pass CLEAR repo A's alarm). Duplicating the derivation is how the two drift.
repo_state_path() { # <state-dir> <prefix> <repo-canon> -> path
    local dir="$1" prefix="$2" canon="$3" base sum
    [ -n "$dir" ] || return 0
    base="$(basename "$canon" 2>/dev/null)"
    base="$(printf '%s' "$base" | tr -c 'A-Za-z0-9._-' '_')"
    sum="$(printf '%s' "$canon" | cksum 2>/dev/null)" || return 1
    sum="${sum%%[[:space:]]*}"
    case "$sum" in ''|*[!0-9]*) return 1 ;; esac
    printf '%s/%s.%s.%s\n' "$dir" "$prefix" "${base:-repo}" "$sum"
}
reap_verdict_path() { # <state-dir> <repo-canon> -> path ("" when there is no state dir)
    repo_state_path "$1" "$REAP_VERDICT_FILE_NAME" "$2"
}

reap_verdict() {
    local vfile
    vfile="$(reap_verdict_path "$STATE_DIR" "$REPO_CANON")" || vfile=""
    PASS_VERDICT=""
    FREE_MB=""
    local RECORD_OK=1
    if [ "$MODE" != apply ]; then PASS_VERDICT=dry-run; fi
    if [ -z "$PASS_VERDICT" ]; then
        if [ "$REMOVED" -gt 0 ]; then
            PASS_VERDICT=reclaimed
        elif [ "$WT_TOTAL" -lt "$REAP_WT_INEFFECTIVE_MIN_EXAMINED" ]; then
            # ⛔ EXAMINED, not CLASSIFIED (#3041 review, P1). A budget-starved pass classifies a
            # handful and DEFERS the rest, so gating on CLASSIFIED_C reads a pass that examined 52
            # records, decided 2 and removed none as `idle` — the benign verdict, on the exact pass
            # shape that starved pi-cell-4. `examined` is the length of git's own listing, so a
            # deferral-heavy pass is judged on the population it really scanned.
            PASS_VERDICT=idle
        else
            FREE_MB="$(measure_free_mb "$REPO_CANON")"
            if [ -z "$FREE_MB" ]; then
                PASS_VERDICT=unmeasured
            elif [ "$FREE_MB" -lt "$REAP_WT_DISK_FLOOR_MB" ]; then
                PASS_VERDICT=reap-ineffective
            else
                PASS_VERDICT=idle
            fi
        fi
    fi
    # ⛔ A DRY RUN NEVER TOUCHES THE RECORD (#3041 review, P1). It removes nothing BY DEFINITION, so
    # it has evaluated none of the live condition and cannot say whether the condition holds — and
    # `disk-reaper.sh` DEFAULTS to DRY_RUN=1 (`DISK_REAPER_DRY_RUN:-1`, `mode_flag`), so the
    # "delete unless the verdict is reap-ineffective" arm below let a ROUTINE dry run on a full cell
    # erase the armed pass's alarm (measured: armed 11-dirty-repo fixture under the floor wrote the
    # file; an immediate `--dry-run` over the same repo removed it). Silence restored by the entry
    # point's own default mode is the defect this verdict exists to remove.
    if [ "$PASS_VERDICT" = dry-run ]; then return 0; fi
    # The stale-flag half: an `idle`, `reclaimed` or `unmeasured` pass must not leave yesterday's
    # verdict behind — each of them DID evaluate the condition and found it not held.
    if [ "$PASS_VERDICT" != reap-ineffective ]; then
        [ -n "$vfile" ] && rm -f "$vfile" 2>/dev/null
        return 0
    fi
    # Reached only for `reap-ineffective`. No state dir means no place to put the record: say so
    # instead of writing `.tmp.<pid>` into the CURRENT DIRECTORY (the empty-vfile shape the old
    # `tmp="$vfile.tmp.$$"` produced), and touch nothing else.
    if [ -z "$vfile" ]; then
        log "VERDICT reap-ineffective repo=$REPO_CANON examined=$WT_TOTAL classified=$CLASSIFIED_C removed=$REMOVED free_mb=$FREE_MB floor_mb=$REAP_WT_DISK_FLOOR_MB record=NO-STATE-DIR"
        log_line ""
        log_line "⛔ VERDICT: reap-ineffective — this armed pass examined ${WT_TOTAL} record(s), decided ${CLASSIFIED_C} that"
        log_line "   survive it, and removed NONE, while ${FREE_MB}MB is free on $REPO_CANON (< ${REAP_WT_DISK_FLOOR_MB}MB floor)."
        log_line "   ⛔ No per-repo path was available, so NO record was written; this line and SUMMARY are the ONLY statement."
        return 0
    fi
    local tmp
    tmp="$vfile.tmp.$$"
    if {
        printf 'verdict=%s\n' "$PASS_VERDICT"
        printf 'epoch=%s\n' "$(now_epoch)"
        printf 'repo=%s\n' "$REPO_CANON"
        printf 'mode=%s\n' "$MODE"
        printf 'examined=%s\n' "$WT_TOTAL"
        printf 'classified=%s\n' "$CLASSIFIED_C"
        printf 'remove=%s\n' "$REMOVE_C"
        printf 'removed=%s\n' "$REMOVED"
        printf 'failed=%s\n' "$FAILED"
        printf 'free_mb=%s\n' "$FREE_MB"
        printf 'floor_mb=%s\n' "$REAP_WT_DISK_FLOOR_MB"
        printf 'reasons=%s\n' "$(summary_reasons)"
        printf 'remedy=%s\n' "an armed pass examined $WT_TOTAL record(s), decided $CLASSIFIED_C and removed none while only ${FREE_MB}MB is free (< ${REAP_WT_DISK_FLOOR_MB}MB): read the preserve reasons above — a correct preserve and a defect look identical in a summary line, and this file exists because on pi-cell-4 that silence cost 13 hours and every cell's dispatch capacity"
    } >"$tmp" 2>/dev/null; then
        # ⛔ A SWALLOWED WRITE IS NOT A RECORD. This branch fires when free space is under the floor —
        # the one state where ENOSPC is live — so the failure is not hypothetical: `mv` failing here
        # used to fall through to a line claiming the verdict HAD been recorded.
        if mv -f "$tmp" "$vfile" 2>/dev/null; then :; else rm -f "$tmp" 2>/dev/null; RECORD_OK=0; fi
    else
        rm -f "$tmp" 2>/dev/null
        RECORD_OK=0
    fi
    log "VERDICT reap-ineffective repo=$REPO_CANON examined=$WT_TOTAL classified=$CLASSIFIED_C removed=$REMOVED free_mb=$FREE_MB floor_mb=$REAP_WT_DISK_FLOOR_MB record=$([ "$RECORD_OK" = 1 ] && printf '%s' "$vfile" || printf 'NOT-WRITTEN')"
    log_line ""
    log_line "⛔ VERDICT: reap-ineffective — this armed pass examined ${WT_TOTAL} record(s), decided ${CLASSIFIED_C} that"
    log_line "   survive it, and removed NONE, while ${FREE_MB}MB is free on $REPO_CANON (< ${REAP_WT_DISK_FLOOR_MB}MB floor)."
    log_line "   A preserve is not a success: the reasons below are the whole of what blocked reclamation."
    if [ "$RECORD_OK" = 1 ]; then
        log_line "   Recorded at $vfile — a pass that keeps printing this line is a reaper defect, not a healthy pass."
    else
        log_line "   ⛔ The record could NOT be written to $vfile (the write failed — likely the same full disk)."
        log_line "   This line and SUMMARY are then the ONLY statement of the verdict; a missing file is NOT"
        log_line "   evidence that the condition has cleared."
    fi
    return 0
}

# summary_reasons — the preserved reasons as `reason:count,…`, most frequent first.
summary_reasons() {
    [ -n "$PRESERVE_REASONS" ] || { printf 'none'; return 0; }
    printf '%s\n' "$PRESERVE_REASONS" | tr ' ' '\n' | sed '/^$/d' | sort | uniq -c | sort -rn \
        | awk '{printf "%s%s:%s", (n++ ? "," : ""), $2, $1}'
}

# summary_line — the pass's ONE machine-readable tally.
#
# ⛔ TWO identities, and the reason there are two: a DEFERRED record is one the budget stopped the
# pass BEFORE classifying, so adding it to `classified` would claim a decision that was never made
# (measured: a 16-record list with a 1s budget printed `classified=2 … deferred=15`, and
# `2 = 1 + 1 + 15` is arithmetic that does not reconcile). So:
#     classified = remove + preserved      (every record the pass actually DECIDED)
#     examined   = classified + deferred   (`examined` is the length of git's own listing, so this
#                                           one is checkable against WORKTREES= in the footer)
# `preserved` EXCLUDES deferrals, and a deferred REMOVAL is its own counter (`deferred_remove`) — it
# was classified and selected, so folding it into `deferred` deflates `preserved`. A deferred record
# also blocks the end-of-pass prune. `removed`/`failed`/`late_preserved` are APPLY-mode outcomes and
# stay 0 in a dry run; `remove=` is therefore "would remove" in dry-run and "selected" in apply. A
# pass that removes nothing is visible HERE (`examined=51 classified=51 remove=0 preserved=51
# reasons=too-recent:51`), which `REMOVED=0` alone never was — but a tally is not a VERDICT, which is
# what `verdict=` and $STATE_DIR/reap-ineffective add (#3041): a pass can be perfectly self-consistent
# and still be wrong (52 records, 0 removals, 0 bytes free).
summary_line() {
    printf 'SUMMARY examined=%s classified=%s remove=%s preserved=%s deferred=%s deferred_remove=%s removed=%s failed=%s late_preserved=%s prune_blocked=%s reasons=%s main_proof=%s main_ref=%s pr_merged=%s stalled=%s verdict=%s\n' \
        "$WT_TOTAL" "$CLASSIFIED_C" "$REMOVE_C" "$((PRESERVE_C - DEFERRED))" "$DEFERRED" "$DEFERRED_REMOVE" \
        "$REMOVED" "$FAILED" "$LATE_PRESERVE" "$PRUNE_BLOCKED" "$(summary_reasons)" "$MAIN_PROOF" "${MAIN_REF_NAME:-${MAIN_REF:-?}}" "$PR_MERGED_STATE" "$STALLED_N" "${PASS_VERDICT:-?}"
}

# ── main ───────────────────────────────────────────────────────────────
parse_args() {
    while [ $# -gt 0 ]; do
        case "$1" in
            --dry-run) MODE=dry-run; shift ;;
            --apply) MODE=apply; shift ;;
            --list) LIST_ONLY=1; shift ;;
            --repo)
                [ $# -ge 2 ] || { echo "bad --repo: missing value" >&2; exit 2; }
                REPO="$2"; shift 2 ;;
            --aged-days)
                [ $# -ge 2 ] || { echo "bad --aged-days: missing value" >&2; exit 2; }
                REAP_WT_AGED_DAYS="$2"; shift 2 ;;
            --main)
                [ $# -ge 2 ] || { echo "bad --main: missing value" >&2; exit 2; }
                MAIN_REF_OVERRIDE="$2"; shift 2 ;;
            --reap-abandoned-wip) REAP_WT_WIP=1; shift ;;
            --no-reap-abandoned-wip) REAP_WT_WIP=0; shift ;;
            --help|-h) usage; exit 0 ;;
            *) usage >&2; exit 2 ;;
        esac
    done
}

run() {
    local now
    # One EXIT trap for the whole pass, installed BEFORE the first bounded probe:
    # it owns the probe scratch dir, the watchdog timers, the probe output files
    # and the lock. Installing it later (as it was) leaked the scratch dir on
    # every early fail-closed exit.
    # The trap owns every PASS-SCOPED scratch file the pass mints BEFORE the worktree loop, from BOTH
    # sides of this merge (`$PRUNE_START_TMP`/`$PRUNE_NOW_TMP` are minted later and cleared by their
    # own region, so they are deliberately NOT in this list — do not read this as "every file"):
    #   · `$STASH_OUT` / `$REMOTE_DEAD_FILE` — the #2541/#3041 probes (origin/main);
    #   · `$REMOTE_ADV_FILE` — the #3371 per-pass remote head advertisement (the SUCCESS side of the
    #     same cache pattern `$REMOTE_DEAD_FILE` is the failure side of);
    #   · `$CLAIM_MAP` — the registry scratch this pass builds (claims_load), which used to be the ONE
    #     scratch file the trap did not own, so every launchd-scheduled pass left one behind
    #     (agent-infra#2102 review, minor). Guarded because the pass may exit before the registry was
    #     ever loaded.
    trap 'forced_cleanup; tb_watchdogs_reap; tb_bound_cleanup; pr_scratch_cleanup; rm -f "$PS_OUT" "$CWD_OUT" "$GIT_OUT" "$STASH_OUT" "$REMOTE_DEAD_FILE" "$REMOTE_ADV_FILE"; if [ -n "${CLAIM_MAP:-}" ]; then rm -f "$CLAIM_MAP"; fi; lock_release' EXIT
    if [ "$MODE" = unknown ]; then
        if [ "$REAP_WT_DRY_RUN" = "0" ]; then MODE=apply; else MODE=dry-run; fi
    fi
    case "$MODE" in dry-run|apply) ;; *) usage >&2; exit 2 ;; esac

    # Validate every operator-settable number BEFORE it guards anything. A
    # non-numeric timeout would otherwise disable its watchdog and let a probe
    # block forever — the failure mode this tool exists to prevent.
    local v
    for v in REAP_WT_AGED_DAYS:"$REAP_WT_AGED_DAYS" REAP_WT_LIST_TIMEOUT:"$REAP_WT_LIST_TIMEOUT" \
             REAP_WT_STATUS_TIMEOUT:"$REAP_WT_STATUS_TIMEOUT" REAP_WT_PS_TIMEOUT:"$REAP_WT_PS_TIMEOUT" \
             REAP_WT_CWD_TIMEOUT:"$REAP_WT_CWD_TIMEOUT" REAP_WT_GH_TIMEOUT:"$REAP_WT_GH_TIMEOUT" \
             REAP_WT_REMOVE_TIMEOUT:"$REAP_WT_REMOVE_TIMEOUT" REAP_WT_GIT_TIMEOUT:"$REAP_WT_GIT_TIMEOUT" \
             REAP_WT_REMOVE_TIMEOUT:"$REAP_WT_REMOVE_TIMEOUT" REAP_WT_BUDGET_SECONDS:"$REAP_WT_BUDGET_SECONDS" \
             REAP_WT_LOCK_STALE_SECONDS:"$REAP_WT_LOCK_STALE_SECONDS" \
             REAP_WT_MIN_AGE_MINUTES:"$REAP_WT_MIN_AGE_MINUTES" \
             REAP_WT_MAX_DAYS:"$REAP_WT_MAX_DAYS" \
             REAP_WT_MERGED_AGE_DAYS:"$REAP_WT_MERGED_AGE_DAYS" \
             REAP_WT_DF_TIMEOUT:"$REAP_WT_DF_TIMEOUT" \
             REAP_WT_INEFFECTIVE_MIN_EXAMINED:"$REAP_WT_INEFFECTIVE_MIN_EXAMINED" \
             REAP_WT_DISK_FLOOR_MB:"$REAP_WT_DISK_FLOOR_MB" \
             REAP_WT_SCRATCH_AGE_DAYS:"$REAP_WT_SCRATCH_AGE_DAYS" \
             REAP_WT_PRESERVE_KEEP_DAYS:"$REAP_WT_PRESERVE_KEEP_DAYS" \
             REAP_WT_GHOST_AGE_HOURS:"$REAP_WT_GHOST_AGE_HOURS" \
             REAP_WT_WIP_AGE_HOURS:"$REAP_WT_WIP_AGE_HOURS" \
             REAP_WT_STALE_INIT_SECONDS:"$REAP_WT_STALE_INIT_SECONDS"; do
        is_pos_int "${v#*:}" || { echo "bad ${v%%:*}: ${v#*:} (want a non-negative integer)" >&2; exit 2; }
    done
    # ── #4371 R4: the open-first / log-cap / back-off knobs, validated and refused BY NAME ───────────
    # Every one of these is compared in shell ARITHMETIC, and two are multiplied or added before use
    # (`REAP_WT_LOG_MAX_BYTES` is halved for the kept tail; the back-off window is added to an epoch),
    # so a non-numeric or overflow-sized value must die at the door rather than silently disable the
    # bound it names — the `seam_too_large` fail-open recorded at scripts/disk-reaper.sh:697-704.
    # ⛔ LEGACY `REAP_WT_PR_LIMIT` IS VALIDATED AND THEN IGNORED. It bounded the bulk `--state all`
    # read, which no longer exists; it is deliberately NOT forwarded to `--state open` (a live cell's
    # 20000 is rejected by older `gh`, which would turn a fail-closed repo into an outage). The
    # deprecation line itself is emitted from `pr_state_load` so `--list` stays read-only (A10).
    if [ -n "${REAP_WT_PR_LIMIT:-}" ]; then
        { is_strict_dec "$REAP_WT_PR_LIMIT" && awk -v v="$REAP_WT_PR_LIMIT" 'BEGIN{exit !(v >= 1)}'; } \
            || { echo "bad REAP_WT_PR_LIMIT: $REAP_WT_PR_LIMIT (want a positive integer; deprecated — set REAP_WT_OPEN_PR_LIMIT)" >&2; exit 2; }
    fi
    { is_strict_dec "$REAP_WT_OPEN_PR_LIMIT" && awk -v v="$REAP_WT_OPEN_PR_LIMIT" 'BEGIN{exit !(v >= 1 && v <= 10000)}'; } \
        || { echo "bad REAP_WT_OPEN_PR_LIMIT: $REAP_WT_OPEN_PR_LIMIT (want 1..10000)" >&2; exit 2; }
    { is_strict_dec "$REAP_WT_PR_HEAD_LIMIT" && awk -v v="$REAP_WT_PR_HEAD_LIMIT" 'BEGIN{exit !(v >= 1 && v <= 1000)}'; } \
        || { echo "bad REAP_WT_PR_HEAD_LIMIT: $REAP_WT_PR_HEAD_LIMIT (want 1..1000)" >&2; exit 2; }
    { is_strict_dec "$REAP_WT_PR_HEAD_MAX_FAILURES" && awk -v v="$REAP_WT_PR_HEAD_MAX_FAILURES" 'BEGIN{exit !(v >= 1 && v <= 1000)}'; } \
        || { echo "bad REAP_WT_PR_HEAD_MAX_FAILURES: $REAP_WT_PR_HEAD_MAX_FAILURES (want 1..1000)" >&2; exit 2; }
    # `0` is MEANINGFUL for these two (it disables the per-head budget / the cap), so only the UPPER
    # bound and the digit form are enforced. 128 MiB is the ceiling because the kept tail is `cap/2`
    # AND the read-back is one buffer: a larger cap can OOM a small cell at exactly the moment the box
    # is short of everything.
    { is_strict_dec "$REAP_WT_PR_HEAD_MAX_CALLS" && awk -v v="$REAP_WT_PR_HEAD_MAX_CALLS" 'BEGIN{exit !(v >= 0 && v <= 100000)}'; } \
        || { echo "bad REAP_WT_PR_HEAD_MAX_CALLS: $REAP_WT_PR_HEAD_MAX_CALLS (want 0..100000)" >&2; exit 2; }
    { is_strict_dec "$REAP_WT_LOG_MAX_BYTES" && awk -v v="$REAP_WT_LOG_MAX_BYTES" 'BEGIN{exit !(v >= 0 && v <= 134217728)}'; } \
        || { echo "bad REAP_WT_LOG_MAX_BYTES: $REAP_WT_LOG_MAX_BYTES (want 0..134217728 bytes; 0 disables the cap)" >&2; exit 2; }
    # Bound the multiplier itself, and keep retry windows within signed 32-bit seconds.
    awk -v d="$REAP_WT_MAX_DAYS" 'BEGIN{exit !(d <= 1000000)}' \
        || { echo "bad REAP_WT_MAX_DAYS: $REAP_WT_MAX_DAYS (want 0..1000000 days)" >&2; exit 2; }
    { is_strict_dec "$REAP_WT_BACKOFF_SECONDS" && awk -v v="$REAP_WT_BACKOFF_SECONDS" -v d="$REAP_WT_MAX_DAYS" 'BEGIN{exit !(v >= 0 && v <= 2147483647 && v <= d * 86400)}'; } \
        || { echo "bad REAP_WT_BACKOFF_SECONDS: $REAP_WT_BACKOFF_SECONDS (want 0..min(2147483647, REAP_WT_MAX_DAYS*86400) seconds; 0 disables the back-off)" >&2; exit 2; }
    # An explicit free-space witness is a NUMBER or it is a refusal, for the same reason
    # REAP_WT_TREE_TS is: a typo must not silently drop the witness and turn the verdict's
    # disk-pressure test into a comparison against the empty string.
    if [ -n "$REAP_WT_FREE_MB" ]; then
        is_pos_int "$REAP_WT_FREE_MB" || { echo "bad REAP_WT_FREE_MB: $REAP_WT_FREE_MB (want megabytes, a non-negative integer)" >&2; exit 2; }
    fi
    awk -v a="$REAP_WT_AGED_DAYS" -v m="$REAP_WT_MAX_DAYS" 'BEGIN{exit !(a >= 0 && a <= m)}' \
        || { echo "bad --aged-days: out of range (0..$REAP_WT_MAX_DAYS)" >&2; exit 2; }
    # `--aged-days` range is bounded above as well as below. The loop above already REFUSES a
    # non-numeric floor (`is_pos_int`), so what this adds is the upper bound: a value that is numeric
    # but beyond REAP_WT_MAX_DAYS. Same bound, same remedy line, for the merged floor — it governs the
    # common arm now (every squash-landed head), so an out-of-range value must fail here, loudly,
    # rather than silently changing every verdict in the pass.
    awk -v m="$REAP_WT_MERGED_AGE_DAYS" -v x="$REAP_WT_MAX_DAYS" 'BEGIN{exit !(m >= 0 && m <= x)}' \
        || { echo "bad REAP_WT_MERGED_AGE_DAYS: $REAP_WT_MERGED_AGE_DAYS (want 0..$REAP_WT_MAX_DAYS)" >&2; exit 2; }
    # RULE D's cooldown: a non-negative integer of minutes, or a refusal. 0 is MEANINGFUL here (it
    # disables the cap and restores the pre-rule behaviour), so it is `is_pos_int`, not a >0 test —
    # and a value that cannot be COMPARED must die at the door rather than silently removing the cap
    # (the `REAP_AW_GITLESS_MAX` shape: `[ "$X" -gt 0 ]` on a non-numeric is a usage error at worst,
    # but an empty value compares as 0 and would read as "the operator disabled it").
    is_pos_int "$REAP_WT_DISPOSABLE_AGE_MINUTES" \
        || { echo "bad REAP_WT_DISPOSABLE_AGE_MINUTES: $REAP_WT_DISPOSABLE_AGE_MINUTES (want minutes, a non-negative integer; 0 disables the disposable-clean floor)" >&2; exit 2; }
    # ⛔ AND IT IS BOUNDED ABOVE, not merely digit-checked. The floor is computed as
    # `minutes * 60` in shell ARITHMETIC, so a digit string big enough to overflow makes `disp_s`
    # NEGATIVE — `disp_s < floor_s` is then true, `floor_s` becomes negative, and every
    # `[ "$floor_s" -gt 0 ]` gate is false. The floor silently DISAPPEARS and the pass reaps clean
    # non-merged checkouts at any age, while the row prints `floor=0m(…)` as if that were ordinary.
    # That is the `seam_too_large` fail-open recorded at scripts/disk-reaper.sh:697-704 ("a digit
    # string above intmax_t passes the case below and then makes the comparison itself error, which
    # is the SAME fail-open one size class up"), one seam over. The ceiling is the SAME bound the day
    # dials carry, expressed in this dial's unit (REAP_WT_MAX_DAYS days = REAP_WT_MAX_DAYS*1440
    # minutes) — a REAP_WT_MAX_DAYS large enough for the DAY arithmetic itself to overflow is already
    # outside what the day dials survive, and is what A14h/A14k refuse.
    awk -v d="$REAP_WT_DISPOSABLE_AGE_MINUTES" -v x="$REAP_WT_MAX_DAYS" 'BEGIN{exit !(d >= 0 && d <= x * 1440)}' \
        || { echo "bad REAP_WT_DISPOSABLE_AGE_MINUTES: $REAP_WT_DISPOSABLE_AGE_MINUTES (want 0..REAP_WT_MAX_DAYS*1440 minutes)" >&2; exit 2; }
    # An unrecognised proof mode must not silently become "local" OR "auto": one skips the remote
    # read, the other opens a network call, and neither is what the operator asked for.
    case "$REAP_WT_MAIN_PROOF" in
        auto|local) ;;
        *) echo "bad REAP_WT_MAIN_PROOF: $REAP_WT_MAIN_PROOF (want auto|local)" >&2; exit 2 ;;
    esac
    # An explicit age witness is a NUMBER or it is a refusal: a typo must not
    # silently drop the witness and leave rule 7 measuring HEAD's commit date.
    if [ -n "${REAP_WT_TREE_TS:-}" ]; then
        is_pos_int "$REAP_WT_TREE_TS" || { echo "bad REAP_WT_TREE_TS: $REAP_WT_TREE_TS (want epoch seconds)" >&2; exit 2; }
    fi

    # ONE reusable scratch file for every bounded git probe in the pass. The
    # property probes run PER WORKTREE, so a per-call mktemp would add forks to
    # the tool that exists to unload the host; a single file is truncated by
    # each run_bounded call and is owned by the EXIT trap.
    GIT_OUT="$(mktemp "${TMPDIR:-/tmp}/pi-reap-git.XXXXXX")" || GIT_OUT=""
    if [ -z "$GIT_OUT" ]; then
        echo "FAIL-CLOSED abort: cannot create the probe scratch file (exit 3)" >&2
        exit 3
    fi
    # The pass's dead-remote cache (#3041). A file, because the probe runs inside a command
    # substitution. ⛔ A scratch file that cannot be created no longer just costs time: since #3371 the
    # `remote_advertise` write-failure path leans on `remote_mark_dead` to suppress a TORN snapshot,
    # and with no REMOTE_DEAD_FILE that suppression is a silent no-op. Safety therefore does NOT rest
    # on it — the truncation inside `remote_advertise` is what makes a torn snapshot unreadable — so a
    # missing cache is still "slower, never less safe".
    REMOTE_DEAD_FILE="$(mktemp "${TMPDIR:-/tmp}/pi-reap-deadremotes.XXXXXX")" || REMOTE_DEAD_FILE=""
    # The per-pass REMOTE HEAD ADVERTISEMENT cache (#3371) — one `ls-remote --heads` per remote,
    # shared by every candidate. A scratch file that cannot be created disables the cache, and a
    # disabled cache makes `remote_advertise` answer "no snapshot", i.e. every such row keeps
    # `remote-only-ref`/PRESERVE: degraded, never a removal.
    REMOTE_ADV_FILE="$(mktemp "${TMPDIR:-/tmp}/pi-reap-remoteadv.XXXXXX")" || REMOTE_ADV_FILE=""

    # ⛔ REPO IS NAMED, NEVER ASSUMED — AND THERE IS NO `$PWD` DEFAULT (that default was the defect).
    # `$PWD` is not even a fact about the repo: it is whatever directory the CALLER happened to stand
    # in. Under launchd it is `/`, which IS a real directory — so `canonicalize` accepts it and the pass
    # then fails several probes later as "not a git repository: /", nowhere near the cause. A launchd
    # job must name its repo (`--repo`), and a manual run falls back to the box's `REPO` — set once, in
    # the plist or in the cell's keys.env, never per script.
    # The ONE resolver is `repo-slug.sh`'s `resolve_repo`, which refuses BY NAME when REPO is absent or
    # is not a checkout. Candidates are tried BESIDE THIS SCRIPT FIRST (repo-target.sh's order: the tree
    # the script came from is the trustworthy one), then the operator's `$AGENT_INFRA_PATH`; an entry is
    # accepted only if it actually DEFINES `resolve_repo`, so a STALE copy cannot shadow a good one and
    # leave this consolidation silently inert — measured: with `AGENT_INFRA_PATH` naming a checkout that
    # predates `resolve_repo`, sourcing the first existing candidate left the resolver undefined and the
    # reaper answered with the OLD refusal.
    # The FARM copy (`~/.pi/agent/scripts/`) is a flat tree with no `orchestrator-harness` subtree, so
    # only the SECOND candidate can match there — and it does: since ai#1552 the farm delivers
    # `repo-slug.sh` beside this script, so that box resolves like any other. It also always arrives with
    # `--repo` from its launchd template — so an UNRESOLVED REPO is the only
    # case that may not proceed, and an already-named one keeps the validation four lines below
    # (`rev-parse --git-common-dir`, which proves strictly more than resolve_repo's toplevel probe).
    _repo_lib_stale=""
    for _cand in "${REAP_WT_REPO_SLUG_LIB:-}" \
                 "$SELF_DIR/orchestrator-harness/repo-slug.sh" \
                 "$SELF_DIR/repo-slug.sh" \
                 "${AGENT_INFRA_PATH:-}/scripts/orchestrator-harness/repo-slug.sh"; do
        [ -n "$_cand" ] || continue
        [ -f "$_cand" ] || continue
        # shellcheck disable=SC1090
        . "$_cand" 2>/dev/null || continue
        command -v resolve_repo >/dev/null 2>&1 && break
        # A file that sources cleanly but defines nothing is not the resolver — try the next one.
        unset -f resolve_repo 2>/dev/null || true
        _repo_lib_stale="$_repo_lib_stale $_cand"
    done
    if command -v resolve_repo >/dev/null 2>&1; then
        REPO="$(resolve_repo)" || exit $?
    elif [ -z "$REPO" ]; then
        echo "FAIL-CLOSED abort: REPO is unset and no repo-slug.sh defining resolve_repo (the ONE resolver) was found — looked beside this script ($SELF_DIR/orchestrator-harness, $SELF_DIR), in \$AGENT_INFRA_PATH, and in \$REAP_WT_REPO_SLUG_LIB.${_repo_lib_stale:+ STALE copies with no resolve_repo:$_repo_lib_stale.} Pass --repo <path>, or set REPO to the checkout this pass should reap (exit 2)" >&2
        exit 2
    fi
    REPO_CANON="$(canonicalize "$REPO")"
    [ -n "$REPO_CANON" ] || { echo "not a directory: $REPO" >&2; exit 2; }
    local common
    run_bounded "$REAP_WT_GIT_TIMEOUT" "$GIT_OUT" \
        "$GIT_BIN" -C "$REPO_CANON" rev-parse --git-common-dir
    [ $? = 0 ] || { echo "not a git repository: $REPO_CANON" >&2; exit 2; }
    common="$(head -1 "$GIT_OUT" 2>/dev/null)"
    [ -n "$common" ] || { echo "not a git repository: $REPO_CANON" >&2; exit 2; }
    case "$common" in
        /*) : ;;
        *) common="$REPO_CANON/$common" ;;
    esac
    COMMON_DIR="$(canonicalize "$common")"
    [ -n "$COMMON_DIR" ] || COMMON_DIR="$common"
    # The main worktree is the FIRST entry of `git worktree list` (git
    # documents that order). Deriving it from `--git-common-dir` by stripping
    # `/.git` breaks for submodules and --separate-git-dir, which would leave
    # the main checkout unrecognised and offered for removal.
    wt_z_probe
    WT_LIST=""
    if ! wt_list_load; then
        echo "FAIL-CLOSED abort: git worktree list failed (exit 3)" >&2
        log "FAIL-CLOSED abort: git worktree list failed (exit 3)"
        exit 3
    fi
    # ⛔ AN EMPTY LIST IS NOT A HEALTHY PASS (#4529 review). `git worktree list` ALWAYS records at
    # least the main (or bare) worktree, so ZERO records means the enumeration answered nothing —
    # and a pass that goes on to publish `examined=0 classified=0 remove=0 preserved=0 reasons=none`
    # is the "a no-op pass is indistinguishable from a healthy one" shape this PR exists to remove,
    # now wearing a machine-readable tally that makes it look measured. The sibling delegate refuses
    # exactly this state (`reap-lane-venvs.sh`: "reports no worktrees at all — that cannot be true of
    # a checkout (exit 3)"); this arm must not be the weaker one. It is checked BEFORE MAIN_CANON's
    # fallback (which would silently invent a main) and before `--list` can print an empty success.
    if [ -z "$WT_LIST" ]; then
        echo "FAIL-CLOSED abort: git worktree list reported no worktrees — that cannot be true of a checkout (exit 3)" >&2
        log "FAIL-CLOSED abort: git worktree list reported no worktrees (exit 3)"
        exit 3
    fi
    MAIN_CANON="$(printf '%s\n' "$WT_LIST" | head -1 | cut -f1 | while IFS= read -r p; do canonicalize "$p"; done)"
    [ -n "$MAIN_CANON" ] || MAIN_CANON="$REPO_CANON"
    SELF_CWD_CANON="$(canonicalize "$PWD")"
    now="$(now_epoch)"
    MAIN_REF="$(resolve_main_ref)"
    # The remote's own advertised default branch OUTRANKS the local ref chain: `origin/main` is a
    # cache, and a pass that proves "merged into main" against a stale cache is a false PASS one
    # layer down. Failure is not fatal — every arm falls back to MAIN_REF and says so.
    resolve_remote_main

    if [ "$LIST_ONLY" = 1 ]; then
        while IFS=$'\t' read -r p h b f; do
            [ -n "$p" ] || continue
            case ",$f," in *,poison,*) b="(unparseable)" ;; esac
            printf '%s\t%s\t%s\n' "$p" "$h" "${b#refs/heads/}"
        done <<<"$WT_LIST"
        exit 0
    fi

    mkdir -p "$STATE_DIR" 2>/dev/null || true
    if [ "$MODE" = apply ] && ! : >>"$REAP_WT_LOG" 2>/dev/null; then
        echo "FAIL-CLOSED abort: REAP_WT_LOG unwritable ($REAP_WT_LOG) (exit 3)" >&2
        exit 3
    fi
    # ⛔ THE BACK-OFF STAMP IS PER REPO (#4371 R2). Derived HERE — the first point where REPO_CANON is
    # known — and only when the operator did not name a file. `repo_state_path` gives the same
    # `<prefix>.<basename>.<cksum>` shape the verdict record already uses, so one repo's fail-closed
    # abort can neither silence a healthy sibling nor be cleared by it.
    if [ -z "${REAP_WT_BACKOFF_FILE:-}" ]; then
        REAP_WT_BACKOFF_FILE="$(repo_state_path "$STATE_DIR" "reap-backoff" "$REPO_CANON")" || REAP_WT_BACKOFF_FILE=""
    fi
    # ⛔ THE LOG IS CAPPED BEFORE THE PASS WRITES ANYTHING (#4371): the file this pass grows lives on
    # the disk the pass exists to reclaim.
    cap_reap_log
    # ⛔ THE BELOW-FLOOR BACK-OFF (#4371). A pass that ABORTED fail-closed while the checkout's
    # filesystem was under the floor left a stamp; a later pass inside that window, still under the
    # floor, must not re-run and write another pass of log while reclaiming nothing. It says ONE line,
    # keeps the fail-closed exit code (3 — not a false PASS), and leaves every checkout untouched.
    if _bo="$(backoff_active)"; then
        _bo_free="$(measure_free_mb "$REPO_CANON")"
        case "$_bo_free" in ''|*[!0-9]*) _bo_free="" ;; esac
        if [ -n "$_bo_free" ] && [ "$_bo_free" -lt "$REAP_WT_DISK_FLOOR_MB" ]; then
            # ⛔ THE SKIP IS NAMED TO THE CALLER, in the token vocabulary it already parses, so
            # `disk-reaper.sh` reports `skipped=<repo> reason=backoff` for THIS repo instead of reading
            # a silent exit 3 as a crash of the whole pass.
            echo "SKIPPED-REPO: skipped=${REPO_CANON:-$REPO} reason=backoff" >&2
            log "BACKOFF active until=$_bo free_mb=$_bo_free floor_mb=$REAP_WT_DISK_FLOOR_MB — one line instead of another pass (a fail-closed pass on a full box is a net consumer of the disk it reclaims); nothing touched"
            log "MODE=$MODE NOW=$(now_epoch) WORKTREES=? REMOVE=0 PRESERVE=0 REMOVED=0 FAILED=0 CLASSIFIED=0 GH=backoff PR_MERGED=unavailable VERDICT=backoff FREE_MB=$_bo_free"
            exit 3
        fi
        # The floor is not bound any more (space appeared, or the box is not short): the stamp's
        # condition is gone, so drop it and run a real pass.
        backoff_clear
        log "BACKOFF released (free_mb=${_bo_free:-unmeasured} floor_mb=$REAP_WT_DISK_FLOOR_MB) — a full pass runs"
    fi
# ── enforce LOCK_STALE > BUDGET before the lock is taken (#2541 review, P2)
    if is_pos_int "$REAP_WT_BUDGET_SECONDS" && is_pos_int "$REAP_WT_LOCK_STALE_SECONDS" \
            && [ "$REAP_WT_LOCK_STALE_SECONDS" -le "$REAP_WT_BUDGET_SECONDS" ]; then
        REAP_WT_LOCK_STALE_CLAMPED="$(( REAP_WT_BUDGET_SECONDS * 4 ))"
        REAP_WT_LOCK_STALE_NOTE="REAP_WT_LOCK_STALE_SECONDS=$REAP_WT_LOCK_STALE_SECONDS did not exceed REAP_WT_BUDGET_SECONDS=$REAP_WT_BUDGET_SECONDS (a live owner's lock is broken by an age test that ignores the budget) — RAISED to $REAP_WT_LOCK_STALE_CLAMPED (4x the budget)"
        REAP_WT_LOCK_STALE_SECONDS="$REAP_WT_LOCK_STALE_CLAMPED"
    fi
    # ⛔ A clamped lock horizon is REPORTED, never applied silently: it is an operator
    # misconfiguration being corrected, and the artifact must say so. It is emitted
    # HERE — before the lock is taken, not after it — because the clamp is applied
    # BEFORE `lock_acquire` decides whether the lock is stale (that order is what
    # keeps a live owner protected). A pass that then ABORTS on the lock would
    # otherwise be corrected invisibly: the abort is about the lock, not the clamp,
    # and a reader must still be able to see that the horizon in force was not the
    # one configured.
    [ -n "${REAP_WT_LOCK_STALE_NOTE:-}" ] && log_line "WARN $REAP_WT_LOCK_STALE_NOTE"
    if ! lock_acquire; then
        echo "FAIL-CLOSED abort: lock held ($LOCK_DIR) (exit 3)" >&2
        exit 3
    fi

    log "==== pi-reap-worktrees pass: MODE=$MODE repo=$REPO_CANON aged=${REAP_WT_AGED_DAYS}d main=${MAIN_CANON} now=$now ===="
    # Resolve the archive root ONCE, here, so every removal in this pass uses the same root and the
    # prune bounds exactly what the pass can write (the removals run in subshells, so a cache set
    # inside one dies with it — review of #3405 round 3, P3).
    if [ "${REAP_WT_PRESERVE:-1}" != 0 ]; then
        PRESERVE_ROOT_RESOLVED="$(preserve_dir_resolve)" || {
            log "PRESERVE-FAIL no writable archive root (configured '$REAP_WT_PRESERVE_DIR', fallbacks '${REAP_WT_PRESERVE_FALLBACKS:-<disabled>}') — every removal this pass FAILS rather than deletes unarchived"
            PRESERVE_ROOT_RESOLVED=""
        }
    fi
    # Bound the archive this pass writes (review of #3405 round 2, P2): the preserve directory is a NEW
    # sink on the reclaim path, so it is pruned oldest-first under REAP_WT_PRESERVE_KEEP_DAYS — across
    # EVERY root an archive can land in, not only the configured one (round 3, P2). Runs under the
    # lock, so two passes cannot prune the same tree; a dry run only reports.
    prune_preserve_archive
    WT_TOTAL="$(printf '%s\n' "$WT_LIST" | sed '/^$/d' | wc -l | tr -d ' ')"

    # ROTATION — see rotate_records(). The offset lives in the state dir so it
    # survives passes; a pass that exhausts its budget advances it by what it
    # actually consumed, so the deferred tail is reached next time instead of
    # never. WT_LIST itself is left untouched: the pre-prune re-read appends to
    # it and compares it as a SET.
    #
    # ⛔ THE OFFSET IS A PER-REPO DATUM — it is an INDEX into THIS repo's
    # `git worktree list`, and `disk-reaper.sh` drives one reaper per repo through
    # ONE shared REAP_WT_STATE_DIR, so a repo-agnostic filename made each repo's
    # pass consume and overwrite its neighbour's cursor (offset_A % n_B). The
    # cursor then indexes an unrelated list on every alternation, and a repo whose
    # offset keeps landing near the head reintroduces the exact same-tail
    # starvation this rotation exists to remove. Key it by REPO_CANON.
    #
    # ⛔ THE KEY IS THE OFFSET'S ALONE — it does NOT imply a per-repo LOCK, and the
    # lock is NOT per-repo (review note, #2541). `LOCK_DIR="$STATE_DIR/pi-reap-worktrees.lock"`
    # carries no repo component and disk-reaper.sh hands every repo the same state
    # dir, so two repos' passes DO contend: a young or unverifiable lock fail-closes
    # the next pass at `lock_acquire`. An earlier draft of this comment cited the
    # lock as the precedent for the keying; that was wrong, and a reader would have
    # concluded that per-repo passes never block one another.
    OFFSET_FILE="$STATE_DIR/pi-reap-worktrees$(printf '%s' "$REPO_CANON" | cksum | cut -d' ' -f1).offset"
    WT_OFFSET="$(cat "$OFFSET_FILE" 2>/dev/null || echo 0)"
    case "$WT_OFFSET" in ''|*[!0-9]*) WT_OFFSET=0 ;; esac
    WT_ORDER="$WT_LIST"
    ROTATE_ON=0
    case "$REAP_WT_ROTATE" in
        1|true|yes|TRUE|YES) ROTATE_ON=1 ;;
        # ⛔ ANY OTHER VALUE IS OFF, AND IT IS SAYABLE. The pre-fix test was
        # `[ "$REAP_WT_ROTATE" = 1 ]`, so `true`/`yes`/`01` silently restored the
        # starve-the-tail behaviour with no line in the pass artifact a reader
        # could find.
        0|false|no|FALSE|NO) ROTATE_ON=0 ;;
        # NOTE: `''` is NOT listed here and cannot be reached — the declaration
        # above is `${REAP_WT_ROTATE:-1}`, so an empty value is already `1`. Listing
        # it (as an earlier revision did) made this arm look reachable and hid the
        # fact that an empty value means ROTATE ON.
        *) ROTATE_ON=0
           log_line "WARN REAP_WT_ROTATE='$REAP_WT_ROTATE' is not a recognised boolean — ROTATION IS OFF for this pass (the stable order's tail can starve)" ;;
    esac
    if [ "$ROTATE_ON" = 1 ]; then
        WT_ORDER="$(rotate_records "$WT_LIST" "$WT_OFFSET")"
        # A rotation that produced nothing must NEVER become a silent no-op
        # pass: fall back to the unrotated list, which is the pre-fix behaviour.
        #
        # ⛔ O(1) emptiness test ONLY. Do NOT write this as a whitespace
        # substitution of a POSIX character class (`//[[:space:]]/`, and equally
        # `//[[:blank:]]/` or `//[[:space:][:punct:]]/`): bash's pattern
        # substitution with a class inside a bracket expression is catastrophic on
        # a large string and is PURE SHELL CPU with NO child process, so it looks
        # exactly like a wedged lane. MEASURED on a 72 KB worktree list (564
        # rows): 772 min real / 577 min user CPU, one core, no children — it
        # silently turned every full-size pass into a hang that classified ZERO
        # records while reading as 79% CPU. `[ -n "$x" ]` is O(1) and is all this
        # guard needs: the list is tab-separated records, so an all-whitespace
        # value can only arise from an input that also has WT_TOTAL=0, and that
        # case is already handled below.
        [ -n "$WT_ORDER" ] || WT_ORDER="$WT_LIST"
    fi
    # ⛔ ROTATION IS RECORDED, not just done: `ROTATE on=… offset=… total=…` is
    # the only line from which "did rotation run, and where is the cursor?" can be
    # answered out of a pass artifact.
    log_line "ROTATE on=$ROTATE_ON offset=$WT_OFFSET total=$WT_TOTAL offset-file=$OFFSET_FILE"

    # PR state is now needed for EVERY real record, not only for the ones with a
    # branch: rule 4 matches a DETACHED head by its commit sha (a detached head
    # has no branch name, and that is exactly the class that sat unprovable on
    # cell-4 for days — #2721). A BARE record is the main repo's own and never a
    # candidate, so its PR state is never consulted.

    local need_pr=0 p h b f
    while IFS=$'\t' read -r p h b f; do
        [ -n "$p" ] || continue
        [ "$b" = "BARE" ] || { need_pr=1; break; }
    done <<<"$WT_LIST"
    if [ "$need_pr" = 1 ]; then
        if ! pr_state_load; then
            # ⛔ THE REASON, NOT A GUESS — and it is MACHINE-READABLE. The first line names the gate,
            # the second carries `skipped=<repo> reason=<token>` for the caller (disk-reaper.sh reads
            # it to report a per-repo skip and keep reclaiming the repos it CAN verify), and the third
            # is the remedy for THIS cause. `skipped=` is on stderr like every other abort line and
            # `run_class` merges both streams, so the entry point sees it either way.
            echo "FAIL-CLOSED abort: the PR-state gate cannot be verified for this repo (exit 3)" >&2
            echo "SKIPPED-REPO: skipped=${REPO_CANON:-$REPO} reason=${PR_SKIP_REASON:-unknown}" >&2
            echo "   ${PR_SKIP_REMEDY:-set REAP_WT_REPO_SLUG, or replace the origin remote with a GitHub URL}" >&2
            echo "   NOTHING in this repo was touched: a checkout whose PR state is unknown is never removed (the other repos in the pass are unaffected)" >&2
            echo "   (#2354: the scheduled pass must use the REAL gh — a wedged interactive shim is a" >&2
            echo "   deployment defect, not a reason to skip the veto; nothing is removed)" >&2
            log "FAIL-CLOSED abort: PR-state gate unverifiable for ${REPO_CANON:-$REPO} (reason=${PR_SKIP_REASON:-unknown}) with candidates (exit 3)"
            pr_merged_state_from_gh
            backoff_arm "pr-gate-unverifiable:${PR_SKIP_REASON:-unknown}"
            print_footer "$now"
            exit 3
        fi
    else
        GH_STATE="na"; GH_OK=1; PR_APPLICABLE=0
    fi
    # The pass's PR-state read IS the merged evidence (rules 4-6: a squash-merged head is never an
    # ancestor of main, so PR state is the only proof available). Record whether it was answerable, so
    # a consumer can tell `pr_merged=ok` (read, answered) from `pr_merged=unavailable` (never read).
    pr_merged_state_from_gh

    if ! ps_load; then
        echo "FAIL-CLOSED abort: ps enumeration failed or empty — cannot verify the live-reference gate (exit 3)" >&2
        log "FAIL-CLOSED abort: ps enumeration failed/empty (exit 3)"
        print_footer "$now"
        exit 3
    fi
    self_pid_tree_load
    cwd_probe_load
    stash_index_load
    remote_state_load

    # ── the claim registry (#2033), read ONCE per pass ───────────────────────────────────────────
    # Only needed when some record's branch names an issue number (i.e. a lane-owned record could be
    # in play). A failure here is NOT an abort: it makes the lane-residue classes abstain, which is
    # the fail-closed direction, while every other class keeps the verdicts it had before.
    local need_claims=0
    while IFS=$'\t' read -r p h b f; do
        [ -n "$b" ] || continue
        case "$b" in refs/heads/*) ;; *) continue ;; esac
        [ -n "$(lane_issue_of "$b")" ] && { need_claims=1; break; }
    done <<<"$WT_LIST"
    if [ "$need_claims" = 1 ]; then
        claims_load || log "CLAIMS abstain this pass: lane-residue classes will PRESERVE with reason=claim-unverified"
    else
        CLAIMS_STATE="na"
    fi

    # ⛔ THIS BLOCK IS `log_line`, NOT `say` (merge of #2033 × origin/main). The branch wrote these
    # notes with a `say` command that DOES NOT EXIST in this file — the base had no `say` at all,
    # `log_line` is the function (measured: `pi-reap-worktrees.sh: line 3883: say: command not
    # found`, on every pass, on every Linux cell; on macOS it is worse, because `say` is the
    # text-to-speech binary, so the operator notes were SPOKEN and never printed). origin/main had
    # independently renamed the same notes to `log_line`, so the auto-merge left both copies and the
    # broken one first. The surviving copy below is origin/main's block with the branch's text —
    # including the one sentence that CONTRADICTS main's old wording ("branch refs are never deleted
    # by this tool"), which #2033 overrides for the 0-ahead lane ref only, as the header records.
    log_line "rules: 1 live-holder KEEP · 2 dirty KEEP · 3 ancestor-of-main REMOVE · 4 PR-MERGED REMOVE ·"
    log_line "       5 PR-CLOSED KEEP(named) · 6 no-PR KEEP(named) · 7 younger-than-${REAP_WT_MIN_AGE_MINUTES}m KEEP ·"
    log_line "       L lane residue (ghost-zero-ahead / abandoned-wip / interrupted-add) ·"
    log_line "       P pre-existing gates (main/self/locked/open-PR/revocable-ref/pin-tree). Every row prints rule= and proof=."
    log_line ""
    log_line "note: \`git worktree remove\` deletes the CHECKOUT. A LANE-owned ref (feat/<N>-tm) that is 0 commits"
    log_line "      ahead of main is ALSO deleted, by atomic compare-and-delete, because that ref is the residue the"
    log_line "      collision pre-flight reads (#2033). Every other branch ref survives — \`git branch -D\` is never run,"
    log_line "      and a --force removal only ever follows a VERIFIED backup (--reap-abandoned-wip / interrupted-add)."
    log_line "note: no byte-savings figure is reported — a per-worktree .venv shares blocks with the uv"
    log_line "      cache on SOME machines (APFS clonefile, or a hardlink) and is REAL on others"
    log_line "      (Linux/overlayfs, a cache on another volume — measured 2026-10-16: du 22.0 MB vs df"
    log_line "      +0.6 MB when cloned; du 5,647 MiB vs df 5.90 GB real, ratio 1.004). The deliverable"
    log_line "      win is FILE COUNT. Real bytes are measured per machine, never inferred from du:"
    # The probe is FARMED (pi-bootstrap/setup.sh fleet_srcs) because cells run this reaper from
    # $DEST/scripts, not from a checkout — so a repo-relative `scripts/...` hint would not resolve
    # where this line is actually read. Name the SIBLING this script was invoked as (#1858 review P2).
    log_line "      bash ${SELF_DIR:+$SELF_DIR/}worktree-disk-probe.sh --help   (#1851)"
    log_line ""

    local elapsed=0 crumb verdict reason detail rc _bk _gd _need_bk _bd _bdrc REMOTE_HOLDS_ROW=0
    # The budget clock starts HERE, not at `now`: see the BOUNDEDNESS note in
    # the header. `now` stays the single ageing reference for the whole pass.
    START_EPOCH="$(now_epoch)"
    while IFS=$'\t' read -r p h b f; do
        [ -n "$p" ] || continue
        # Reset per record: the marker exists ONLY to decide whether this row gets its own
        # `REMOTE-HOLDS …` audit line below (it is assigned from the row's reason/detail and read
        # there, then reset). ⛔ It does NOT gate the prune and must not: A26c pins BOTH arms of that
        # decision — a `remote-holds` row does NOT set PRUNE_BLOCKED, exactly like `remote-only-ref`
        # — so a stale value here could only corrupt an audit line, never a reclaim. (#3058 review,
        # P2: this comment used to point at a "PRUNE_BLOCK arm below" that does not exist, which read
        # as a prune gate that is not there and invited either a wrong conclusion or a wrong removal.)
        REMOTE_HOLDS_ROW=0
        elapsed="$(( $(now_epoch) - START_EPOCH ))"
        if [ "$REAP_WT_BUDGET_SECONDS" -gt 0 ] && [ "$elapsed" -ge "$REAP_WT_BUDGET_SECONDS" ]; then
            log_line "preserve $p"
            log_line "         reason=deferred  pass budget ${REAP_WT_BUDGET_SECONDS}s exhausted — not classified"
            log "DEFERRED $p (budget)"
            # CRITICAL: a deferred record is UNCLASSIFIED, so we cannot know
            # whether it is also prunable. A global `git worktree prune` would
            # therefore sweep it up — and for a gone checkout whose detached
            # HEAD is on no ref, that deregisters the last holder of that
            # commit (the very P0 the commits-survive gate exists to prevent).
            PRUNE_BLOCKED=1
            PRESERVE_C=$((PRESERVE_C + 1)); DEFERRED=$((DEFERRED + 1))
            continue
        fi
        crumb="$(classify_one "$p" "$h" "$b" "$f" "$now")"
        verdict="$(printf '%s' "$crumb" | cut -f1)"
        reason="$(printf '%s' "$crumb" | cut -f2)"
        detail="$(printf '%s' "$crumb" | cut -f4- | tr '\n' ' ')"
        # A CLASSIFIED record is one the pass actually DECIDED. A deferred record below increments
        # PRESERVE_C but never reaches here, which is why `classified = remove + preserved` is the
        # identity the SUMMARY line advertises and `examined = classified + deferred` is the second.
        CLASSIFIED_C=$((CLASSIFIED_C + 1))
        report_row "$verdict" "$p" "$reason" "$detail"
        if [ "$verdict" = "remove" ]; then
            REMOVE_C=$((REMOVE_C + 1))
            log "CLASSIFY remove $p reason=$reason $detail"
            if [ "$reason" = "prunable" ] && [ "$MODE" = apply ]; then PRUNE_WANTED=$((PRUNE_WANTED + 1)); fi
            if [ "$MODE" = apply ]; then
                elapsed="$(( $(now_epoch) - START_EPOCH ))"
                if [ "$REAP_WT_BUDGET_SECONDS" -gt 0 ] && [ "$elapsed" -ge "$REAP_WT_BUDGET_SECONDS" ]; then
                    log_line "         NOT REMOVED (pass budget exhausted) — will be re-classified next pass"
                    log "DEFERRED-REMOVE $p (budget)"
                    # Its removal did not happen, so the end-of-pass prune must
                    # not run either: for a `prunable` row the prune IS the
                    # removal, and it has no path filter.
                    PRUNE_BLOCKED=1
                    DEFERRED_REMOVE=$((DEFERRED_REMOVE + 1))
                    continue
                fi
                if [ "$reason" = "prunable" ]; then
                    # Deferred to the single end-of-pass `git worktree prune`
                    # below: prune has no path filter, so it must not run while
                    # any unclassified (deferred) or preserved record could
                    # also be prunable. REMOVED is incremented ONLY if the
                    # prune actually ran — otherwise the report would claim a
                    # removal that never happened.
                    log_line "         REMOVES — pending the end-of-pass \`git worktree prune\` (a global prune has no path filter)"
                    log "PRUNE-PENDING $p"
                else
                    # ── a DIRTY removal is BACKUP-FIRST, or it does not happen (#2033) ─────────
                    # `abandoned-wip` and `interrupted-add` are the two classes whose tree is not
                    # clean. The backup is not advisory: `backup_before_removal` VERIFIES every
                    # component it wrote, and a verification failure preserves the record and counts
                    # as a failure (exit 4) — nothing was removed, and the operator is told why.
                    _bk=""; _need_bk=0
                    case "$reason" in abandoned-wip|interrupted-add) _need_bk=1 ;; esac
                    if [ "$_need_bk" = 1 ]; then
                        if ! _gd="$(tb_timeout 1 "$GIT_BIN" -C "$p" rev-parse --path-format=absolute --git-dir)" ||
                                [ "${_gd%/*}" != "$COMMON_DIR/worktrees" ] ||
                                ! payload_stamp "$p" "" "$_gd" "$reason" >/dev/null; then
                            REMOVE_SKIP_VERDICT=backup-changed
                            log "REMOVE-SKIP $p payload exceeds stamp limit or unreadable"
                            rc=2
                        elif _bk="$(stampable_backup "$p" "$b" "$h" "$reason" "$_gd")"; then
                            log "BACKUP ok $p -> ${_bk%/*}"
                            log_line "         BACKUP verified -> ${_bk%/*}"
                            # Forced removal bypasses remove_one. Recheck holders here too,
                            # retaining the verified backup if a new holder appeared.
                            if holder_recheck "$p" "$h" "$b"; then
                                remove_one_forced "$p" "$h" "$b" "$reason" "$_bk"; rc=$?
                            else
                                rc=2
                            fi
                        elif [ "$?" = 2 ]; then
                            REMOVE_SKIP_VERDICT=backup-changed
                            log "REMOVE-SKIP $p payload and backup exceed stamp limit or unreadable"
                            rc=2
                        else
                            log_line "         PRESERVED — the backup did NOT verify, so nothing was removed (reason=$reason; see $REAP_WT_LOG)"
                            log "BACKUP-UNVERIFIED-KEEP $p reason=$reason"
                            FAILED=$((FAILED + 1))
                            continue
                        fi
                    else
                        # ⛔ A `remote-holds` ROW IS RE-PROVED AT THIS INSTANT (#3371 review, P1): its
                        # warrant is a NETWORK fact ("the remote still advertises this head"), the row
                        # was classified against a snapshot that can be minutes old, and this class is
                        # removed with NO BACKUP. See `remote_holds_recheck`. rc=2 is the file's
                        # existing "the evidence changed, preserved" arm — never exit 4.
                        if remote_holds_recheck "$p" "$h" "$reason" "at classification"; then
                            remove_one "$p" "$h" "$b" "$reason"; rc=$?
                        else
                            case "$reason" in remote-holds:*) REMOVE_SKIP_VERDICT="remote-holds-stale" ;; esac
                            rc=2
                        fi
                    fi
                    case "$rc" in
                        0)
                            log_line "         REMOVED — checkout gone (refs=$(printf '%s' "$detail" | sed -n 's/.*refs=\([^ ]*\).*/\1/p'): the commits it held are on a surviving ref; a LANE-owned 0-ahead ref is CAS-deleted on its own line below)"
                            REMOVED=$((REMOVED + 1))
                            log "REMOVED $p"
                            # ── the BRANCH half, which is what actually unblocks the issue ─────
                            # Removing the checkout alone was this reaper's behaviour and it is the
                            # defect (#2033): the retained 0-ahead branch is the surface the collision
                            # pre-flight reads, so the issue stayed undispatchable for ever. The
                            # delete re-proves, at this instant, that the ref is still lane-owned,
                            # still 0 commits ahead, and still the ref we classified — and it is a
                            # CAS (`update-ref -d <ref> <oid>`), never `branch -D`, never `--force`.
                            _bd="$(delete_lane_branch "$b" "$h")"; _bdrc=$?
                            case "$_bdrc" in
                                0)
                                    log_line "         BRANCH $b deleted (0 commits ahead; commits survive on $MAIN_REF)"
                                    BRANCH_DELETED=$((BRANCH_DELETED + 1))
                                    log "BRANCH-DELETED $b (checkout $p)" ;;
                                *)
                                    case "$_bd" in
                                        not-a-lane-branch|moved-or-not-ancestor-of-main|no-oid|no-main-ref)
                                            # A benign keep: not residue of ours, or it grew work.
                                            log_line "         branch $b KEPT ($_bd)"
                                            log "BRANCH-KEPT $b reason=$_bd" ;;
                                        *)
                                            log_line "         BRANCH KEPT — $b: $_bd (the issue it names stays blocked; see $REAP_WT_LOG)"
                                            BRANCH_KEPT=$((BRANCH_KEPT + 1))
                                            log "BRANCH-KEPT-FAILED $b reason=$_bd" ;;
                                    esac ;;
                            esac
                            ;;
                        2)
                            # The removal-time re-check was not clean (F4): the
                            # checkout is PRESERVED. Nothing failed and nothing
                            # was removed, so this must NOT be exit 4 — that
                            # code is the machine-readable "a removal failed".
                            # The verdict is printed, not assumed: `dirty` and
                            # `ignored-artifact` mean the checkout changed,
                            # while `status-*` means the probe could not be
                            # evaluated — different operator actions.
                            log_line "         PRESERVED — removal-time re-check kept it (${REMOVE_SKIP_VERDICT:-unknown}); nothing removed"
                            LATE_PRESERVE=$((LATE_PRESERVE + 1))
                            log "PRESERVED-LATE $p" ;;
                        *)
                            log_line "         REMOVE-FAILED — see the log ($REAP_WT_LOG)"
                            FAILED=$((FAILED + 1)) ;;
                    esac
                fi
            fi
        else
            PRESERVE_C=$((PRESERVE_C + 1))
            PRESERVE_REASONS="$PRESERVE_REASONS$reason "
            log "CLASSIFY preserve $p reason=$reason $detail"
            # ── THE STALLED REVIEW LIST (#2179) ───────────────────────────────────────────────────
            # `classify_one` cannot set a global (it runs in a command substitution), so a record that
            # is 0-commits-ahead lane residue with no releasing floor in force — or withheld past it —
            # carries the token on its own detail and is collected HERE. The token is emitted only by
            # the lane-residue arms, so this cannot pick up a generic preserve.
            case "$detail" in
                *"stalled=1 class="*)
                    STALLED_N=$((STALLED_N + 1))
                    STALLED_LIST="${STALLED_LIST}${p}"$'\t'"${reason}"$'\t'"${detail}"$'\n' ;;
            esac
            # A preserved record that git may ALSO deem prunable must not be
            # swept up by the global, path-filterless prune. The AUTHORITATIVE
            # predicate is git's OWN `prunable` flag: as of the pass-start
            # snapshot it is exactly the set the prune would then remove, so it
            # is what makes a gone-directory row's
            # admin HEAD load-bearing. A detached worktree's admin HEAD is a
            # reachability root for `git gc` (and its reflog a second handle),
            # so deregistering a preserved GONE record discards the last DURABLE
            # handle of a commit whose only other holder is a REVOCABLE ref —
            # the F3 exposure reached through the prune. Reproduced in cycle 8
            # (A24). Present-directory records are never flagged prunable, so a
            # live `remote-only-ref` row no longer disables reclaiming the
            # prunable class (F7/A23) — which is why this is a flag test, not a
            # reason test. The snapshot cannot see a record that becomes
            # prunable DURING the pass, and `git worktree prune` re-evaluates
            # prunability at prune time; F17 closes that window with a bounded
            # pre-prune re-read, because for a preserved gone-dir row the admin
            # HEAD is the commit's last durable handle.
            case ",$f," in *,prunable,*) PRUNE_BLOCKED=1 ;; esac
            # Belt and braces for a record preserved because a PROBE could not
            # be evaluated: git may not have flagged it prunable, and
            # `detached-unreachable` (commit on NO ref) is the one reason where
            # losing the record's HEAD is unrecoverable, so it blocks on the
            # reason regardless.
            case "$reason" in
                unreadable-path|status-error|status-timeout|unparseable-path|worktree-locked) PRUNE_BLOCKED=1 ;;
                detached-unreachable) PRUNE_BLOCKED=1 ;;
                # `remote-only-ref` / `revocable-ref` block ONLY via the flag
                # test above — a present-dir row of either must not block.
            esac
        fi
        # ⛔ `remote-holds` DOES NOT BLOCK THE PRUNE — and that is a decision, not an omission (#3041
        # review, P2). The tempting argument is F17's: its proof is ONE bounded `ls-remote`, not a
        # local ref, so a record PRESENT at snapshot time and GONE at prune time carries no `prunable`
        # flag and the path-filterless prune could sweep its admin HEAD. But by CONSTRUCTION a
        # `remote-holds` row is reached only when the commit is held by `refs/remotes/<r>/<b>` — the
        # probe runs on exactly the ref `commits_survive` found — so the admin HEAD is NOT the last
        # handle (the same reason `remote-only-ref` does not block, F7/A23); the remote is a second
        # handle. And the F17 WINDOW ITSELF IS ALREADY CLOSED for every reason, `remote-holds`
        # included, by the reason-independent pre-prune RE-READ below (`PRUNE-NEWLY` blocks unless the
        # now-prunable path ALREADY carried the flag at classification).
        # Blocking here instead cost what F7 measured: a PRESERVE row (`no-pr`, `too-recent`,
        # `too-young`) carries `refs=remote-holds:` too, and those rows are long-lived — up to the
        # whole `REAP_WT_AGED_DAYS` floor — so one of them would disable the `prunable` reclaim path on
        # every pass for a week. Pinned from BOTH sides by A26c.
        case "$reason" in remote-holds:*) REMOTE_HOLDS_ROW=1 ;; esac
        case "$detail" in *"refs=remote-holds:"*) REMOTE_HOLDS_ROW=1 ;; esac
        if [ "$REMOTE_HOLDS_ROW" = 1 ]; then
            log "REMOTE-HOLDS $p reason=$reason — remove-eligible on the remote's own answer; it does NOT block the prune (the tracking ref holds the commit, F7/A23)"
        fi
        REMOTE_HOLDS_ROW=0
    done <<<"$WT_ORDER"

    # ── THE GATE THAT NEVER ANSWERED, OR DIED MID-PASS (#4371 / threat T7) ───────────────────────
    # Two cases, and they are NOT the same pass:
    #   CASE 1 — the PR surface failed and no checkout or ephemeral was
    #     touched. The pass read no PR state for this repo, and a benign rc 0 would be the "reports OK
    #     while doing nothing" false PASS (#4336). Same exit code, same machine-readable skip line, no
    #     removals (every such record was preserved).
    #   CASE 2 — removal succeeded, failed, or deleted ephemerals before a late preserve, under the COMPLETE
    #     `--state open` snapshot, before the historical per-head surface hit its breaker (every
    #     unanswerable non-ancestor row was preserved as `pr-unverifiable`). Aborting here the way Case
    #     1 does would (a) lie "NOTHING in this repo was touched" about a pass that freed disk, (b) skip
    #     `SUMMARY` — which is what `disk-reaper.sh` attributes its `df` measurement to — and (c) arm a
    #     below-floor back-off on a pass that just RECLAIMED space. So it reports `degraded`, keeps the
    #     offset moving, blocks the prune, and still exits 3: a degraded pass is never a false PASS.
    if [ "$PR_APPLICABLE" = 1 ] && [ -n "$PR_DEAD_FILE" ] && [ -f "$PR_DEAD_FILE" ]; then
        _pd_state="$(sed -n 1p "$PR_DEAD_FILE" 2>/dev/null)"
        _pd_reason="$(sed -n 2p "$PR_DEAD_FILE" 2>/dev/null)"
        _pd_remedy="$(sed -n 3p "$PR_DEAD_FILE" 2>/dev/null)"
        _pd_ok="$(grep -c '^ok:' "$PR_CALLS_FILE" 2>/dev/null || true)"
        _pd_err="$(grep -c '^err:' "$PR_CALLS_FILE" 2>/dev/null || true)"
        PR_SKIP_REASON="${_pd_reason:-unknown}"
        PR_SKIP_REMEDY="${_pd_remedy:-}"
        if [ "$REMOVED" -gt 0 ] || [ "$FAILED" -gt 0 ] || [ "$CLEANUP_TOUCHED" -gt 0 ]; then
            PR_DEGRADED=1
            GH_STATE="degraded"
            pr_merged_state_from_gh
            # The prune is a path-filterless `git worktree prune`: with a surface that answered nothing,
            # a record it would sweep may be one this pass could not verify. Block it, and say so
            # through the SAME marker the classifier's own `prunable` preserve rows use.
            if [ "$PRUNE_WANTED" -gt 0 ]; then PRUNE_BLOCKED=1; fi
            log "DEGRADED-PR-HISTORY for ${REPO_CANON:-$REPO} (reason=${PR_SKIP_REASON}) — ${_pd_err} per-head read(s) failed, ${_pd_ok} answered, removed=$REMOVED failed=$FAILED ephemerals=$CLEANUP_TOUCHED; every unanswerable head was preserved, the prune is blocked, and the pass exits 3 (fail-closed, never a false PASS)"
        else
            GH_STATE="${_pd_state:-unavailable}"
            pr_merged_state_from_gh
            PR_LAST_ERROR="$(tail -n 1 "$PR_ERR_FILE" 2>/dev/null)"
            echo "FAIL-CLOSED abort: the PR-state gate cannot be verified for this repo (exit 3)" >&2
            echo "SKIPPED-REPO: skipped=${REPO_CANON:-$REPO} reason=${_pd_reason:-unknown}" >&2
            echo "   ${_pd_remedy:-set REAP_WT_REPO_SLUG, or replace the origin remote with a GitHub URL}" >&2
            echo "   NOTHING in this repo was touched: a checkout whose PR state is unknown is never removed (the other repos in the pass are unaffected)" >&2
            echo "   (measured: ${_pd_err} per-head read(s) failed, ${_pd_ok} answered — ${PR_LAST_ERROR:-no detail})" >&2
            log "FAIL-CLOSED abort: PR-state gate unverifiable for ${REPO_CANON:-$REPO} (reason=${PR_SKIP_REASON}) — the per-head fallback answered nothing (exit 3)"
            backoff_arm "pr-gate-unverifiable:${_pd_reason:-unknown}"
            print_footer "$(now_epoch)"
            exit 3
        fi
    fi
    # A pass that READ the gate clears any back-off: the condition the stamp described is gone, and a
    # stamp that outlives its condition is a stale flag a reader would take for the box's state.
    # ⛔ A DEGRADED pass that REMOVED something has proved the same thing more strongly (it freed
    # space), so it clears too; the Case-1 abort above deliberately does not reach this line.
    backoff_clear
    # ONE cleanup, shared with the EXIT trap (#4371 R3) — 7 unconditional files plus the row store when
    # this pass minted it, and never a caller-owned `REAP_WT_PR_ROWS_FILE`.
    pr_scratch_cleanup

    # Advance the rotation by what this pass actually CONSUMED, so a
    # budget-deferred tail is the head of the next pass rather than
    # permanently unreachable. Best-effort: an unwritable state dir must not fail a pass
    # that already removed correctly.
    if [ "$WT_TOTAL" -gt 0 ] 2>/dev/null && [ "$ROTATE_ON" = 1 ]; then
        NEW_OFFSET="$(( (WT_OFFSET + WT_TOTAL - DEFERRED) % WT_TOTAL ))"
        # Write-then-rename: a pass killed mid-write must not leave an EMPTY
        # offset file, which would silently reset the cursor to 0.
        if printf '%s\n' "$NEW_OFFSET" >"$OFFSET_FILE.tmp.$$" 2>/dev/null; then
            mv -f "$OFFSET_FILE.tmp.$$" "$OFFSET_FILE" 2>/dev/null || rm -f "$OFFSET_FILE.tmp.$$" 2>/dev/null || true
        fi
        log_line "OFFSET advanced $WT_OFFSET -> $NEW_OFFSET (total=$WT_TOTAL deferred=$DEFERRED offset-file=$OFFSET_FILE)"
    fi

    if [ "$MODE" = apply ] && [ "$PRUNE_WANTED" -gt 0 ]; then
        # F17 (cycle-10, P1) — the per-record `prunable` test above read the flag
        # from the list snapshot taken at PASS START, but `git worktree prune`
        # RE-EVALUATES prunability at prune time. A record that was PRESENT then
        # and is GONE now carries no flag in that snapshot, so nothing set
        # PRUNE_BLOCKED — yet the path-filterless prune sweeps it. Where such a
        # record was PRESERVED as `remote-only-ref`/`revocable-ref`, its admin
        # HEAD is the commit's last DURABLE handle, so the prune ORPHANS the
        # commit: the F9 class, reached through a window the snapshot cannot
        # see (threat classes 2 and 4). Re-list immediately before the prune —
        # bounded, one probe — and block unless every now-prunable path ALREADY
        # carried the flag when it was classified (those are the intended
        # reclaim targets). An unreadable re-read, or an unusable scratch file,
        # is fail-closed: block.
        PRUNE_START_LIST="$WT_LIST"
        PRUNE_RECHECK_FAILED=0
        # `wt_list_load` APPENDS to WT_LIST (it does not reset it), so the
        # re-read needs the accumulator cleared first — otherwise the re-read
        # list contains every path TWICE and the set comparison below reports a
        # spurious difference, blocking the prune on every pass.
        WT_LIST=""
        wt_list_load || PRUNE_RECHECK_FAILED=1
        PRUNE_START_TMP=""
        PRUNE_NOW_TMP=""
        if [ "$PRUNE_RECHECK_FAILED" = 0 ]; then
            PRUNE_START_TMP="$(mktemp "${TMPDIR:-/tmp}/pi-reap-prune-start.XXXXXX")" || PRUNE_RECHECK_FAILED=1
            PRUNE_NOW_TMP="$(mktemp "${TMPDIR:-/tmp}/pi-reap-prune-now.XXXXXX")" || PRUNE_RECHECK_FAILED=1
        fi
        PRUNE_NEWLY=""
        if [ "$PRUNE_RECHECK_FAILED" = 0 ]; then
            : >"$PRUNE_START_TMP"; : >"$PRUNE_NOW_TMP"
            # only the path is needed, and only from records git ALREADY flags
            while IFS=$'\t' read -r _p _h _b _f; do
                [ -n "$_p" ] || continue
                case ",$_f," in *,prunable,*) printf '%s\n' "$_p" >>"$PRUNE_START_TMP" ;; esac
            done <<<"$PRUNE_START_LIST"
            while IFS=$'\t' read -r _p _h _b _f; do
                [ -n "$_p" ] || continue
                case ",$_f," in *,prunable,*) printf '%s\n' "$_p" >>"$PRUNE_NOW_TMP" ;; esac
            done <<<"$WT_LIST"
            # F18 (cycle-11, P1) — the comparison toolchain's OWN exit status is
            # part of the probe, not an implementation detail. With `sort` or
            # `comm` unavailable the process writes to stderr and leaves stdout
            # EMPTY, which is byte-for-byte what "no new prunable record" looks
            # like. Reading that empty result without the rc let the
            # path-filterless prune run on an UNVERIFIABLE comparison — the same
            # unverifiable-probe bypass (threat class 3) the re-read rc already
            # closes. Three rc checks, no extra fork; the removal `rm` below is
            # still unconditional so a failed run leaves no scratch behind.
            sort -o "$PRUNE_START_TMP" "$PRUNE_START_TMP" || PRUNE_RECHECK_FAILED=1
            sort -o "$PRUNE_NOW_TMP" "$PRUNE_NOW_TMP" || PRUNE_RECHECK_FAILED=1
            PRUNE_NEWLY="$(comm -23 "$PRUNE_NOW_TMP" "$PRUNE_START_TMP")" || PRUNE_RECHECK_FAILED=1
        fi
        [ -n "$PRUNE_START_TMP" ] && rm -f "$PRUNE_START_TMP"
        [ -n "$PRUNE_NOW_TMP" ] && rm -f "$PRUNE_NOW_TMP"
        if [ "$PRUNE_RECHECK_FAILED" = 1 ]; then
            # Never "could not check, so reclaim anyway": an unevaluable re-read,
            # scratch file, or comparison is exactly the unverifiable-probe case
            # (threat class 3).
            PRUNE_BLOCKED=1
            log "PRUNE-RECHECK-FAILED (re-read, scratch file, or comparison unavailable — fail-closed, global prune skipped)"
        elif [ -n "$PRUNE_NEWLY" ]; then
            PRUNE_BLOCKED=1
            log_line ""
            log_line "⚠️  $(printf '%s\n' "$PRUNE_NEWLY" | wc -l | tr -d ' ') record(s) became prunable DURING this pass, after they were classified — the global prune is skipped."
            while IFS= read -r _nl; do
                [ -n "$_nl" ] || continue
                log "PRUNE-RECHECK-BLOCK $_nl (became prunable after classification — not an intended reclaim target)"
            done <<<"$PRUNE_NEWLY"
        fi
        # the pass's snapshot is authoritative again for anything that follows
        WT_LIST="$PRUNE_START_LIST"
        if [ "$PRUNE_BLOCKED" = 1 ]; then
            log_line ""
            log_line "⚠️  skipped \`git worktree prune\`: ${PRUNE_WANTED} reclaimable gone-checkout record(s) were"
            log_line "    left registered, because a record this pass did not classify (deferred), did"
            log_line "    preserve, or became prunable only after classification — and a global prune"
            log_line "    has no path filter."
            log_line "    Nothing was lost: those records are re-classified on the next pass."
            log "PRUNE-SKIPPED wanted=$PRUNE_WANTED (a deferred, preserved, or mid-pass-prunable record may be prunable)"
        elif run_bounded "$REAP_WT_REMOVE_TIMEOUT" "$GIT_OUT" "$GIT_BIN" -C "$REPO_CANON" worktree prune; then
            REMOVED=$((REMOVED + PRUNE_WANTED))
            log "PRUNED $PRUNE_WANTED gone-checkout record(s)"
        else
            # The prune is the ACTUAL removal for a `prunable` row, so it is
            # watchdosed like every other removal: a hang here must not wedge a
            # pass that has already finished classifying.
            FAILED=$((FAILED + PRUNE_WANTED))
            log "PRUNE-FAIL (gone-checkout records left registered)"
        fi
    fi

    # ── the pass's own verdict (#3041), computed BEFORE the summary so the one machine-readable
    # line carries it. It also writes/clears $STATE_DIR/reap-ineffective.
    reap_verdict

    # ── THE STALLED REVIEW LIST (agent-infra#2179) ────────────────────────────────────────────────
    # #2179's other half: a residue that this pass does NOT release must be REVIEWED, not silently
    # preserved. The bound is the class floor plus one sweep — a record inside its floor is not
    # listed (the next sweep resolves it), and a record that can no longer cross any floor is
    # listed with the ISSUE its branch holds out of dispatch, so a human or a lane can complete or
    # release it. Printed only when non-empty: a header with no rows under it is noise an operator
    # learns to skip.
    if [ "$STALLED_N" -gt 0 ]; then
        log_line ""
        log_line "STALLED REVIEW LIST (#2179) — ${STALLED_N} record(s) in the 0-commits-ahead lane class that"
        log_line "this pass did NOT release and cannot release on its own. The bound is the class floor plus"
        log_line "one sweep: a record inside its floor is not listed here (the next sweep resolves it)."
        while IFS=$'\t' read -r _sp _sr _sd; do
            [ -n "$_sp" ] || continue
            log_line "  $_sp"
            log_line "      reason=$_sr  $_sd"
        done <<<"$STALLED_LIST"
        log_line "  each row names the ISSUE its branch holds out of dispatch (? when the branch carries"
        log_line "  no issue number), and its why= names the ONLY"
        log_line "  release path:  opt-in-off             -> --reap-abandoned-wip (backup verified FIRST)"
        log_line "                 ignored-data-held      -> move or accept the non-regenerable ignored data"
        log_line "                 withheld-by-abstention -> drop the stash ENTRY the work is parked in;"
        log_line "                                           --reap-abandoned-wip CANNOT release that one"
        log_line "  …or land/complete the work. A record that stays here past its bound IS the #2179 defect."
        log_line "  floor= is the class floor the record is AT OR PAST, in that class's own unit:"
        log_line "  <n>h for the hour floors, <n>s for the sub-hour interrupted-add floor."
    fi

    log_line ""
    if [ "$MODE" = dry-run ]; then
        log_line "DRY-RUN — nothing removed. Re-run with --apply to remove the 'remove' rows."
    else
        log_line "armed pass complete: REMOVED=$REMOVED FAILED=$FAILED BRANCH_DELETED=$BRANCH_DELETED BRANCH_KEPT=$BRANCH_KEPT"
    fi
    summary_line
    print_footer "$(now_epoch)"
    # ⛔ A DEGRADED PASS EXITS 3, NOT 0 AND NOT 4 (#4371 threat T7). It removed what it could prove and
    # could not finish the pass, so neither a clean run nor "a removal failed" describes it: 3 is the
    # fail-closed code every caller already treats as "this repo needs a human", while 0 would be the
    # false PASS the whole change exists to remove.
    [ "${PR_DEGRADED:-0}" = 1 ] && exit 3
    # 4 is not a failure of the PASS — it is the machine-readable form of the
    # `FAILED=` footer, so a cron/launchd wrapper cannot read a refused removal
    # as a clean run (the "false PASS" failure mode). Deferrals stay 0: they are
    # the budget working, and the next pass re-classifies them.
    [ "$FAILED" -gt 0 ] && exit 4
    # A kept BRANCH is a residue this pass was supposed to clear and did not: it leaves the issue
    # named by the branch blocked on every box, so it is reported as a failure of the PASS (exit 4),
    # not as a quiet footnote — the same "a removal that did not happen is not a pass" rule the
    # FAILED counter exists for.
    [ "$BRANCH_KEPT" -gt 0 ] && exit 4
    exit 0
}

parse_args "$@"
run
