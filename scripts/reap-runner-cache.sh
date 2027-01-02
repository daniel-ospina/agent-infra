#!/usr/bin/env bash
# reap-runner-cache.sh — reclaim the CI runners' per-install PACKAGE CACHE and aged scratch
# (class=runner-cache, agent-infra#4168).
#
# THE MEASURED DEFECT (2026-11-19, five cells). Every runner install keeps its own `.cache` under the
# install root (`/opt/gh-runner-*/.cache`), it is never bounded by anything, and nothing reaps it:
#
#   cell-4  /opt/gh-runner-x64/.cache        40.7 GB   ·  /opt/gh-runner-cell4/.cache    38.1 GB
#           /opt/gh-runner-x64-4/.cache      23.5 GB
#   cell-2  /opt/gh-runner-x64-4/.cache      50.1 GB   ← single largest
#   cell-1  five installs, 17.3 / 27.1 / 21.6 / 19.8 / 13.4 GB
#   cell-3  one install, 42.7 GB
#   cell-5  four installs, 17.9–36.3 GB
#
# A one-pass `rm -rf /opt/gh-runner-*/.cache` reclaimed **≈445 GB across five boxes** (cell-4 went
# 2.3 GB → 116 GB free) and no work was lost: a package cache is content-addressed and regenerates.
#
# ⛔ WHY THIS IS A PIPELINE DEFECT AND NOT TIDINESS. The runner ceiling on a cell is DISK-BOUND:
# `per_runner_disk_mb ≈ 8409` and `DISK_RESERVE_MB = 20480` in `runner_autoscale.py`, so a box needs
# ~20 GB reserve plus ~8.4 GB per runner and at 2–8 GB free `by_disk` pins the ceiling to **1** — the
# box cannot add capacity while its own cache fills the disk (#4004 is the same symptom from the other
# side). None of the entry point's five classes matched this sink: `uv` bounds the MACHINE-GLOBAL
# caches (`~/.cache/uv`), `venv` the lane envs, `worktree` the checkouts, `duplicate-install` surplus
# install COPIES, and `runner-work` the `_work` checkouts. So 445 GB sat in none of the traffic
# classes while the hourly pass reported `ignored-artifact:89 … dirty:10 live-process:2` and reclaimed
# **187 MB** — correct by its own rules and irrelevant to a 40 GB cache.
#
# ── WHAT THIS CLASS RECLAIMS, AND WHAT IT NEVER TOUCHES ───────────────────────────────────────────
# Per install (a directory carrying the install marker `bin/Runner.Listener`, the same marker
# `reap-duplicate-installs.sh` uses — ⛔ NOT "whatever the glob matched": a seam ONE COMPONENT SHORT
# already matched the runner INSTALL tree once and `rm -rf`'d `bin/`, `config/` and `externals/` in a
# sibling class, so the candidate set is decided by a MARKER and not by a glob):
#
#   <install>/.cache/            the whole package cache. Regenerates; the measured 445 GB.
#   <install>/_work/_temp/*      entries older than REAP_RC_SCRATCH_DAYS (default 7).
#   <install>/_diag/*.log        files older than REAP_RC_LOG_DAYS (default 7) — ⛔ EXCEPT THE NEWEST
#                                one per install: a listener holds its CURRENT log OPEN, so unlinking
#                                it reclaims no bytes while crediting the `du` figure to the ledger and
#                                costing the next failure its diagnostics (#4169 review).
#                                ⛔ BOTH AGE GATES SHIP A MUTANT, and the log one needs a fixture that
#                                can SEE it: with a single young log the unconditional newest-log keep
#                                answers for the age gate, so the row passed on a tree where the gate
#                                was deleted (#4169 review, P2 — a dead-weight assertion). The suite's
#                                `case_b` now asserts an OLDER young log beside a newer one, which only
#                                the age gate can keep.
#
# plus the SHARED per-box cache root (`XDG_CACHE_HOME` for pool-started runners, see
# `scripts/ci_runner_pool.sh`), which is what stops the multiplication: N installs with a
# `XDG_CACHE_HOME` each hold N copies of the same content, one per-box root holds one. ⛔ THAT ROOT IS
# GLOB-DECIDED, SO IT IS SCOPE-CHECKED BEFORE ANY DELETE: it must not BE an install and must not
# CONTAIN one (`REFUSED … reason=shared-root-contains-an-install`), because the one-token error this
# seam invites is naming the installs' PARENT — and the liveness gate cannot save it, since a runner
# between jobs is idle BY DESIGN. A refused root ends the pass at `census=refused`/rc 3.
#
# `cache_mb=` IS THE CLASS'S TOTAL, SO IT INCLUDES THE SHARED ROOT. It used to sum only the installs'
# `.cache` dirs, so on exactly the layout the durable half creates (writes go to `XDG_CACHE_HOME`, the
# per-install caches stay empty) the record read `cache_mb=0` beside a non-zero `freed_mb` — a
# self-contradicting number in a class whose rule is "the numbers are printed, not implied" (#4169).
# ⛔ AND A CACHE THE PRESSURE GATE KEEPS IS NOT `du`'d (#4169 review, P3): `df` is one syscall, `du` on
# a 50 GB cache is minutes, and the gate that KEEPS an entry does not need its size. So the size is
# taken only when this pass might act on the entry, and every entry whose size was NOT read is counted
# in `cache_mb_unmeasured=` and printed as `cache_mb=not-measured(<why>)` — a lower bound that SAYS it
# is one, rather than a `du` per install on a pass that fires 144×/day.
# ⛔ THE SYMLINKED-CACHE ARM IS A POLICY KEEP, NOT AN ABSTENTION. A `.cache` that is a symlink (the
# ordinary operator remedy for a small root volume) used to be counted `unmeasurable`, and any
# unmeasurable forces rc 3 — so the class failed closed FOREVER on a healthy box. Nothing is unknown
# here: this class does not follow a symlink in a delete path, the link and its target belong to the
# operator, and the journal names the entry. So it is `KEPT reason=symlinked-cache` like the other
# policy keeps (`below-min-cache`, `*-free-above-trigger`), and the bytes under the target are outside
# this class's scope BY DESIGN — which the line says.
#
# ⛔ THE INSTALL TREE ITSELF IS NEVER A CANDIDATE — not `bin/`, not `config/`, not `externals/`, not
# `_work/<checkout>` (that is `reap-runner-work.sh`'s sink with its own mtime floor), not `_tool`,
# `_actions` or `_update` (the runner's cross-job caches: reaping those makes every later CI run
# re-download, which is a different trade and not this class's to make). `_work/_temp` is touched ONLY
# under the aged-AND-idle gate below, which is exactly the window `reap-runner-work.sh` refuses to
# touch it in — see the note there.
#
# ── THE ONE CORRECTNESS PROPERTY: NEVER DELETE A LIVE JOB'S WORK ──────────────────────────────────
# An install with a job in flight has NOTHING removed from its WORK sinks — `_work/_temp`, `_diag` —
# and it is SKIPPED AND REPORTED (`skipped-live`). ⛔ THE CACHE IS THE ONE SINK THAT IS NOT SKIPPED by
# liveness: it is bounded by SIZE instead, under the rule in the next section (#4216). The verdict
# below — which install has a job in flight — is still what decides the work sinks, and the process
# table is the only witness that can answer it:
#
#   * A worker in bin or bin.<version>, under any account, protects the slot across updates.
#   * Unknown worker attribution or unreadable work evidence vetoes whole removal.
#   * uv owns its cache and lock. Defer the containing directory on both cache paths.
#   * CONTENT UNDER `_work` WRITTEN WITHIN REAP_RC_JOB_WINDOW_S (default 900 s) → a job is running or
#     has just started. Skip. ⛔ THIS WITNESS IS ASKED FIRST AND IS ARGV-INDEPENDENT: it used to be
#     gated BEHIND a literal `$d/bin/Runner.Listener` / `$d/run.sh` argv match, so an install whose
#     listener argv is not that exact string (`./run.sh` from the install's own cwd, a canonicalised
#     path reached through a symlinked parent, a renamed run.sh) took the `no-listener` arm and lost its
#     cache WITHOUT the one witness that does not depend on argv ever being consulted (#4169 review).
#   * a listener with no worker and nothing fresh under `_work` → the install is BETWEEN jobs. Its
#     cache is not in use; the next job re-downloads what it needs. Reap.
#
# ⛔ AN UNREADABLE PROCESS CENSUS IS NOT "NOBODY IS RUNNING". If `ps` cannot answer, every install's
# liveness is UNKNOWN, so NOTHING is removed and the pass exits 3 (`census=unreadable`) — the same
# fail-closed answer `reap-lane-venvs.sh` gives when its probe is missing. An absent census read as
# "idle" is the one shape that turns this class into a job-killer.
# ⛔ AND THE PROBE IS RE-ASKED IMMEDIATELY BEFORE EVERY REMOVAL (`toctou`), because classification can
# be minutes old on a box whose `du` is slow: a job that started in that window must not lose its
# cache. A re-probe that cannot answer KEEPS the candidate. "Re-asked" means a FRESH process table —
# one `ps` per removal — not a second look at the frozen one: a census read once at pass start cannot
# observe a job that started after it, so a re-probe that reuses it is not a probe at all (the shape
# #4169's review found: the `toctou` arm existed, was documented, and could not fire). The SHARED
# root re-asks the POPULATION question ("does ANY install have a job in flight NOW?"), because that
# root is what every install's listener reads.
#
# ⛔ AND THE PROBE IS ONLY HALF OF IT: THE REMOVAL IS A RENAME, THEN A DELETE. A probe followed by a
# 21–50 GB `rm -rf` is a check-then-act whose window is the WHOLE recursive delete — minutes, at the
# sizes this file's header measures, and `REAP_RC_DU_TIMEOUT=120` already concedes them. A listener
# that picked up a job one second after the probe would read a half-deleted `.cache` for the rest of
# the free, which is exactly the failing job this class exists to prevent. So `reap_one` first
# `mv`s the candidate to `<path>.reaping.<pid>` and only then frees the renamed tree: the rename is
# ONE syscall, so the probe has to be correct only up to it. A job that starts AFTER the rename finds
# no path and re-creates a fresh directory; a job that started BEFORE it keeps its open inodes, since
# unlinking a file another process holds open reclaims the name, not the content. The path is what a
# job's toolchain resolves, and it stops existing at the rename.
#   ⛔ A RENAME THAT CANNOT HAPPEN IS NOT A DELETE PERMISSION: the entry is reported
#   `ERR … reason=quarantine-failed` and counted `failed` (rc 4). A delete that cannot first be made
#   atomic is not attempted, and a failed FREE of the quarantined tree names the leftover
#   (`reason=remove-failed-quarantined path=<q>`), so the bytes are never silently orphaned.
#
# ── THE CACHE CLASS'S OWN PREDICATE: BOUND BY SIZE, NOT BY ABSENCE OF A HOLDER (#4216) ──────────
# MEASURED 2026-11-23 on pi-cell-3 with a real `disk-reaper.sh --size-trigger --apply` pass:
#
#   INSTALL /opt/gh-runner-x64      cache_mb=39142 live=yes reason=busy-work        → skipped
#   INSTALL /opt/gh-runner-cell3-1  cache_mb=32721 live=yes reason=worker-running   → skipped
#   reaped=0  skipped_live=2   … with 417 MB free on the box
#
# A manual `rm -rf /opt/gh-runner-*/.cache` — the same bytes — took that box to 71 GB. So the pass was
# CORRECT AND INERT AT THE SAME TIME: it refuses to touch a live install's cache, and on a busy cell
# EVERY install with a big cache has a running job. The busier the box, the less it reclaimed —
# exactly inverted from what the disk needs.
#
# THE FLEET RULE IT WAS COPYING IS RIGHT FOR THE OTHER SINKS AND WRONG FOR THIS ONE. "Never delete
# under a live holder" (#2787/#2800 destroyed a live lane's tree that way) is about WORK: worktrees,
# venvs, `_work`, duplicate installs — a live holder there means uncommitted, unrecoverable work. A
# PACKAGE CACHE is different in kind: it is content-addressed and regenerates, so the worst case of
# touching it under a live job is a RE-DOWNLOAD inside that job, not lost work and not corruption.
# Hence the asymmetry, which is deliberate and is what the suite's `case_cache_live`/`case_cache_skip`
# pair pins from both sides:
#
#   cache sink (`.cache`)      BOUNDED BY SIZE. Pruned down to `LIVE_CACHE_CAP_MB` whether or not a
#                              job is running, oldest entries first. The directory is never removed
#                              for a live install — only its oldest entries.
#   every other sink           SKIPPED WHOLE while a holder is live (`skipped_live`), unchanged.
#
# ⛔ THE PRUNE, precisely, because "delete some cache" without a rule is how a cache becomes empty:
#   * THE BOUND is `REAP_RC_LIVE_CACHE_CAP_MB`, defaulting to `--max-mb` / `$MAX_MB` — the dial
#     `disk-reaper.sh` already forwards as `DISK_REAPER_RUNNER_CACHE_PASS_CAP_MB`, so the fleet needs
#     no new unit env. `0` disables the bound and restores the pre-#4216 skip-whole behaviour.
#   * OLDEST ENTRIES FIRST, by mtime, and only as far as the excess requires: a unit that fits under
#     the remaining excess is deleted whole; a unit LARGER than the excess is descended into (the
#     middle of a 39 GB `pip/` must not be deleted whole to shed 19 GB); a unit that cannot be
#     subdivided (a single file) is deleted whole and overshoots — the directory itself remains.
#   * THE PASS CAP STILL BOUNDS THE RUN. Reclaim from pruning is charged to the same per-pass budget
#     as every other removal, so a prune stops at `--max-mb` and reports `capped=1 remaining=<n>` for
#     the next tick. On the measured population that means one install per tick converges.
#   * THE FREE-SPACE GATE STILL GATES. A prune happens only when the install's own filesystem is under
#     `REAP_RC_INSTALL_TRIGGER_FREE_MB`, or when that gate is off — the same condition under which a
#     whole-cache reap was allowed. A warm cache on a box with space is still KEPT, live or idle.
#   * EVERY REMOVAL IS A RENAME, THEN A FREE (the `atomic_free` below), so the path a running job
#     resolves stops existing in ONE syscall. That property matters MORE here than anywhere else in
#     this file: the holder is live by construction.
# ⛔ AND THE SHARED PER-BOX ROOT IS NOT PRUNED THIS WAY, on purpose. It is shared by EVERY install, so
# "oldest first" would be deleting entries that some other install's job may be reading right now, and
# it already has its own bound (the free-space gate) plus a whole-population liveness question. The
# measured defect and its acceptance fixture are about the per-install `.cache`; widening the change
# to the shared root would be a different trade, taken on its own measurement.

# ── CADENCE (agent-infra#4168 point 3) ───────────────────────────────────────────────────────────
# This file is the POLICY OWNER; it holds no clock. `disk-reaper.sh` runs it on TWO cadences and its
# header states why both exist: the hourly full pass (cheap to add here — this class is a `du` per
# install plus a `ps`), and a SIZE-TRIGGERED pass (`--size-trigger`) that fires when free space on the
# installs' filesystem drops below `DISK_REAPER_RUNNER_CACHE_TRIGGER_FREE_MB` (default 40960 MB = 40
# GB). Hourly alone cannot hold a reserve: a busy box writes tens of GB of cache per hour, and the
# measurement that motivated this issue is precisely a pass that ran on a clock while the box fell to
# 2.3 GB free. The per-pass cap (`--max-mb`, and `DISK_REAPER_RUNNER_CACHE_PASS_CAP_MB`, default
# 20480 MB) exists so the frequent pass cannot itself become the load problem: it stops after the cap
# and reports `capped=1 remaining=<n>` so the next tick continues where it stopped.
# ⛔ A CANDIDATE THAT ALONE EXCEEDS THE WHOLE CAP IS STILL TAKEN, while the pass has not yet reached
# its cap. Without that, the cap is an INERT ENFORCER on exactly the population this class exists to
# free: the measured installs are 50.1 / 40.7 / 42.7 / 38.1 / 36.3 / 27.1 / 23.5 / 21.6 GB against a
# 20 GB default, so every one of them is `FREED_MB(0) + pending > MAX_MB` on EVERY tick, forever —
# while the log line promises the next tick continues and the record says `capped=1 remaining=<n>`.
# Admitting one such candidate drops the box by that much and leaves the rest for the next tick, so
# the cap still bounds the pass's work per tick and the backlog still converges.
#
# ⛔ AN UNSIZED CANDIDATE CLAIMS THE WHOLE CAP (agent-infra#4169 review, P3). A `du` that times out —
# the 21–50 GB trees this class exists for — yields `?`, and `${size%%[!0-9]*}` turned that into
# `pending=0`, so such a pass was effectively UNCAPPED while its record still printed `max_mb=` and
# the docs promised the cap stops a pass that fires 144×/day. `?` is now treated as at least `MAX_MB`:
# the first one is still admitted (the oversized-candidate rule), and from then on the pass is capped.
# `freed_mb` stays an honest MEASURED number — the claim is tracked separately (`UNSIZED_MB`), because
# crediting megabytes nobody measured to `freed_mb` would be the same false number in the other
# direction.
#
# ── EXIT CODES ───────────────────────────────────────────────────────────────────────────────────
#   0  the sweep ran; nothing is wrong (this INCLUDES a sweep that found nothing to do)
#   2  usage
#   3  FAIL-CLOSED — the process census could not be read, a glob list an operator SET matched no
#      install (no directory at all, or directories of which none carries the install marker), or a
#      matched SHARED root was REFUSED because it is — or contains — an install. Nothing was removed.
#      ⛔ EACH OF THOSE PUBLISHES ITS OWN CENSUS STATE (`census=no-roots` / `census=refused`) because the
#      REMEDY differs; folding a refusal into a measured zero is how an operator widens a glob that was
#      already matching instead of fixing the one token that is wrong.
#   4  a removal FAILED (the path is still there after `rm`, or it could not be renamed out of the
#      way in the first place)
#   5  DRY RUN with work present (the dry run's whole job is to say so)
#
# Env seams (each validated at startup; a garbage value is a refusal, never a default):
#   REAP_RC_GLOBS          space-separated globs naming the runner INSTALL dirs
#                          (default: /opt/gh-runner* $HOME/actions-runner* $HOME/actions-runner/*
#                          /home/*/actions-runner* /home/*/actions-runner/*
#                          /tmp/actions-runner* /tmp/actions-runner/*). ⛔ SET-BUT-EMPTY IS A REFUSAL:
#                          `${X:-default}` would substitute the WIDEST list for an operator who emptied
#                          the seam to turn the class off, which is the delete direction.
#   REAP_RC_SHARED_GLOBS   space-separated globs naming the ONE per-box cache root
#                          (default: /tmp/actions-runner/_cache $HOME/actions-runner/_cache
#                          /home/*/actions-runner/_cache
#                          ${RUNNER_ROOT:+$RUNNER_ROOT/_cache}). ⛔ THE GLOBS ARE NOT THE ONLY
#                          SOURCE AND THEY ARE NOT THE AUTHORITATIVE ONE: every discovered install's
#                          PARENT is also asked for `_cache` (see `add_shared_dir`), because that is the
#                          pool's own default (`CACHE_ROOT=${RUNNER_CACHE_ROOT-$RUNNER_ROOT/_cache}`, with
#                          the installs at `$RUNNER_ROOT/gh-runner-*`) read off the layout instead of off
#                          this process' environment — a scheduled unit that renders no `RUNNER_ROOT`
#                          cannot falsify it (#4169 review, BLOCKING).
#   REAP_RC_SHARED_TRIGGER_FREE_MB
#                          the free-space gate on the SHARED root: it is emptied only when the filesystem
#                          holding it has LESS than this many MiB free (default 40960 = the size-triggered
#                          pass's own trigger; 0 disables the gate). A shared cache is a WARM cache, not a
#                          leak: sweeping it on an hourly pass over a box with 200 GB free makes every
#                          job re-download the same packages (#4169 review, P3).
#   REAP_RC_INSTALL_TRIGGER_FREE_MB
#                          the SAME gate for a per-install `.cache`, measured on the filesystem that
#                          holds THAT install (default 40960; 0 disables). ⛔ IT EXISTS BECAUSE THE
#                          ENTRY POINT'S TRIGGER CANNOT SEE THIS CLASS'S SINKS: the `--size-trigger`
#                          pass fires when ANY filesystem its glob prefixes resolve to is low, and those
#                          prefixes include `/tmp` and `$HOME` — so a box whose `/tmp` is a small tmpfs
#                          fired the pass every 10 minutes while the RUNNERS' filesystem held hundreds
#                          of GB free, and the pass would have flushed every idle install's warm cache
#                          with no free-space condition at all (#4169 review, P2). The trigger's job is
#                          to decide whether the PASS runs; this gate decides whether THIS cache's own
#                          filesystem needs the space. Both are forwarded from the same operator dial
#                          (`DISK_REAPER_RUNNER_CACHE_TRIGGER_FREE_MB`) by `disk-reaper.sh`.
#   REAP_RC_DF_BIN         the free-space probe             (default df, called as `df -Pk <path>`)
#   REAP_RC_EXPLICIT       1 = REAP_RC_GLOBS was SET by the caller, so matching NO INSTALL is a REFUSAL
#                          (an asserted layout that is not there, or a seam one component short) and not
#                          a measured-empty box. `disk-reaper.sh` sets it from the operator seam.
#   REAP_RC_MIN_CACHE_MB   the SIZE bound on a `.cache`: a cache smaller than this is KEPT, because
#                          reaping a few MB of a content-addressed cache buys nothing and costs every
#                          later job a re-download (default 256)
#   REAP_RC_SCRATCH_DAYS   age bound for `_work/_temp` entries  (default 7)
#   REAP_RC_LOG_DAYS       age bound for `_diag/*.log` files    (default 7)
#   REAP_RC_JOB_WINDOW_S   "a job is running" freshness window  (default 900)
#   REAP_RC_MAX_MB         per-pass cap, 0 = uncapped           (default 0; the entry point passes one)
#   REAP_RC_LIVE_CACHE_CAP_MB
#                          the size a LIVE install's `.cache` is PRUNED DOWN TO, oldest entries first,
#                          with the directory and its newest entries left in place (#4216). This is what
#                          makes the cache class reclaim on a BUSY box: liveness does not protect it,
#                          size does — a package cache is content-addressed and regenerates, so the worst
#                          case is a re-download inside a live job, not lost work. Defaults to the
#                          per-pass cap (the dial the entry point already forwards); 0 disables the prune
#                          and restores the skip-whole behaviour. ⛔ SET-BUT-EMPTY IS A REFUSAL, for the
#                          same reason the glob seams refuse it and one more: an emptied seam would
#                          resolve to `0`, and `0` here is not "no limit" — it is the strictest possible
#                          bound (free NOTHING), so a rendered `Environment=REAP_RC_LIVE_CACHE_CAP_MB=`
#                          would silently restore the pre-#4216 behaviour while the journal blamed an
#                          explicit `=0` nobody wrote. Every OTHER sink (worktrees, venvs,
#                          `_work`, `_diag`, duplicate installs) still refuses under a live holder.
#   REAP_RC_PS_BIN         the process census binary            (default /bin/ps)
#   REAP_RC_DU_BIN         (default du)  REAP_RC_STAT_BIN (default stat)
#   REAP_RC_STATE_DIR      the state dir (also the log's default location)
#                          (default $DISK_REAPER_STATE_DIR)
#   REAP_RC_LOG            the pass log's path                 (default <state>/runner-cache-reap.log)
#                          ⛔ HONOURED, like REAP_RW_LOG/REAP_AW_LOG: the entry point exports it on the
#                          state-dir-fallback path, and an exported seam the owner ignores reads as a
#                          seam that does not exist (#4169 review) — the log then lands in $HOME on
#                          exactly the full-disk pass the fallback exists for.
#   REAP_RC_DRY_RUN        0 supplies the default mode only (an explicit flag always wins)
#
# ⛔ THIS FILE IS THE CLASS'S ONLY DELETE RULE. `disk-reaper.sh` runs it and accounts for it; it
# contains no `rm` of a filesystem path (its suite pins that), exactly as it does for the other five
# owners. A second copy of this policy is how a live job loses its cache to a sweep whose author only
# read one of them.
set -uo pipefail

SCRIPT_NAME="reap-runner-cache.sh"
CLASS_NAME="runner-cache"

# ── bounded execution (#2046): the same ONE resolver every owner uses ────────────────────────────
# macOS ships no `timeout`, and a class that fails closed on every pass there is the inert-enforcer
# shape this feature exists to remove. `TB_TIMEOUT_BIN` pinned-but-unusable is a REFUSAL at startup.
SELF_DIR=""
if [ -n "${BASH_SOURCE[0]:-}" ]; then
    SELF_DIR="$(cd "$(dirname "${BASH_SOURCE[0]:-}")" 2>/dev/null && pwd)"
fi
BOUNDED_LIB="${BOUNDED_LIB:-}"
if [ -z "$BOUNDED_LIB" ]; then
    for _cand in "$SELF_DIR/lib/bounded.sh" "${HOME:-}/.pi/agent/scripts/lib/bounded.sh"; do
        [ -n "$_cand" ] || continue
        [ -f "$_cand" ] && { BOUNDED_LIB="$_cand"; break; }
    done
fi
if [ ! -f "$BOUNDED_LIB" ]; then
    printf '%s: FAIL-CLOSED at startup — the bounded-execution library is missing (%s); refusing to sweep without a wall-clock bound\n' \
        "$SCRIPT_NAME" "${BOUNDED_LIB:-not beside this script and not in ${HOME:-}/.pi/agent/scripts/lib/}" >&2
    exit 3
fi
# shellcheck source=lib/bounded.sh
. "$BOUNDED_LIB"
if [ "${TB_TIMEOUT_KIND:-}" = "invalid" ]; then
    printf '%s: FAIL-CLOSED at startup — TB_TIMEOUT_BIN=%s cannot be executed; refusing rather than sweeping with an unbounded probe\n' \
        "$SCRIPT_NAME" "${TB_TIMEOUT_BIN:-}" >&2
    exit 3
fi

# ── operands ────────────────────────────────────────────────────────────────────────────────────
# ⛔ `-` NOT `:-` for the two glob lists: a SET-but-EMPTY value is a refusal below, never the default.
RC_GLOBS="${REAP_RC_GLOBS-}"
RC_GLOBS_SET=0
[ -n "${REAP_RC_GLOBS+set}" ] && RC_GLOBS_SET=1
if [ "$RC_GLOBS_SET" = 0 ]; then
    RC_GLOBS="/opt/gh-runner* $HOME/actions-runner* $HOME/actions-runner/* /home/*/actions-runner* /home/*/actions-runner/* /tmp/actions-runner* /tmp/actions-runner/*"
fi
RC_EXPLICIT="${REAP_RC_EXPLICIT:-$RC_GLOBS_SET}"
SHARED_GLOBS="${REAP_RC_SHARED_GLOBS-}"
SHARED_GLOBS_SET=0
[ -n "${REAP_RC_SHARED_GLOBS+set}" ] && SHARED_GLOBS_SET=1
if [ "$SHARED_GLOBS_SET" = 0 ]; then
    # ⛔ THE LIST BELOW IS A LEGACY-COMPATIBILITY NET, NOT THE COUPLING (#4169 review, BLOCKING).
    # `ci_runner_pool.sh` exports `XDG_CACHE_HOME=${RUNNER_CACHE_ROOT-$RUNNER_ROOT/_cache}` (durable
    # home default per #1698; legacy `/tmp/actions-runner`), and on the layout this repo documents as LIVE —
    # `RUNNER_ROOT=/opt`, where all four installs on `pi-cell-4` sit (`ci_runner_pool.sh` records the
    # measurement) — a hardcoded `/tmp/... $HOME/...` list matches NOTHING while the pool writes tens of
    # GB into `/opt/_cache`. The derived `${RUNNER_ROOT:+$RUNNER_ROOT/_cache}` entry below agreed only when THIS
    # process' environment carried the same `RUNNER_ROOT`, and neither scheduled artifact renders it, so
    # it was the review's falsified "one source". THE REAL COUPLING IS THE LAYOUT: every discovered
    # install's parent is asked for `_cache` (see the derivation at the shared-dir collection), which
    # cannot disagree with the pool whatever an environment says.
    SHARED_GLOBS="/tmp/actions-runner/_cache $HOME/actions-runner/_cache /home/*/actions-runner/_cache ${RUNNER_ROOT:+$RUNNER_ROOT/_cache}"
fi
MIN_CACHE_MB="${REAP_RC_MIN_CACHE_MB:-256}"
SCRATCH_DAYS="${REAP_RC_SCRATCH_DAYS:-7}"
LOG_DAYS="${REAP_RC_LOG_DAYS:-7}"
JOB_WINDOW_S="${REAP_RC_JOB_WINDOW_S:-900}"
MAX_MB="${REAP_RC_MAX_MB:-0}"
# ⛔ THE CACHE SINK'S OWN BOUND (#4216, see the header): the size a LIVE install's `.cache` is pruned
# down to, oldest entries first. ⛔ ITS DEFAULT IS RESOLVED **AFTER** THE ARGUMENT LOOP, because the
# documented default IS the per-pass cap and that cap is `--max-mb` — a value parsed below. Resolving it
# here read `$MAX_MB` BEFORE the flag was applied and silently produced 0 (= the prune DISABLED) on
# every `disk-reaper.sh` pass, i.e. the fix would have shipped inert while its record printed
# `max_mb=20480 live_cache_cap_mb=0`. (This PR's body attributes that catch to `disk-reaper.test.sh`;
# that file asserts nothing about `max_mb=`, `live_cache_cap_mb=` or `pruned=` — the arming line is now
# pinned where it lives, by `CACHE-ARMED` in `scripts/reap-runner-cache.test.sh` plus the
# `LIVE_CACHE_CAP_MB="$MAX_MB"` → `:` mutant. — #4220 review, P2)
# `0` = no bound, which restores the pre-#4216 behaviour (a live install's cache is skipped whole) — and
# because `--max-mb 0` resolves to exactly that, the reversal is NAMED at startup (see the warning below
# the function definitions).
# ⛔ A SET-BUT-EMPTY SEAM IS A REFUSAL — and it must be refused HERE, BEFORE the `:-0` default below
# turns it into a valid `0` that `_seam_ok` then accepts (#4220 review, P2). The state an operator gets
# from a unit rendered as `Environment=REAP_RC_LIVE_CACHE_CAP_MB=` (the ordinary way this mistake
# arrives) was: the bound DISABLED (= the pre-#4216 skip-whole, i.e. the fix shipping inert), the
# startup warning SILENT (it requires the seam to be UNSET), and the per-install journal line
# MISATTRIBUTING it to "REAP_RC_LIVE_CACHE_CAP_MB=0 (the explicit seam)" — telling the operator they
# wrote a `0` they never wrote. Say `0` explicitly to mean it, or unset the seam to inherit `--max-mb`.
if [ -n "${REAP_RC_LIVE_CACHE_CAP_MB+set}" ] && [ -z "${REAP_RC_LIVE_CACHE_CAP_MB:-}" ]; then
    printf '%s: FAIL-CLOSED — REAP_RC_LIVE_CACHE_CAP_MB is SET but EMPTY. As a BOUND, 0 does not mean "no limit", it means "free NOTHING": an emptied seam would silently restore the pre-#4216 skip-whole behaviour while the journal blamed an explicit `=0`. Set it to a number, say 0 explicitly to mean it, or UNSET it to inherit --max-mb\n' "$SCRIPT_NAME" >&2
    exit 3
fi
LIVE_CACHE_CAP_MB="${REAP_RC_LIVE_CACHE_CAP_MB:-0}"
LIVE_CACHE_CAP_SET=0
[ -n "${REAP_RC_LIVE_CACHE_CAP_MB+set}" ] && LIVE_CACHE_CAP_SET=1
PS_BIN="${REAP_RC_PS_BIN:-/bin/ps}"
DU_BIN="${REAP_RC_DU_BIN:-du}"
DF_BIN="${REAP_RC_DF_BIN:-df}"
SHARED_TRIGGER_FREE_MB="${REAP_RC_SHARED_TRIGGER_FREE_MB:-40960}"
case "$SHARED_TRIGGER_FREE_MB" in
    ''|*[!0-9]*) printf '%s: FAIL-CLOSED — REAP_RC_SHARED_TRIGGER_FREE_MB=%s is not a whole number of MiB; a garbage gate value must not silently disable (or widen) a delete gate\n' \
        "$SCRIPT_NAME" "$SHARED_TRIGGER_FREE_MB" >&2
        exit 2 ;;
esac
INSTALL_TRIGGER_FREE_MB="${REAP_RC_INSTALL_TRIGGER_FREE_MB:-40960}"
case "$INSTALL_TRIGGER_FREE_MB" in
    ''|*[!0-9]*) printf '%s: FAIL-CLOSED — REAP_RC_INSTALL_TRIGGER_FREE_MB=%s is not a whole number of MiB; a garbage gate value must not silently disable (or widen) a delete gate\n' \
        "$SCRIPT_NAME" "$INSTALL_TRIGGER_FREE_MB" >&2
        exit 2 ;;
esac
STAT_BIN="${REAP_RC_STAT_BIN:-stat}"
DRY_RUN="${REAP_RC_DRY_RUN:-1}"
STATE_DIR="${REAP_RC_STATE_DIR:-${DISK_REAPER_STATE_DIR:-${HOME:-}/.pi/agent/state}}"
LOG_FILE="${REAP_RC_LOG:-$STATE_DIR/runner-cache-reap.log}"
PS_TIMEOUT="${REAP_RC_PS_TIMEOUT:-60}"
DU_TIMEOUT="${REAP_RC_DU_TIMEOUT:-120}"

usage() {
    sed -n '2,200p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//' | sed -n '1,120p'
    printf '\nusage: %s [--dry-run|--apply] [--max-mb N] [--min-cache-mb N] [--scratch-days N] [--log-days N]\n' "$SCRIPT_NAME"
    printf '       %*s [--job-window S] [--help]\n' "${#SCRIPT_NAME}" ''
    exit 0
}

while [ $# -gt 0 ]; do
    case "$1" in
        --dry-run) DRY_RUN=1; shift ;;
        --apply)   DRY_RUN=0; shift ;;
        --max-mb)  [ $# -ge 2 ] || { printf '%s: --max-mb needs a number\n' "$SCRIPT_NAME" >&2; exit 2; }
                   MAX_MB="$2"; shift 2 ;;
        --min-cache-mb) [ $# -ge 2 ] || { printf '%s: --min-cache-mb needs a number\n' "$SCRIPT_NAME" >&2; exit 2; }
                   MIN_CACHE_MB="$2"; shift 2 ;;
        --scratch-days) [ $# -ge 2 ] || { printf '%s: --scratch-days needs a number\n' "$SCRIPT_NAME" >&2; exit 2; }
                   SCRATCH_DAYS="$2"; shift 2 ;;
        --log-days) [ $# -ge 2 ] || { printf '%s: --log-days needs a number\n' "$SCRIPT_NAME" >&2; exit 2; }
                   LOG_DAYS="$2"; shift 2 ;;
        --job-window) [ $# -ge 2 ] || { printf '%s: --job-window needs a number\n' "$SCRIPT_NAME" >&2; exit 2; }
                   JOB_WINDOW_S="$2"; shift 2 ;;
        --help|-h) usage ;;
        *) printf '%s: unknown argument: %s (see --help)\n' "$SCRIPT_NAME" "$1" >&2; exit 2 ;;
    esac
done

# ⛔ `--max-mb` IS THE CACHE LIVE BOUND'S DEFAULT (see its definition above): resolved HERE, after the
# loop, so an operator's `--max-mb` — the only dial `disk-reaper.sh` forwards — actually bounds a live
# install's cache. A set-but-empty seam is a REFUSAL via `_seam_ok` below, never the default.
if [ "$LIVE_CACHE_CAP_SET" = 0 ]; then LIVE_CACHE_CAP_MB="$MAX_MB"; fi
# ⛔ EVERY NUMERIC OPERAND HERE REACHES AN ARITHMETIC COMPARISON. A non-numeric value makes `[ -gt ]`
# ERROR, and under `set -u` without `-e` the error status takes the `else` arm — which on this class
# means "IDLE, reap it". So a typo in the age bound would turn a fail-closed gate into a delete
# licence. Refuse at startup instead, and bound the magnitude too (a value above intmax_t makes the
# comparison itself error, the same fail-open one size class up).
_seam_ok() { # <name> <value> — refuse a value that is not 1..9 digits
    case "${2:-}" in
        ''|*[!0-9]*)
            printf '%s: FAIL-CLOSED — %s must be a whole number (got %s)\n' "$SCRIPT_NAME" "$1" "'${2:-}'" >&2
            return 1 ;;
    esac
    local _n="${2#"${2%%[!0]*}"}"; [ -n "$_n" ] || _n=0
    if [ "${#_n}" -gt 9 ]; then
        printf '%s: FAIL-CLOSED — %s=%s is out of range (at most 9 digits can be compared)\n' "$SCRIPT_NAME" "$1" "$2" >&2
        return 1
    fi
    return 0
}
_seam_ok REAP_RC_MIN_CACHE_MB "$MIN_CACHE_MB" || exit 3
_seam_ok REAP_RC_SCRATCH_DAYS "$SCRATCH_DAYS" || exit 3
_seam_ok REAP_RC_LOG_DAYS "$LOG_DAYS" || exit 3
_seam_ok REAP_RC_JOB_WINDOW_S "$JOB_WINDOW_S" || exit 3
_seam_ok REAP_RC_MAX_MB "$MAX_MB" || exit 3
_seam_ok REAP_RC_LIVE_CACHE_CAP_MB "$LIVE_CACHE_CAP_MB" || exit 3
# ⛔ A SET-BUT-EMPTY GLOB LIST IS A REFUSAL. An emptied seam would otherwise "scan nothing" and print a
# MEASURED ZERO — an inert class reading healthy on the box it exists to free.
if [ "$RC_GLOBS_SET" = 1 ] && [ -z "$RC_GLOBS" ]; then
    printf '%s: FAIL-CLOSED — REAP_RC_GLOBS is SET but EMPTY. An empty list scans nothing and reports a measured zero; to disable the class, drop it from the pass (--only) instead\n' "$SCRIPT_NAME" >&2
    exit 3
fi
if [ "$SHARED_GLOBS_SET" = 1 ] && [ -z "$SHARED_GLOBS" ]; then
    printf '%s: FAIL-CLOSED — REAP_RC_SHARED_GLOBS is SET but EMPTY (same rule as REAP_RC_GLOBS)\n' "$SCRIPT_NAME" >&2
    exit 3
fi

log_line() { printf '%s\n' "$*"; }
log() { [ -n "${LOG_FILE:-}" ] && printf '%s\n' "$*" >>"$LOG_FILE" 2>/dev/null; return 0; }
now() { date +%s; }

# ⛔ `--max-mb 0` IS THE PER-PASS CAP'S "UNCAPPED" AND THE LIVE BOUND'S "FREE NOTHING" — SAID OUT LOUD
# (#4220 review, P3). `DISK_REAPER_RUNNER_CACHE_PASS_CAP_MB=0` is documented on the entry point as "0 =
# uncapped", and it is forwarded verbatim as `--max-mb`, which the unset seam resolves into the LIVE CACHE
# BOUND. As a bound, 0 means the strictest possible setting: every live install's cache is skipped whole,
# i.e. the pre-#4216 behaviour restored. So the one dial that means "no limit on what this pass may free"
# simultaneously disables the reclaim on exactly the population the cap was written for. Both are
# legitimate configurations, so neither is refused — but the reversal is NAMED in the pass journal every
# time it is in force, on the rule `scripts/disk-reaper.sh` already states for the sibling trigger dial
# ("a policy that reverses on one dial must never reverse silently"), which that dial gets and this one
# did not.
if [ "$LIVE_CACHE_CAP_SET" = 0 ] && [ "$LIVE_CACHE_CAP_MB" -le 0 ]; then
    log_line "reap-runner-cache: ⚠ live cache bound DISABLED by --max-mb 0 — the per-pass cap's '0 = uncapped' is ALSO this bound's default (REAP_RC_LIVE_CACHE_CAP_MB is unset), and as a BOUND 0 means 'free nothing': every live install's cache is skipped whole, which is the pre-#4216 behaviour. Set REAP_RC_LIVE_CACHE_CAP_MB to arm the bound on an uncapped pass."
    log "live cache bound DISABLED by --max-mb 0 (per-pass cap 0 = uncapped; the same 0 as a bound = free nothing) — set REAP_RC_LIVE_CACHE_CAP_MB to arm it"
fi

# ── counters (one per outcome; every one is printed, so none can be inferred from another) ───────
INSTALLS=0
CANDIDATES=0
REAPED=0
KEPT=0
SKIPPED_LIVE=0
UNMEASURABLE=0
GONE=0
FAILED=0
CAPPED=0
REMAINING=0
FREED_MB=0
CACHE_TOTAL_MB=0
# ⛔ HOW MANY `_diag` ENTRIES THE BATCHED CENSUS COULD NOT ANSWER FOR, so a per-file re-measurement is
# NAMED in the journal instead of silently costing what the batch exists to remove (#4361 review, P1).
# `CENSUS_CHUNK_FALLBACK` counts CHUNKS re-measured per operand (the batched call could not answer for
# that chunk); `CENSUS_FALLBACK` counts entries whose census cells stay EMPTY — each is then re-measured
# per file, and an entry that even THAT cannot answer is counted `unmeasurable=`, which is the counter
# that fails the pass closed (rc 3). Both halves are true and the journal does not conflate them.
CENSUS_CHUNK_FALLBACK=0
CENSUS_FALLBACK=0
# ⛔ PRUNING IS ITS OWN OUTCOME (#4216): the cache class can now reclaim bytes from an install it did
# NOT reap whole, so "how many installs had a cache pruned" and "how many bytes that bought" cannot be
# inferred from `reaped`/`freed_mb` — and `freed_mb` alone would make a 19 GB prune and a 19 GB of
# whole-cache reaps read identically. Every pruned unit is also counted in `reaped`/`candidates` (they
# ARE removals, and the entry point's record reads them), while these two count the INSTALLS and the
# bytes attributable to the prune.
PRUNED=0
PRUNED_MB=0
# ⛔ WHAT AN UNSIZED CANDIDATE CLAIMS OF THE PER-PASS CAP, kept apart from `FREED_MB` on purpose: the
# claim must BOUND the pass, while `freed_mb` must stay a measured number (#4169 review, P3).
UNSIZED_MB=0
# Entries whose size this pass did NOT read because a gate kept them without needing it.
CACHE_NOT_MEASURED=0
# A REFUSED SCOPE IS ITS OWN OUTCOME (see the exit-code table): it is not an abstention (a gate that
# could not ANSWER) and it is emphatically not a measured zero.
REFUSED=0
CENSUS="ok"
CAND_NAMES=""
# Per-install readings, printed on their own lines so an operator can see WHICH install holds the
# bytes (agent-infra#2344: a gate that acts without printing the number it read is a wish).
READINGS=""

is_dry() { [ "$DRY_RUN" = "1" ]; }

rm_path() { rm -rf -- "$1"; }
# mv_path <from> <to> — the ATOMIC half of a removal. One rename is the whole of the window in which a
# job could observe a disappearing cache; the recursive free happens afterwards, on a name no job's
# toolchain resolves (#4169 review, P2). Silent on failure on purpose: the caller VERIFIES the move
# (`[ ! -e "$path" ]`) and reports the refusal, so a `mv` that cannot run is never mistaken for one
# that did.
mv_path() { mv -- "$1" "$2" 2>/dev/null; }

# atomic_free <path> — the ONE removal primitive: RENAME the path out of the way, then free it (#4216).
# 0 = the path no longer exists and its bytes are gone; 1 = it could not be RENAMED (nothing deleted);
# 2 = it was renamed but the quarantined tree could not be freed (the bytes are on disk under LAST_Q).
# ⛔ BOTH CALLERS GO THROUGH THIS (`reap_one` and `prune_walk`) so the "probe is correct only up to one
# syscall" property cannot hold for one delete path and not the other — a job that starts during the
# free keeps its open inodes, a job that starts after the rename finds no path and re-creates it.
LAST_Q=""
atomic_free() {
    local p="$1" q
    LAST_Q=""
    q="${p}.reaping.$$"
    if ! mv_path "$p" "$q" || [ -e "$p" ] || [ -L "$p" ]; then return 1; fi
    LAST_Q="$q"
    if rm_path "$q" 2>/dev/null && [ ! -e "$q" ] && [ ! -L "$q" ]; then
        LAST_Q=""
        return 0
    fi
    return 2
}

du_kb() { # <path> — blocks occupied in KiB, or empty when the probe could not answer
    local kb
    kb="$(tb_timeout "$DU_TIMEOUT" "$DU_BIN" -sk "$1" 2>/dev/null)" || return 1
    kb="${kb%%[[:space:]]*}"
    case "$kb" in ''|*[!0-9]*) return 1 ;; esac
    printf '%s' "$kb"
}

du_mb() { # <path> — blocks occupied in MiB, or empty when the probe could not answer
    local kb
    kb="$(du_kb "$1")" || return 1
    printf '%s' "$(( kb / 1024 ))"
}

# free_mb_for_path <path> — MiB free on the filesystem holding <path>, or empty when it cannot answer.
# `df -Pk` is the POSIX spelling on Linux and on BSD/macOS alike ("-P" = one record per line), the same
# reason `du -sk` is used above; its 4th column is 1KiB blocks, so the reading is divided, not rounded.
free_mb_for_path() {
    local out kb
    out="$(tb_timeout "$DU_TIMEOUT" "$DF_BIN" -Pk "$1" 2>/dev/null)" || return 1
    kb="$(printf '%s\n' "$out" | awk 'NR==2 && $4 ~ /^[0-9]+$/ { printf "%d", $4 }') "
    kb="${kb%% *}"
    case "$kb" in ''|*[!0-9]*) return 1 ;; esac
    printf '%s' "$(( kb / 1024 ))"
}

mtime_of() { # <path> — epoch mtime, portable across GNU and BSD stat; empty when unstatable
    local m
    m="$(tb_timeout 60 "$STAT_BIN" -f '%m' "$1" 2>/dev/null)"
    case "$m" in ''|*[!0-9]*) ;; *) printf '%s' "$m"; return 0 ;; esac
    m="$(tb_timeout 60 "$STAT_BIN" -c '%Y' "$1" 2>/dev/null)"
    case "$m" in ''|*[!0-9]*) return 1 ;; *) printf '%s' "$m" ;; esac
}

# ── the path-list CENSUS: ONE `stat` per CHUNK, never one per file ──────────────────────────────
# ⛔ THE MEASURED DEFECT THIS EXISTS FOR (2026-12-08, pi-runner-cmux, agent-infra#4361). A runner
# install holds 26 787 `_diag/*.log` files. `mtime_of` pays TWO `stat` calls per file — BSD `-f %m`
# first, and on GNU `stat` `-f` is NOT a format: it treats `'%m'` as a PATH operand, prints the
# filesystem totals on stdout (five lines here; version- and filesystem-dependent) and exits **1**, so the
# numeric guard rejected that output and the `-c %Y` arm ran for EVERY file (the #3434 class) — and each
# of those sits inside `tb_timeout`, itself a fork. Four process spawns per file, and the newest-log scan
# ran that over the whole population purely to name ONE file, after which the age loop ran it again.
#   Measured: four consecutive `--size-trigger --apply` passes (11:17:49Z, 11:47:49Z, 12:17:50Z,
#   12:47:51Z) each consumed the full 30-minute watchdog (`Consumed 31min 3x.xxx s CPU time`) and freed
#   0 / 0 / 1135 / 253 MB of the 34 GB this class owns, reporting `candidates=? reaped=?` and
#   `verdict=fail-closed`. The pass died inside the FIRST install's log loop, so every later install's
#   cache was unreachable BY CONSTRUCTION — and the box then sat at 87–100% until every shard that
#   needs headroom died on `OSError: [Errno 28] No space left on device` (`test (b)/(d)/(h)/(j)` red
#   on main at 949f2c298b).
# An mtime and an allocated-block count are properties of a PATH LIST, not of one path: one `stat`
# answers a whole chunk, so a population costs ~n/256 forks instead of 4n. `%b` is the same 512-byte
# block count `du -sk` is built from, so the size the ledger prints does not change KIND.
# ⛔ GNU IS PROBED FIRST, AND THE MEASUREMENT MATTERS MORE THAN THE ORDER (#4361 review, P2). On GNU,
# `stat -f '%m' <path>` does NOT treat `-f` as a format: it prints the filesystem totals (five lines on
# stdout here; version- and filesystem-dependent) and exits **1**. So the old two-call `mtime_of` paid
# TWO `stat` invocations — plus TWO
# `tb_timeout` wrappers — per file not because the BSD probe "succeeded" but because its OUTPUT was
# non-numeric and the numeric guard rejected it. BSD's `stat -c '%Y'` fails with EMPTY stdout, so
# probing `-c` first costs one call on every host and never a wasted second one. Trust only numeric
# output, whichever spelling produced it.
CENSUS_CHUNK=256
STAT_FLAVOUR=""
stat_flavour() { # sets STAT_FLAVOUR to gnu|bsd; prints nothing (a $() would lose the memo)
    local m
    [ -n "$STAT_FLAVOUR" ] && return 0
    m="$(tb_timeout 60 "$STAT_BIN" -c '%Y' / 2>/dev/null)"
    case "$m" in ''|*[!0-9]*) STAT_FLAVOUR=bsd ;; *) STAT_FLAVOUR=gnu ;; esac
    return 0
}

stat_census() { # <flavour> <path>... → "<mtime_s> <blocks_512>" per operand, in OPERAND ORDER; rc!=0 = unanswered
    # ⛔ THE FLAVOUR IS PASSED IN, NOT RESOLVED HERE: this function is called from `$( )`, so a memo it
    # assigned would die with its subshell and re-probe the host once per chunk.
    # ⛔ AND rc!=0 DISCARDS THE WHOLE CHUNK'S OUTPUT — the fix for that is the CALLER's, not a salvage
    # here: on a partial read GNU `stat` omits the operand it could not read but still prints the
    # others, and there is no way to tell WHICH positions were omitted, so mapping k printed lines back
    # onto n operands would put an mtime on the wrong file. That is why this returns before printing
    # anything: a chunk that cannot be answered WHOLE is re-measured one operand at a time by
    # `sweep_scratch`, which is bounded (≤ CENSUS_CHUNK calls) and index-exact (#4361 review round 2, P2).
    local fmt="$1" out
    shift
    if [ "$fmt" = gnu ]; then
        out="$(tb_timeout 60 "$STAT_BIN" -c '%Y %b' "$@" 2>/dev/null)" || return 1
    else
        out="$(tb_timeout 60 "$STAT_BIN" -f '%m %b' "$@" 2>/dev/null)" || return 1
    fi
    case "$out" in ''|*[!0-9[:space:]]*) return 1 ;; esac
    # ⛔ AND EVERY LINE MUST BE EXACTLY "<digits> <digits>" (#4361 review round 5, P2). A one-field
    # answer — a `stat` that ignored the format, or a partial write — would put the MTIME in the BLOCK
    # cell, and a numeric mtime is a perfectly plausible "size": `blocks / 2048` then fabricates a figure
    # that exhausts the per-pass cap (`KEPT reason=pass-cap` for everything after it) and prints a false
    # `freed_mb` in a class whose rule is that the numbers are printed, not implied. The shape gate is
    # here rather than in the caller so the per-OPERAND re-measurement is covered by it too.
    printf '%s\n' "$out" | awk 'NF != 2 || $1 !~ /^[0-9]+$/ || $2 !~ /^[0-9]+$/ { bad = 1 } END { exit (bad || NR == 0) }' || return 1
    printf '%s\n' "$out"
}

# ── the process census: ONE read for the pass, and a FRESH one before every removal ─────────────
# A per-install `ps` would be N walks of the same table on a 12-runner box; and a census that cannot
# answer is not "idle" (see the header), so it is captured once and its failure is sticky.
# Keep exact installation roots, never a substring match on an arbitrary argument. A self-update
# changes the bin symlink while workers can still run from the old (even deleted) directory.
CENSUS_TEXT=""
# Set the caller's match in place to avoid a subshell per process.
match_install() {
    local root="$1" d
    match="?"
    for d in $INSTALL_DIRS; do
        if [ "$root" = "$d" ] || { [[ "$root" = /* ]] && [ "$root" -ef "$d" ]; }; then
            match="$d"
            break
        fi
    done
}

verified_comm() {
    local comm
    comm="$(tb_timeout "$PS_TIMEOUT" "$PS_BIN" -p "$1" -o comm= 2>/dev/null)" || return 1
    comm="${comm#"${comm%%[![:space:]]*}"}"
    comm="${comm%"${comm##*[![:space:]]}"}"
    case "$comm" in *$'\n'*) return 1 ;; "$2"|*/"$2") return 0 ;; *) return 1 ;; esac
}

verified_grep() { verified_comm "$1" grep; }
verified_dotnet() { verified_comm "$1" dotnet; }

# Map into a private stream. A short read, an invalid row or a missing trailer
# must fail the pipeline before the caller replaces its last good observation.
census_map() {
    local row kind root match pid observed=0 root1 root2 m1 m2 exists1
    while IFS= read -r row; do
        [ "$observed" = 0 ] || return 1
        case "$row" in
            observed) observed=1; continue ;;
            "dual "*)
                pid="${row#dual }"
                kind="${pid#* }"
                pid="${pid%% *}"
                case "$pid" in ''|*[!0-9]*) return 1 ;; esac
                case "$kind" in worker|listener) ;; *) return 1 ;; esac
                IFS= read -r root1 && [[ "$root1" = "dual-raw "?* ]] || return 1
                IFS= read -r root2 && [[ "$root2" = "dual-alt "?* ]] || return 1
                root1="${root1#dual-raw }"
                root2="${root2#dual-alt }"
                match_install "$root1"; m1="$match"
                match_install "$root2"; m2="$match"
                exists1=0
                if [[ "$root1" = /* ]] && { [ -e "$root1" ] || [ -L "$root1" ]; }; then exists1=1; fi
                # A literal executable path can start with "dotnet " and point
                # at another slot. An inaccessible path cannot prove a host.
                if [ "$m1" != "?" ] && [ "$m2" != "$m1" ]; then
                    match="?"
                elif [ "$m1" = "?" ] && [ "$exists1" = 1 ]; then
                    match="?"
                elif [ "$m1" != "?" ]; then
                    match="$m1"
                elif verified_dotnet "$pid"; then
                    match="$m2"
                else
                    match="?"
                fi
                printf '%s %s\n' "$kind" "$match" || return 1
                continue ;;
            "token "*)
                kind="${row#token }"
                pid="${kind#* }"
                kind="${kind%% *}"
                case "$kind" in worker|listener) ;; *) return 1 ;; esac
                case "$pid" in ''|*[!0-9]*) return 1 ;; esac
                verified_grep "$pid" && continue
                printf '%s ?\n' "$kind" || return 1
                continue ;;
            "worker "*|"listener "*|"launcher "*) ;;
            *) return 1 ;;
        esac
        kind="${row%% *}"
        pid="${row#* }"
        root="${pid#* }"
        pid="${pid%% *}"
        case "$pid" in ''|*[!0-9]*) return 1 ;; esac
        [ -n "$root" ] || return 1
        if [ "$kind" = launcher ]; then
            is_install "$root" || [ -f "$root/runsvc.sh" ] || continue
            kind=listener
        fi
        match_install "$root"
        # A plausible command prefix cannot disprove a worker. Require a
        # process observation before treating a grep argument as incidental.
        if [[ "$match" = "?" && "$root" = *[[:space:]]* ]]; then
            verified_grep "$pid" && continue
        fi
        printf '%s %s\n' "$kind" "$match" || return 1
    done
    [ -z "$row" ] || return 1
    [ "$observed" = 1 ]
}

census_read() {
    local rows
    # ax includes other accounts and non-terminal jobs. ww prevents truncation of the path.
    # A restricted Linux procfs can make even a successful all-user ps incomplete.
    if [[ "$OSTYPE" = linux* ]]; then
        awk '$2 == "/proc" { seen=1; if ($4 ~ /(^|,)hidepid=([^0,]|0[^,])/) exit 1 }
             END { if (!seen) exit 1 }' /proc/mounts || return 1  # portability-ok: Linux-only hidepid check, macOS uses ps below
    fi
    rows="$(tb_timeout "$PS_TIMEOUT" "$PS_BIN" -axww -o pid=,command= 2>/dev/null |
        awk '
            function runner_worker_token(s) {
                return s ~ /(^|\/|\[|[[:space:]])Runner\.Worker(\.dll)?\]?([[:space:]]|$)/
            }
            function runner_listener_token(s) {
                return s ~ /(^|\/|\[|[[:space:]])Runner\.Listener(\.dll)?\]?([[:space:]]|$)/
            }
            function runner_token(s) {
                return runner_worker_token(s) || runner_listener_token(s)
            }
            function parse_primary(s, out,    root, rest) {
                if (match(s, /(^|\/|\[)Runner\.Worker(\.dll)?\]?([[:space:]]|$)/))
                    out["kind"] = "worker"
                else if (match(s, /(^|\/|\[)Runner\.Listener(\.dll)?\]?([[:space:]]|$)/))
                    out["kind"] = "listener"
                else return 0
                # A spaced alias can itself contain a runner name. Flattened
                # argv cannot distinguish that from a second runner argument.
                rest = substr(s, RSTART + RLENGTH)
                root = substr(s, 1, RSTART - 1)
                if (runner_token(root) || runner_token(rest)) {
                    out["kind"] = "worker"
                    root = "?"
                } else if (!sub(/\/bin(\.[0-9][^\/]*)?$/, "", root)) root = "?"
                out["root"] = root
                return 1
            }
            NF < 2 || $1 !~ /^[0-9]+$/ { exit 1 }
            {
                raw = $0
                sub(/^[[:space:]]*[0-9]+[[:space:]]+/, "", raw)
                primary = parse_primary(raw, p1)
                alternate = 0
                host = ($2 ~ /(^|\/)dotnet$/)
                if (host) {
                    alt = raw
                    sub(/^[^[:space:]]+[[:space:]]+(exec[[:space:]]+)?/, "", alt)
                    if (alt ~ /(^|\/|\[)Runner\.(Worker|Listener)\.dll\]?([[:space:]]|$)/)
                        alternate = parse_primary(alt, p2)
                }
                if (alternate) {
                    # Even a bare DLL with no raw match needs a verified host.
                    kind = (primary && p1["kind"] == "worker") ? "worker" : p2["kind"]
                    print "dual " $1 " " kind
                    print "dual-raw " (primary ? p1["root"] : "?")
                    print "dual-alt " p2["root"]
                } else if (primary) {
                    # A native runner after a dotnet prefix is ambiguous even
                    # when the literal spaced alias still resolves.
                    if ((p1["root"] == "?" || host) && raw ~ /[[:space:]]/)
                        print "token " p1["kind"] " " $1
                    else print p1["kind"] " " $1 " " p1["root"]
                } else {
                    if (runner_worker_token(raw)) kind = "worker"
                    else if (runner_listener_token(raw)) kind = "listener"
                    else {
                        if (match(raw, /\/run\.sh([[:space:]]|$)/))
                            print "launcher " $1 " " substr(raw, 1, RSTART - 1)
                        next
                    }
                    if (raw ~ /[[:space:]]/) print "token " kind " " $1
                    else print kind " " $1 " ?"
                }
            }
            END { if (!NR) exit 1; print "observed" }
        ' | census_map)" || return 1
    CENSUS_TEXT="$rows"
}

census_refresh() { census_read; }

proc_has() { [[ $'\n'"$CENSUS_TEXT"$'\n' == *$'\n'"$1"$'\n'* ]]; }

# Only 1 authorizes removal. Even one consumer we cannot account for protects the shared root.
any_live_now() {
    local d rc
    for d in $INSTALL_DIRS; do
        install_live "$d"; rc=$?
        [ "$rc" = 1 ] || return "$rc"
    done
    if proc_has "listener ?" || proc_has "worker ?"; then
        LIVE_REASON="unattributed-runner-process"
        return 2
    fi
    return 1
}

# work_witness_newest <work-dir> — the newest mtime a JOB WROTE under `_work`, never the mtime of the
# directory this class deletes into (#4169 review, P1). ⛔ IT REPLACES `newest_mtime_under "$d/_work"`
# ENTIRELY (that helper is deleted, not merely unused: a second, weaker witness left beside this one is
# how the next reader re-introduces the bug). It IS re-read on every call, on purpose — the witness that
# must be fresh per removal is the PROCESS CENSUS (`census_refresh`); this one only has to avoid being
# a value the pass itself perturbed.
#
# ⛔ THE SELF-POISONING THIS CLOSES, stated as the mechanism because it is not obvious from a diff:
# `_work/_temp` is a DIRECT CHILD of `_work`, and `rm` of an entry inside it sets `_temp`'s OWN mtime to
# now. Taking `newest_mtime_under "$d/_work"` therefore read this class's own last delete as "a job is
# running": entry #2 of the same pass was skipped `toctou:busy-work`, the whole `_diag` arm after it was
# skipped too, and — because the poisoned mtime persists after the pass — the NEXT tick (10 min against
# a 900 s window) classified a box with no job on it as LIVE and skipped that install's `.cache` whole.
# So at most one aged scratch entry per install was ever reclaimable per pass, and the class halved its
# own duty cycle exactly while the backlog it exists to bound was still there.
#
# ⛔ THE WITNESS IS NOT WEAKENED, IT IS RE-AIMED AT THE WRITER: a live job's own writes still show up —
# files it creates inside `_temp` have fresh mtimes (so one bounded level DOWN `_temp` is asked), and
# its checkout under `_work/<repo>` is untouched by this class. What is dropped is only the mtime of a
# directory this class bumps itself. A job that merely EMPTIES `_temp` at a job boundary is no longer a
# freshness reading — that is the disclosed cost of not poisoning the witness, and it points in the
# keep-less direction only for a cache that the install-arm pressure gate (and the shared root's own
# gate) already protects on a healthy box.
work_witness_newest() {
    local d="$1" f c m best=0
    [ -d "$d" ] && [ -r "$d" ] && [ -x "$d" ] && [ ! -L "$d" ] || return 1
    for f in "$d"/*; do
        [ -e "$f" ] || [ -L "$f" ] || continue
        if [ "$f" = "$d/_temp" ]; then
            [ -d "$f" ] && [ -r "$f" ] && [ -x "$f" ] && [ ! -L "$f" ] || return 1
            for c in "$f"/*; do
                [ -e "$c" ] || [ -L "$c" ] || continue
                m="$(mtime_of "$c")" || return 1
                [ "$m" -gt "$best" ] && best="$m"
            done
            continue
        fi
        m="$(mtime_of "$f")" || return 1
        [ "$m" -gt "$best" ] && best="$m"
    done
    printf '%s' "$best"
}

# work_witness <install> — the `_work` freshness witness for one install.
work_witness() {
    work_witness_newest "${1%/}/_work"
}

# install_live <install-dir> — 0 LIVE (skip), 1 IDLE (safe to reap), 2 CANNOT ANSWER (skip).
# Sets LIVE_REASON for the report; the report is the whole point, so the reason is never inferred by
# the caller from the return code.
LIVE_REASON=""
install_live() {
    local d="$1" newest
    LIVE_REASON=""
    if [ "$CENSUS" != "ok" ]; then LIVE_REASON="census-unreadable"; return 2; fi
    # A known worker must not authorize a size-based prune over unresolved evidence.
    if proc_has "worker ?" || proc_has "listener ?"; then LIVE_REASON="unattributed-runner-process"; return 2; fi
    # A JOB IN FLIGHT is the decisive witness: Actions spawns one `Runner.Worker` per job, so its
    # presence means the install's cache is being read right now.
    if proc_has "worker $d"; then
        LIVE_REASON="worker-running"; return 0
    fi
    # ⛔ THE `_work` WITNESS IS ARGV-INDEPENDENT AND IS ASKED FIRST (#4169 review). It was gated BEHIND
    # the literal listener-argv match below, so an install whose listener argv is not that exact string
    # — `./run.sh` from the install's own cwd, a canonicalised path reached through a symlinked parent,
    # a renamed `run.sh` — fell to the `no-listener` arm and its cache was reaped WITHOUT asking the one
    # witness that does not depend on argv. Content under `_work` written inside the job window is a job
    # running or just started whatever the process table spells; the conservative direction costs one
    # pass, the other costs a job. The cost is one bounded listing per install (one level, never a walk).
    # ⛔ AND IT ASKS A WITNESS THIS CLASS CANNOT PERTURB (`work_witness`): this very function is the
    # pre-removal re-probe, and re-deriving the freshness of the SINK'S OWN directory between two
    # removals made the class skip its own remaining candidates (#4169 review, P1).
    if ! newest="$(work_witness "$d")"; then LIVE_REASON="work-unreadable"; return 2; fi
    if [ "${newest:-0}" -gt 0 ] && [ "$(( $(now) - newest ))" -le "$JOB_WINDOW_S" ]; then
        LIVE_REASON="busy-work"; return 0
    fi
    if proc_has "listener $d"; then
        # A listener with nothing fresh under `_work` is BETWEEN jobs: the cache is idle, and the next
        # job re-downloads what it needs. Reap.
        LIVE_REASON="idle-listener"; return 1
    fi
    LIVE_REASON="no-listener"; return 1
}

# cap_reached <pending-mb> — 0 when adding <pending-mb> would exceed the per-pass cap.
# ⛔ THE CAP IS ENFORCED ON THE CANDIDATE SET IN BOTH MODES. A dry run that reported every candidate
# on a box where the armed pass would stop at the cap describes a pass that cannot happen; the two
# modes must select the SAME candidates or the dry run is not a preview of anything.
cap_reached() {
    local pending="${1:-0}"
    [ "$MAX_MB" -gt 0 ] || return 1
    # ⛔ A CANDIDATE BIGGER THAN THE WHOLE CAP IS NOT REFUSED FOREVER (see the header). The measured
    # population is 21–50 GB against a 20 GB default, so testing `FREED_MB + pending > MAX_MB` from a
    # `FREED_MB` that starts at 0 refuses the headline case on EVERY tick and the box never frees it.
    # Admit exactly one such candidate per pass, while the pass has not reached its cap yet (so a
    # small candidate earlier in the pass cannot lock the big one out), and let the cap bound
    # everything after it: FREED_MB then exceeds MAX_MB and every later candidate is deferred.
    # ⛔ THE CLAIM IS `FREED_MB + UNSIZED_MB`, NOT `FREED_MB`: an unsized (`?`) candidate claims the
    # whole cap, so one admitted `du`-timeout tree caps the pass instead of leaving it uncapped
    # (#4169 review, P3). With every size measured, `UNSIZED_MB` is 0 and this is the arithmetic it
    # always was.
    if [ "$pending" -gt "$MAX_MB" ] && [ "$(( FREED_MB + UNSIZED_MB ))" -lt "$MAX_MB" ]; then
        return 1
    fi
    [ "$(( FREED_MB + UNSIZED_MB + pending ))" -gt "$MAX_MB" ]
}

still_idle() {
    local path="$1" install="$2" _live
    # Keep the pass-start evidence for later slots.
    local CENSUS_TEXT="$CENSUS_TEXT"
    # ⛔ RE-PROBE IMMEDIATELY BEFORE THE DESTRUCTIVE CALL, AGAINST A FRESH CENSUS. The classification
    # above can be minutes old on a box whose `du` is slow, and a job that started in that window must
    # not lose its cache. ⛔ THE REFRESH COMES FIRST AND ITS FAILURE IS FATAL TO THE REMOVAL: without
    # it `install_live` would answer from the pass-start text and the `toctou` arm could never fire
    # (#4169 review) — a documented gate that cannot act is worse than no gate.
    if ! census_refresh; then
        UNMEASURABLE=$((UNMEASURABLE + 1))
        log_line "KEPT   $path reason=toctou-census-unreadable (the re-probe could not RE-READ the process table; NOT removed)"
        return 1
    fi
    if [ "$install" = "-" ]; then
        any_live_now; _live=$?
    else
        install_live "$install"; _live=$?
    fi
    case "$_live" in
        1) ;;
        0) SKIPPED_LIVE=$((SKIPPED_LIVE + 1))
           log_line "SKIPPED-LIVE $path reason=toctou:${LIVE_REASON} (a job started during the pass)"
           return 1 ;;
        *) UNMEASURABLE=$((UNMEASURABLE + 1))
           log_line "KEPT   $path reason=toctou:${LIVE_REASON} live=unknown"
           return 1 ;;
    esac
    return 0
}

# reap_one <path> <size-mb|?-> <kind> <install|-> — the ONE destructive call, gated three ways.
#   1. the cap (a pass may not become the load problem it exists to fix)
#   2. a RE-PROBE against a FRESH process census, immediately before removal
#   3. `rm -rf` is not evidence: the path must be GONE afterwards or the removal FAILED
# `<install>` names the install whose liveness the re-probe re-asks; `-` is the SHARED cache root,
# whose question is the population's (any install live), because that root is not one install's.
reap_one() {
    local path="$1" size="$2" kind="$3" install="$4" _pending _q _arc
    # ⛔ AN UNSIZED CANDIDATE CLAIMS THE WHOLE CAP (#4169 review, P3). `${size%%[!0-9]*}` collapsed
    # every `?` (a `du` that timed out on a 40–50 GB tree) to 0, so such a pass was uncapped: the cap
    # promised in the docs bounded nothing on exactly the population it was written for.
    _pending="${size%%[!0-9]*}"
    case "$size" in ''|*[!0-9]*) _pending="$MAX_MB" ;; esac
    if cap_reached "$_pending"; then
        CAPPED=1; REMAINING=$((REMAINING + 1))
        log_line "KEPT   $path reason=pass-cap (per-pass cap ${MAX_MB}MB reached; the next tick continues)"
        return 0
    fi
    CANDIDATES=$((CANDIDATES + 1))
    if is_dry; then
        CAND_NAMES="${CAND_NAMES}${CAND_NAMES:+
}REAP ${size}MB ${path} kind=${kind}"
        case "$size" in
            ''|*[!0-9]*) UNSIZED_MB=$((UNSIZED_MB + MAX_MB)) ;;
            *)           FREED_MB=$((FREED_MB + size)) ;;
        esac
        return 0
    fi
    still_idle "$path" "$install" || return 0
    if [ ! -e "$path" ] && [ ! -L "$path" ]; then
        GONE=$((GONE + 1))
        log_line "GONE   $path reason=vanished-at-removal (nothing removed by this class, and not an abstention)"
        return 0
    fi
    local boundary="${path%/*}"
    [ "$kind" = cache ] && boundary="$path"
    # The subtree scan can take minutes. Refresh liveness afterwards,
    # then check only direct markers and ancestors before the rename.
    defer_removal "$path" "$boundary" && return 0
    still_idle "$path" "$install" || return 0
    defer_removal "$path" "$boundary" direct && return 0
    if [ "$kind" = shared-cache ]; then
        defer_shared_root "$boundary" && return 0
    fi
    # ⛔ RENAME FIRST, THEN FREE (#4169 review, P2). The probe above is only correct up to this
    # syscall: without it the window was the whole recursive delete — minutes on a 21–50 GB tree —
    # and a job that started inside it read a half-deleted cache, which is the failing job this class
    # exists to prevent. After the rename the PATH a job resolves no longer exists (a job that starts
    # now gets a fresh directory), while a job that started before it keeps its open inodes.
    atomic_free "$path"
    _arc=$?
    _q="$LAST_Q"
    case "$_arc" in
    1)
        FAILED=$((FAILED + 1))
        log_line "ERR    $path reason=quarantine-failed (the candidate could not be RENAMED out of the way, so it was NOT deleted: a removal that cannot first be made atomic is not attempted — a live job must never observe a half-deleted tree)"
        log "REMOVAL REFUSED (quarantine) $path"
        return 0 ;;
    2)
        FAILED=$((FAILED + 1))
        log_line "ERR    $path reason=remove-failed-quarantined path=$_q (the tree was renamed out of a live job's reach but could not be freed; the bytes are still on disk under that name and nothing else in this class matches it)"
        log "REMOVAL FAILED (quarantined) $path -> $_q"
        return 0 ;;
    esac
    REAPED=$((REAPED + 1))
    case "$size" in
        ''|*[!0-9]*) UNSIZED_MB=$((UNSIZED_MB + MAX_MB)) ;;
        *)           FREED_MB=$((FREED_MB + size)) ;;
    esac
    log_line "REAPED $path how=rm-quarantined kind=${kind} mb=${size}"
    log "reaped $path kind=$kind mb=$size how=rm-quarantined"
    return 0
}

# ══ the CACHE sink's own predicate: a CAPPED PRUNE, not a liveness skip (#4216) ═════════════════
# The header section states the policy and the measurement; this is the mechanism. Two rules keep it
# from being a free hand at a live install's cache:
#   * it stops at `LIVE_CACHE_CAP_MB` — the directory and its NEWEST entries stay, so the worst case
#     inside a live job is a re-download of an OLD entry, never a missing toolchain it cannot rebuild;
#   * it is charged against the per-pass cap like every other removal, so a tick that prunes cannot
#     become the load problem the cap exists to prevent.

# PRUNE_MAX_DEPTH — how far the descent may go before a unit is deleted whole. A cache is shallow
# (`go-build/ab/<hash>`, `pip/http-v2/<a>/<b>`), so 8 is far past any real
# layout; past it, deleting the unit whole is the disclosed OVERSHOOT (bounded by one subtree) rather
# than an unbounded walk of a tree nobody has measured.
PRUNE_MAX_DEPTH=8

# Live pruning allows known workers. Refresh after the scan without replacing
# the pass-start evidence used to classify later installs.
still_attributed() {
    local path="$1"
    local CENSUS_TEXT="$CENSUS_TEXT"
    if ! census_refresh; then
        CENSUS="unreadable"
        UNMEASURABLE=$((UNMEASURABLE + 1))
        log_line "KEPT   $path reason=toctou:census-unreadable (could not refresh the process table before live pruning)"
        return 1
    fi
    if proc_has "worker ?" || proc_has "listener ?"; then
        UNMEASURABLE=$((UNMEASURABLE + 1))
        log_line "KEPT   $path reason=toctou:unattributed-runner-process (a runner process could not be matched to an install)"
        return 1
    fi
    return 0
}

# prune_walk <dir> <depth> <cache-root> — remove the OLDEST entries under <dir> until the prune has shed what it
# needs. Globals, because bash 3.2 has no by-reference locals:
#   PW_NEED_KB    KiB the prune still has to shed   PW_FREED_KB  KiB it has shed
#   PW_BUDGET_KB  KiB left of the per-pass cap when the prune started
#   PW_UNITS      units removed   PW_STOP  empty while pruning, otherwise the reason the walk stopped
#   PW_SEQ/PW_TMP the per-directory listings (one bounded file per visited directory, cleaned up)
prune_walk() {
    local dir="$1" depth="$2" cache_root="$3" listing e m esize _arc
    PW_SEQ=$((PW_SEQ + 1))
    listing="$PW_TMP/list.$PW_SEQ"
    if ! : >"$listing" 2>/dev/null; then PW_STOP="listing-failed"; return 0; fi
    for e in "$dir"/*; do
        [ "$e" != "$dir/uv" ] || continue
        [ -e "$e" ] || [ -L "$e" ] || continue
        if [ -L "$e" ]; then
            KEPT=$((KEPT + 1))
            log_line "KEPT   $e reason=symlink (never followed in a delete path: the link holds none of the cache's bytes, so removing it would free nothing and lose the operator's layout)"
            continue
        fi
        # ⛔ AN ENTRY THIS PASS CANNOT AGE IS NOT A CANDIDATE: "oldest first" is the whole safety story
        # of pruning under a live holder, so an entry whose position in that order is UNKNOWN is kept
        # (and counted, so the pass's verdict is not a clean run).
        if ! m="$(mtime_of "$e")"; then
            UNMEASURABLE=$((UNMEASURABLE + 1))
            log_line "KEPT   $e reason=unmeasurable-mtime ('$STAT_BIN' could not age this cache entry, so its place in the oldest-first order is UNKNOWN; NOT removed)"
            continue
        fi
        printf '%s\t%s\n' "$m" "$e" >>"$listing"
    done
    # OLDEST FIRST — the mtime ascending, one entry per line.
    while IFS=$'\t' read -r m e; do
        [ -n "$e" ] || continue
        [ "$PW_NEED_KB" -gt 0 ] || break
        [ -z "$PW_STOP" ] || break
        # ⛔ THE PASS CAP BOUNDS THE PRUNE. Without this the bound on a tick is the excess of ONE
        # install, and on a 40 GB cache that is a 20 GB delete in a pass that fires 144×/day.
        if [ "$MAX_MB" -gt 0 ] && [ "$PW_FREED_KB" -ge "$PW_BUDGET_KB" ]; then
            PW_STOP="pass-cap"; CAPPED=1; REMAINING=$((REMAINING + 1)); break
        fi
        if ! esize="$(du_kb "$e")"; then
            # ⛔ AN UNSIZED UNIT CANNOT BE CHARGED TO THE CAP, so removing it would make the cap
            # unbounded on exactly the tree shape that produced the timeout. Kept, and counted.
            UNMEASURABLE=$((UNMEASURABLE + 1))
            log_line "KEPT   $e reason=unmeasurable-size ('$DU_BIN -sk' could not size this cache entry, so it cannot be charged against the pass cap; NOT removed)"
            continue
        fi
        if [ "$esize" -le "$PW_NEED_KB" ] || [ "$depth" -ge "$PRUNE_MAX_DEPTH" ] || [ ! -d "$e" ]; then
            if defer_removal "$e" "$cache_root"; then PW_STOP="cache-deferred"; break; fi
            if ! still_attributed "$e"; then PW_STOP="census-unknown"; break; fi
            if defer_removal "$e" "$cache_root" direct; then PW_STOP="cache-deferred"; break; fi
            CANDIDATES=$((CANDIDATES + 1))
            atomic_free "$e"
            _arc=$?
            case "$_arc" in
                0) PW_FREED_KB=$((PW_FREED_KB + esize))
                   PW_NEED_KB=$((PW_NEED_KB - esize))
                   PW_UNITS=$((PW_UNITS + 1))
                   REAPED=$((REAPED + 1)) ;;
                1) FAILED=$((FAILED + 1)); PW_STOP="quarantine-failed"
                   log_line "ERR    $e reason=quarantine-failed (a cache entry could not be RENAMED out of a live job's reach, so it was NOT deleted and the prune STOPS here: a removal that cannot be made atomic is not attempted by another route)" ;;
                *) FAILED=$((FAILED + 1)); PW_STOP="remove-failed-quarantined"
                   log_line "ERR    $e reason=remove-failed-quarantined path=$LAST_Q (renamed out of the job's reach but could not be freed; the bytes are still on disk under that name)" ;;
            esac
            continue
        fi
        # THE UNIT IS BIGGER THAN WHAT THE PRUNE STILL HAS TO SHED → DESCEND rather than delete it
        # whole: shedding 19 GB from a 39 GB install must not mean deleting a 30 GB `pip/` tree.
        prune_walk "$e" "$((depth + 1))" "$cache_root"
        # ...and take the husk when the descent emptied it, so its own blocks are credited too.
        [ -z "$PW_STOP" ] || break
        if defer_removal "$e" "$cache_root"; then PW_STOP="cache-deferred"; break; fi
        if ! still_attributed "$e"; then PW_STOP="census-unknown"; break; fi
        rmdir -- "$e" 2>/dev/null || true
    done < <(sort -n -k1,1 "$listing" 2>/dev/null)
    rm -f -- "$listing" 2>/dev/null
    return 0
}

# live_cache_prune <install> <cache> <size-mb|""> <press-state> <live-reason> — the live arm's WHOLE
# job, in one place, because the arms must be exhaustive: every non-pruning path falls back to the
# legacy `SKIPPED-LIVE` line, so a box whose cache cannot be bounded can never be silently ignored.
# ⛔ IT NEVER RETURNS EARLY BEFORE REPORTING: `sweep_install` returns immediately after this call, so a
# silent arm here would be an install with no cache decision in the journal at all.
live_cache_prune() {
    local inst="$1" cache="$2" before="$3" press="$4" reason="$5"
    local excess_kb planned_mb _left after_mb pruned_mb _dial
    local legacy="SKIPPED-LIVE $inst reason=skipped-live:$reason cache_mb=${before:-?}"
    # ── the arms where NOTHING is pruned, said in the pre-#4216 words ────────────────────────────
    if [ "$LIVE_CACHE_CAP_MB" -le 0 ]; then
        SKIPPED_LIVE=$((SKIPPED_LIVE + 1))
        # ⛔ NAME THE DIAL THAT DID IT, because two different ones reach here and only one is the
        # operator's explicit choice (#4220 review, P3): the seam set to 0, or `--max-mb 0` — which is
        # the per-pass cap's documented "0 = uncapped" and, unset seam, ALSO the live bound's default.
        if [ "$LIVE_CACHE_CAP_SET" = 1 ]; then
            _dial="REAP_RC_LIVE_CACHE_CAP_MB=0 (the explicit seam)"
        else
            _dial="--max-mb 0, which is the live bound's DEFAULT because the seam is unset — the per-pass cap's 'uncapped' is this bound's 'free nothing'"
        fi
        log_line "$legacy (a job is running in this install; its cache and scratch are NOT touched — the live cache bound is DISABLED by $_dial)"
        return 0
    fi
    if [ ! -e "$cache" ] || [ -L "$cache" ] || [ "$press" = "warm" ] || [ "$press" = "symlinked" ] || [ "$press" = "none" ]; then
        # A WARM filesystem, a symlinked/absent cache: the bound is not the reason this cache stays, so
        # it is reported as the whole-install skip it is (and the `INSTALL …` reading above already named
        # the free-space verdict and the reason). ⛔ AN UNANSWERABLE PROBE IS **NOT** IN THIS LIST: see the
        # arm below — it is an abstention, the same one an idle install gets.
        SKIPPED_LIVE=$((SKIPPED_LIVE + 1))
        log_line "$legacy (a job is running in this install; its cache and scratch are NOT touched — the live bound applies only under the install's own free-space gate, and this cache is not a candidate: press=${press:-none})"
        return 0
    fi
    if [ "$press" = "unanswerable" ]; then
        # ⛔ THE SAME BROKEN `df` PROBE IS THE SAME VERDICT (#4220 review, P2). On an IDLE install an
        # unanswerable free-space probe is an ABSTENTION (`reason=install-free-unmeasurable`, rc 3); here
        # it was a clean `skipped_live` (rc 0). Same probe, one pass, two opposite verdicts — and the
        # live population is exactly the one this bound exists for, so a broken `df` on a busy box read
        # `verdict=ok` over a class that reclaimed nothing: the inert-enforcer shape #4216 removes.
        # The gate cannot say whether this filesystem is under pressure, so nothing is pruned AND the
        # pass does not claim a clean run.
        UNMEASURABLE=$((UNMEASURABLE + 1))
        KEPT=$((KEPT + 1))
        log_line "KEPT   $cache reason=install-free-unmeasurable cache_mb=? live=$reason ('$DF_BIN -Pk' could not answer for this install, so the free-space gate cannot say whether ITS filesystem is under pressure; the live cache bound ${LIVE_CACHE_CAP_MB}MB is NOT applied and nothing is measured)"
        return 0
    fi
    if [ -z "$before" ]; then
        # ⛔ THE SIZE IS WHAT DECIDES HERE, so a size the probe could not answer is an ABSTENTION, not a
        # licence to prune: without it there is no excess to shed and any delete would be unbounded.
        UNMEASURABLE=$((UNMEASURABLE + 1))
        log_line "KEPT   $cache reason=live-cache-unmeasurable cache_mb=? live=$reason ('$DU_BIN -sk' could not size this cache, so the excess over the live bound ${LIVE_CACHE_CAP_MB}MB is UNKNOWN; NOT pruned)"
        return 0
    fi
    excess_kb=$(( before * 1024 - LIVE_CACHE_CAP_MB * 1024 ))
    if [ "$excess_kb" -le 0 ]; then
        # NO CHURN: under the bound, the cache is a WARM cache and touching it buys nothing.
        SKIPPED_LIVE=$((SKIPPED_LIVE + 1))
        log_line "$legacy (its cache is UNDER the live bound so nothing is pruned, and its scratch and logs are NOT touched; reason=live-cache-under-cap bound_mb=${LIVE_CACHE_CAP_MB} cache_mb_before=${before} cache_mb_after=${before} pruned_mb=0)"
        return 0
    fi
    planned_mb=$(( excess_kb / 1024 ))
    # ⛔ AN EXHAUSTED PASS BUDGET IS A KEEP, NOT A ZERO-BYTE "PRUNE". The same `reason=pass-cap` a
    # whole-cache candidate gets, so the two arms read alike and the record's `capped=1 remaining=`
    # means the same thing either way — the next tick continues where this one stopped.
    if [ "$MAX_MB" -gt 0 ] && [ "$(( FREED_MB + UNSIZED_MB ))" -ge "$MAX_MB" ]; then
        CAPPED=1; REMAINING=$((REMAINING + 1))
        SKIPPED_LIVE=$((SKIPPED_LIVE + 1))
        log_line "KEPT   $cache reason=pass-cap (this cache is OVER the live bound ${LIVE_CACHE_CAP_MB}MB, but the per-pass cap ${MAX_MB}MB is already spent; the bound is enforced on the next tick)"
        return 0
    fi
    if [ "$MAX_MB" -gt 0 ]; then
        _left=$(( MAX_MB - FREED_MB - UNSIZED_MB )); [ "$_left" -lt 0 ] && _left=0
        [ "$planned_mb" -gt "$_left" ] && planned_mb="$_left"
    fi
    # ⛔ A PRUNE THE PASS CAP TRUNCATED MUST SAY SO (#4220 review, P3). The walk's own `reason=pass-cap`
    # arm (:874) fires only when `PW_FREED_KB` REACHES `PW_BUDGET_KB` — but `PW_NEED_KB` is now clamped to
    # the same number, so the loop breaks on `PW_NEED_KB -gt 0` FIRST and that arm is unreachable on this
    # path. The result was a record that said `capped=0 remaining=0` about a prune the cap HAD truncated:
    # on this PR's own measured population (18662MB + 12241MB against `--max-mb 20480`) the second install
    # was silently cut to 1818MB while `capped=` answered "the cap did not stop anything". `capped` is
    # published for exactly one question — `scripts/disk-reaper.sh` documents it as "the per-pass cap
    # stopped it, and the next tick continues" — so it is set HERE, from the clamp itself, in BOTH modes:
    # the dry run previews the same truncation the apply would perform. (The clamp is the ONLY test: an
    # indivisible unit that goes whole and lands just under the excess is not a cap truncation.)
    if [ "$MAX_MB" -gt 0 ] && [ "$planned_mb" -lt "$(( excess_kb / 1024 ))" ]; then
        CAPPED=1; REMAINING=$((REMAINING + 1))
        log_line "CAPPED $cache reason=live-cache-pass-cap wanted_mb=$(( excess_kb / 1024 )) may_free_mb=${planned_mb} max_mb=${MAX_MB} (the per-pass cap truncated this prune; the bound is enforced on the next tick)"
    fi
    if is_dry; then
        # ⛔ THE DRY RUN SELECTS THE SAME CANDIDATE, so its preview is a preview of THIS pass: the owner
        # emits the entry point's own `REAP` row, and the row says the prune would stop at the bound.
        CANDIDATES=$((CANDIDATES + 1))
        FREED_MB=$((FREED_MB + planned_mb))
        CAND_NAMES="${CAND_NAMES}${CAND_NAMES:+
}REAP ${planned_mb}MB ${cache} kind=live-cache-over-cap"
        log_line "WOULD-PRUNE $cache reason=live-cache-over-cap live=$reason cap_mb=${LIVE_CACHE_CAP_MB} cache_mb_before=${before} cache_mb_after=not-measured would_prune_mb=${planned_mb} (dry run: the OLDEST entries would go and the directory with its newest entries would stay)"
        return 0
    fi
    # ── the prune ───────────────────────────────────────────────────────────────────────────────
    PW_TMP="$(mktemp -d "${TMPDIR:-/tmp}/rrc-prune.XXXXXX" 2>/dev/null)" || PW_TMP=""
    if [ -z "$PW_TMP" ]; then
        # A prune with nowhere to write its listings would either run unsorted (not oldest-first) or
        # not at all. It does not run: the bound is not worth an unordered delete under a live job.
        UNMEASURABLE=$((UNMEASURABLE + 1))
        log_line "KEPT   $cache reason=prune-workspace-unavailable cache_mb=${before} live=$reason (a listing directory could not be created, so the oldest-first order could not be established; NOT pruned)"
        return 0
    fi
    # ⛔ THE PRUNE'S TARGET IS THE **BUDGET**, NOT THE INSTALL'S WHOLE EXCESS (#4220 review, P1).
    # `PW_NEED_KB=$excess_kb` let one admission delete a unit up to the EXCESS, while the per-pass cap
    # was only a pre-check per unit (`PW_FREED_KB -ge PW_BUDGET_KB`), so on this PR's own measured
    # population (`39142`MB + `32721`MB at `--max-mb 20480`) install A shed 18662MB leaving 1818MB of
    # budget, and install B's 12241MB excess still authorised a whole 12000MB `uv/` entry — ~30.6GB
    # freed against a 20GB cap, in a pass this class runs 144×/day. The whole-cache path refuses exactly
    # that candidate (`cap_reached`), and the dry run already previewed the CLAMPED `planned_mb`: the two
    # modes must select the SAME candidates, so the walk gets the same clamped number. ⛔ THE DESCENT ARM
    # IS WHAT MAKES THAT TRUE FOR A **DIRECTORY** — it is NOT true for every unit: `[ ! -d "$e" ]` and
    # `depth -ge PRUNE_MAX_DEPTH` still admit a unit of ANY size, so a single FILE larger than what is
    # left of the budget goes whole and `freed_mb` can exceed `max_mb` by at most that one file. That is
    # the disclosed OVERSHOOT (docs/ops/disk-reaper.md's "a unit that cannot be subdivided goes whole and
    # overshoots"), and it is what comparable size-bounded caches do — ccache leaves a single object
    # larger than the cleanup target alone, Go's build cache never splits an oversized output — so the
    # behaviour is deliberate; the earlier wording here ("a unit larger than what is left of the budget
    # is now DESCENDED into instead of deleted whole") overstated it for the two non-subdividable arms
    # (#4220 review, P3).
    PW_NEED_KB=$(( planned_mb * 1024 ))
    PW_FREED_KB=0
    PW_UNITS=0
    PW_STOP=""
    PW_SEQ=0
    PW_BUDGET_KB=0
    [ "$MAX_MB" -gt 0 ] && PW_BUDGET_KB=$(( (MAX_MB - FREED_MB - UNSIZED_MB) * 1024 ))
    [ "$PW_BUDGET_KB" -lt 0 ] && PW_BUDGET_KB=0
    prune_walk "$cache" 0 "$cache"
    rm -rf -- "$PW_TMP" 2>/dev/null || true
    pruned_mb=$(( PW_FREED_KB / 1024 ))
    after_mb="$(du_mb "$cache")" || after_mb=""
    if [ "$PW_UNITS" -eq 0 ]; then
        # ⛔ OVER THE BOUND AND NOTHING REMOVABLE: every candidate was unmeasurable (each already counted
        # `unmeasurable`, which forces rc 3). Reporting this as a `PRUNED … pruned_mb=0` row would read
        # as "the bound was met", which is the one thing this pass cannot claim.
        # ⛔ AND IT IS COUNTED (#4220 review, P2). Every other keep in this file increments an outcome
        # counter, and `kept=` is published in the entry point's class line; this arm incremented
        # NOTHING, so an install kept OVER the bound vanished from `pruned=`, `kept=` and
        # `skipped_live=` at once. `PW_STOP=listing-failed` (a full filesystem, i.e. exactly the box this
        # class exists for) then exited rc 0 with `pruned=0 kept=0 skipped_live=0` — reading clean over a
        # cache the pass could not even enumerate. The listing/quarantine stops are INFRASTRUCTURE
        # failures, so they are an abstention (rc 3), not a clean skip. (`quarantine-failed` and
        # `remove-failed-quarantined` already force rc 4 via `failed=`.)
        KEPT=$((KEPT + 1))
        case "$PW_STOP" in
            listing-failed) UNMEASURABLE=$((UNMEASURABLE + 1)) ;;
        esac
        log_line "KEPT   $cache reason=live-cache-no-prunable-entry cache_mb=${before} live=$reason cap_mb=${LIVE_CACHE_CAP_MB} (over the bound, but no entry could be removed${PW_STOP:+ (stopped=$PW_STOP)}; NOT reported as pruned)"
        return 0
    fi
    PRUNED=$((PRUNED + 1))
    PRUNED_MB=$((PRUNED_MB + pruned_mb))
    FREED_MB=$((FREED_MB + pruned_mb))
    log_line "PRUNED $cache reason=live-cache-over-cap live=$reason cap_mb=${LIVE_CACHE_CAP_MB} cache_mb_before=${before} cache_mb_after=${after_mb:-not-measured} pruned_mb=${pruned_mb} entries=${PW_UNITS}${PW_STOP:+ stopped=$PW_STOP} (BOUNDED BY SIZE, not by the absence of a holder: the directory and its NEWEST entries stay, and a job that needs an older entry re-downloads it — which is why this cache is pruned while a live job holds the install and its scratch and logs are not touched at all)"
    log "pruned $cache kind=live-cache-over-cap live=$reason cap_mb=$LIVE_CACHE_CAP_MB before=$before after=${after_mb:-?} pruned_mb=$pruned_mb entries=$PW_UNITS${PW_STOP:+ stopped=$PW_STOP}"
    return 0
}

# ── the installs ─────────────────────────────────────────────────────────────────────────────────
# ⛔ THE MARKER DECIDES, NOT THE GLOB. A glob one component short already swept a runner INSTALL tree
# in a sibling class (`REAPED …/gh-runner-x//bin`), so a directory is an install only when it carries
# the listener binary. That also makes the wide defaults above safe.
# A job can override the uv directory without exporting that setting to the timer. Defer
# tagged caches conservatively, including their parents. Only walk pressure candidates.
cache_managed() {
    local path="$1" physical configured tags
    [ ! -L "$path" ] || return 2
    [ -d "$path" ] || return 1
    [ -r "$path" ] && [ -x "$path" ] || return 2
    if [ "${path##*/}" = uv ] || [ -e "$path/CACHEDIR.TAG" ] || [ -L "$path/CACHEDIR.TAG" ]; then
        return 0
    fi
    if [ -n "${UV_CACHE_DIR:-}" ]; then
        physical="$(cd -P -- "$path" && pwd -P)" || return 2
        configured="${UV_CACHE_DIR%/}"
        if [ -d "$UV_CACHE_DIR" ]; then
            configured="$(cd -P -- "$UV_CACHE_DIR" && pwd -P)" || return 2
        fi
        case "$physical/" in "$configured/"*) return 0 ;; esac
        if [ "${2:-}" != shared ]; then
            case "$configured/" in "$physical/"*) return 0 ;; esac
        fi
    fi
    # Shared entries are checked separately. A managed sibling cannot block all reclamation.
    [ "${2:-}" != shared ] || return 1
    if [ -e "$path/uv" ] || [ -L "$path/uv" ]; then return 0; fi
    [ "${2:-}" != direct ] || return 1
    tags="$(tb_timeout "$DU_TIMEOUT" find "$path" \( -name CACHEDIR.TAG -o -type d -name uv \) -print 2>/dev/null)" || return 2
    [ -n "$tags" ]
}

defer_managed_cache() {
    local rc
    cache_managed "$@"; rc=$?
    case "$rc" in
        1) return 1 ;;
        0) KEPT=$((KEPT + 1)); log_line "KEPT   $1 reason=uv-managed" ;;
        *) UNMEASURABLE=$((UNMEASURABLE + 1)); log_line "KEPT   $1 reason=cache-unreadable" ;;
    esac
    return 0
}

# Recheck the selected subtree and each enclosing cache boundary after slow
# probes. A tag on a parent protects even a single file in a live prune.
defer_removal() {
    local path="$1" boundary="$2"
    case "$path" in
        "$boundary"|"$boundary"/*) ;;
        *) UNMEASURABLE=$((UNMEASURABLE + 1)); log_line "KEPT   $path reason=outside-cache"; return 0 ;;
    esac
    defer_managed_cache "$path" "${3:-}" && return 0
    while [ "$path" != "$boundary" ]; do
        path="${path%/*}"
        defer_managed_cache "$path" shared && return 0
    done
    return 1
}

# A shared glob can start below a managed cache, even through a parent alias.
# Check only the physical chain, so a managed sibling stays independent.
defer_shared_root() {
    local physical
    physical="$(cd -P -- "$1" && pwd -P)" || {
        UNMEASURABLE=$((UNMEASURABLE + 1))
        log_line "KEPT   $1 reason=shared-path-unreadable"
        return 0
    }
    while [ -n "$physical" ]; do
        defer_managed_cache "$physical" shared && return 0
        physical="${physical%/*}"
    done
    return 1
}

# Leave overlapping trees to the population-wide sweep, even when an alias
# places the shared root inside a different slot's local cache.
defer_shared_overlap() {
    local path="$1" physical shared root
    [ -n "$SHARED_DIRS" ] && [ -d "$path" ] || return 1
    physical="$(cd -P -- "$path" && pwd -P)" || physical=""
    for shared in $SHARED_DIRS; do
        root="$(cd -P -- "$shared" && pwd -P)" || root=""
        if [ -z "$physical" ] || [ -z "$root" ]; then
            UNMEASURABLE=$((UNMEASURABLE + 1))
            log_line "KEPT   $path reason=shared-path-unreadable"
            return 0
        fi
        if [[ "$physical/" = "${root%/}/"* || "$root/" = "${physical%/}/"* ]]; then
            KEPT=$((KEPT + 1))
            log_line "KEPT   $path reason=shared-overlap shared=$shared"
            return 0
        fi
    done
    return 1
}

is_install() { [ -f "$1/bin/Runner.Listener" ] || [ -L "$1/bin/Runner.Listener" ]; }

SEEN_INSTALLS=" "
# Installs whose SCRATCH sink (`_work/_temp`, `_diag`) is still owed a sweep, one path per line, and
# swept only after EVERY install's cache (the deferral's reason is at the registration site).
SCRATCH_PENDING=""
sweep_install() { # <install-dir>
    # ⛔ THE SCRATCH LOCALS LIVE IN `sweep_scratch`, WHICH IS WHERE THE ARM WENT (#4361 review round 4,
    # P2): leaving `cutoff_s cutoff_l f fm newest_log newest_lm _lm` declared here read as if the log
    # sweep still ran in this function, which is exactly the confusion the deferral has to not create.
    local d="$1" cache="$1/.cache" sz="" reading
    local _press="" _press_state="none" _defer=""
    INSTALLS=$((INSTALLS + 1))
    # ── THE CHEAP GATE FIRST, THE READING AFTER (#4169 review, P3) ───────────────────────────────
    # `df` is ONE syscall on the install's own filesystem; `du -sk` of a measured cache is MINUTES
    # (21–50 GB, and `REAP_RC_DU_TIMEOUT=120` already concedes it). The free-space gate is the only
    # gate that can KEEP an entry WITHOUT knowing its size, so it is asked first and the size is read
    # only when this pass might act. Without this, a `--size-trigger` pass that fired on an unrelated
    # small filesystem (a tmpfs `/tmp`, `$HOME` on a small root) paid a `du` per install to decide
    # nothing — the cost the docs claimed was "one `df`".
    # ⛔ AND A SYMLINKED `.cache` IS NEVER `du`'d AT ALL: `du -sk <link>` dereferences its operand, so
    # the old unconditional reading described a tree this class does not own and then threw the
    # number away.
    if [ -e "$cache" ] || [ -L "$cache" ]; then
        if [ -L "$cache" ]; then
            _press_state="symlinked"
        elif defer_shared_overlap "$cache"; then
            _press_state="shared-overlap"
        elif [ "$INSTALL_TRIGGER_FREE_MB" -gt 0 ]; then
            _press="$(free_mb_for_path "$d")" || _press=""
            case "$_press" in ''|*[!0-9]*) _press="" ;; esac
            if [ -z "$_press" ]; then _press_state="unanswerable"
            elif [ "$_press" -ge "$INSTALL_TRIGGER_FREE_MB" ]; then _press_state="warm"
            else _press_state="pressure"; fi
        else
            _press_state="gate-off"
        fi
        case "$_press_state" in
            shared-overlap) _defer="shared-overlap" ;;
            symlinked)    _defer="symlink" ;;
            unanswerable) _defer="free-unmeasurable" ;;
            warm)         _defer="free-above-trigger" ;;
            *)            sz="$(du_mb "$cache")" || sz="" ;;
        esac
    else
        sz="0"
    fi
    # ⛔ A DEFERRED SIZE IS SAID SO, NEVER PRINTED AS `?`-MEANS-UNMEASURABLE: `?` is "a probe could
    # not answer"; this is "the pass did not need the number", and the two must not read alike. The
    # count goes into the SUMMARY as `cache_mb_unmeasured=`, because `cache_mb=` is then a LOWER BOUND
    # and a reader comparing it with `df` must be told why (#2344: print the reading, do not imply it).
    [ -n "$_defer" ] && CACHE_NOT_MEASURED=$((CACHE_NOT_MEASURED + 1))
    install_live "$d"; local live=$?
    # ⛔ `ANY_LIVE` IS ACCUMULATED HERE, in the ONE place every install is read, and not by a second
    # pass over the population: two reads of the same answer is how the shared root's gate and the
    # per-install verdict drift apart.
    [ "$live" = 0 ] && ANY_LIVE=1
    [ "$live" = 2 ] && ANY_UNKNOWN=1
    reading="INSTALL ${d} cache_mb=$( [ -n "$_defer" ] && printf 'not-measured(%s)' "$_defer" || printf '%s' "${sz:-?}" ) live=$( [ "$live" = 0 ] && printf yes || { [ "$live" = 2 ] && printf unknown || printf no; } ) reason=${LIVE_REASON}"
    READINGS="${READINGS}${READINGS:+
}${reading}"
    case "$sz" in ''|*[!0-9]*) ;; *) CACHE_TOTAL_MB=$((CACHE_TOTAL_MB + sz)) ;; esac

    # ── the CACHE sink gets its OWN predicate; the work sinks keep the unchanged one (#4216) ────
    # ⛔ THE ASYMMETRY IS THE POINT, and it is one line: a package cache is content-addressed and
    # regenerates, so liveness does not protect it — SIZE does (`live_cache_prune`, which prunes the
    # oldest entries down to the bound and leaves the directory and its newest entries). Every other
    # sink under this install — `_work/_temp`, `_diag` — is still skipped WHOLE while a job is in
    # flight, because there a live holder means work that cannot be re-downloaded.
    # A rename of the parent also removes uv's lock. Leave the entire cache to uv maintenance.
    if [ "$live" != 2 ] && [ -z "$_defer" ] && defer_managed_cache "$cache"; then
        _defer=managed
    fi
    if [ "$live" != 2 ] && { [ "$_defer" = shared-overlap ] || [ "$_defer" = managed ]; }; then
        if [ "$live" = 0 ]; then
            SKIPPED_LIVE=$((SKIPPED_LIVE + 1))
        else
            SCRATCH_PENDING="${SCRATCH_PENDING}${d}
"
        fi
        return 0
    fi
    if [ "$live" = 0 ]; then
        live_cache_prune "$d" "$cache" "${sz:-}" "${_press_state:-none}" "$LIVE_REASON"
        return 0
    fi
    if [ "$live" = 2 ]; then
        # An unreadable workdir can invalidate one slot even when ps succeeded.
        UNMEASURABLE=$((UNMEASURABLE + 1))
        log_line "KEPT   $d reason=$LIVE_REASON (liveness UNKNOWN, so neither its cache nor its scratch may be removed)"
        return 0
    fi

    # ── .cache: the whole directory, and the measured 445 GB ────────────────────────────────────
    if [ -e "$cache" ] || [ -L "$cache" ]; then
        # ⛔ A SYMLINKED CACHE IS NEVER FOLLOWED, AND IT IS A POLICY KEEP — NOT AN ABSTENTION
        # (#4169 review, P3). `rm -rf` on a symlink removes the LINK (harmless), but `du` and every
        # later reading would then describe a tree this class does not own — and a dangling link is a
        # box whose big disk was unmounted, which is not a state to guess at. It used to be counted
        # `unmeasurable`, and ANY unmeasurable forces rc 3 — so the ordinary operator remedy for a
        # small root volume (symlink the per-install cache onto a big disk) reddened the hourly
        # reaper FOREVER, with no seam to accept the layout. Nothing is unknown here: the line names
        # the entry, and the bytes under the target are outside this class by design.
        if [ -L "$cache" ]; then
            KEPT=$((KEPT + 1))
            log_line "KEPT   $cache reason=symlinked-cache (a POLICY keep, not an abstention: this class never follows a symlink in a delete path, so the link and its target stay the operator's; the bytes under the target are outside this class's scope and the pass does not fail closed over them)"
        elif [ -n "$sz" ] && [ "$sz" -lt "$MIN_CACHE_MB" ]; then
            # ⛔ THE SIZE BOUND, AND IT IS THE "NO CHURN" HALF OF THE POLICY. A cache is
            # content-addressed: reaping 40 GB costs every later job a re-download of what it needs,
            # and reaping 4 MB costs exactly the same trade for nothing. Below the bound the entry is
            # KEPT and NAMED, so "the cache is still there" has an answer other than "the reaper broke".
            KEPT=$((KEPT + 1))
            log_line "KEPT   $cache reason=below-min-cache (${sz}MB < ${MIN_CACHE_MB}MB — reaping it would cost the next job a re-download for no meaningful space)"
        elif [ "$INSTALL_TRIGGER_FREE_MB" -gt 0 ] && [ -z "$_press" ]; then
            # ⛔ AN UNANSWERABLE PROBE KEEPS THE CACHE. `df` failing is not evidence of pressure, and
            # reading it as "reap" is the fail-open shape the numeric seams above already refuse. It is
            # reported as UNMEASURABLE, so the pass's own verdict does not claim a clean run.
            UNMEASURABLE=$((UNMEASURABLE + 1))
            log_line "KEPT   $cache reason=install-free-unmeasurable ('$DF_BIN -Pk' could not answer for this install, so the free-space gate cannot say whether ITS filesystem is under pressure; NOT removed, and not measured)"
        elif [ "$INSTALL_TRIGGER_FREE_MB" -gt 0 ] && [ "$_press" -ge "$INSTALL_TRIGGER_FREE_MB" ]; then
            # ⛔ PRESSURE-GATED, NOT AGE-GATED — THE SAME POLICY THE SHARED ROOT ALREADY HAD (#4169
            # review, P2). Without this, EVERY pass reaped EVERY idle install's whole warm cache no
            # matter how much space the box had: the frequent pass is what made that visible (a tmpfs
            # `/tmp` in the trigger's prefix set fired it 144×/day over a healthy cache volume), but the
            # HOURLY pass did the same thing. A cache is a WARM cache, not a leak.
            KEPT=$((KEPT + 1))
            log_line "KEPT   $cache reason=install-free-above-trigger free_mb=${_press} trigger_mb=${INSTALL_TRIGGER_FREE_MB} cache_mb=not-measured (a WARM cache on a filesystem with space: this filesystem does not need the bytes, the next job would re-download them, and its size was NOT read — one \`df\` instead of a \`du\` of the whole tree)"
        else
            # ⛔ RE-MEASURE AT THE MOMENT OF ACTION for the cap: the `sz` above is a reading, the
            # number that must respect the cap is the one taken immediately before the delete.
            local sz2; sz2="$(du_mb "$cache")" || sz2=""
            reap_one "$cache" "${sz2:-?}" cache "$d"
        fi
    else
        log_line "KEPT   $cache reason=absent (this install keeps no cache here — nothing to reclaim)"
    fi

    # ── _work/_temp and _diag/*.log: DEFERRED to `sweep_scratch`, after EVERY install's cache ──────
    # ⛔ WHY THE SCRATCH ARM MOVES (measured 2026-12-08, agent-infra#4361). This arm sweeps ONE
    # population per install — the runner's `_diag/*.log`, 26 787 files on a measured install — and
    # while it ran HERE, interleaved with the cache arm, the cache of every LATER install was
    # unreachable by construction. Four consecutive `--size-trigger --apply` passes consumed the full
    # 30-minute watchdog inside the FIRST install's log loop and freed 0 / 0 / 1135 / 253 MB of the
    # 34 GB this class owns; the 12.8 GB / 10.1 GB / 10.1 GB caches on installs 3, 4 and 6 were never
    # reached, and with the box at 87–100% every shard that needs headroom died on
    # `OSError: [Errno 28] No space left on device`. So the bytes that decide whether the box can run
    # a job are reclaimed FIRST (`for d in $INSTALL_DIRS` above, then the shared roots), and the
    # population that merely tidies an install's own logs follows last.
    # ⛔ THE TOCTOU GATE IS NOT WEAKENED BY THE DEFERRAL: `reap_one` re-probes the process census
    # immediately before every removal, so an install that starts a job between the two phases loses
    # nothing — exactly as it loses nothing when a job starts mid-cache-arm.
    SCRATCH_PENDING="${SCRATCH_PENDING}${d}
"
    return 0
}

# ── the installs' own SCRATCH sink, swept AFTER every cache (see the deferral's reason above) ────
sweep_scratch() { # <install-dir>
    local d="$1" cutoff_s cutoff_l f fm sz newest_log newest_lm _lm _kb _bad _sf _f _one _want _got
    local i=0 line part _need_du=0 _fb0 _fu0 diag_young_logged diag_young_suppressed
    local -a logs=() log_mt=() log_kb=() chunk=() _cmt=() _ckb=()
    # ⛔ THE FALLBACK COUNTERS ARE PASS-GLOBAL, SO THIS INSTALL REPORTS ITS OWN DELTA (#4361 review round
    # 2, P2): reading them raw printed the CUMULATIVE number once per install, so a clean install after a
    # degraded one claimed a fallback it never paid for — twelve installs, twelve copies of one fact.
    _fb0="$CENSUS_CHUNK_FALLBACK"
    _fu0="$CENSUS_FALLBACK"
    # ⛔ THE IDLE GATE IN `sweep_install` IS WHAT MAKES `_work/_temp` SAFE HERE, and it is the whole
    # difference from `reap-runner-work.sh`, which RETAINS `_temp` because a LIVE job's step script can
    # look stale while its checkout is fresh (a long step writes once). That reasoning holds for a
    # class whose only gate is an mtime floor. This class has a second gate — the install has no job in
    # flight — so an aged entry here belongs to a job that is over, which is precisely the state
    # `reap-runner-work.sh` refuses to reason about at all. `_diag` is the same trade with the runner's
    # own listener logs (they are diagnostics, never inputs of a job). Only installs that were idle
    # when `sweep_install` read the census reach this function at all.
    cutoff_s=$(( $(now) - SCRATCH_DAYS * 86400 ))
    for f in "$d/_work/_temp"/*; do
        [ -e "$f" ] || [ -L "$f" ] || continue
        [ -L "$f" ] && { KEPT=$((KEPT + 1)); log_line "KEPT   $f reason=symlink (never followed in a delete path)"; continue; }
        fm="$(mtime_of "$f")" || { UNMEASURABLE=$((UNMEASURABLE + 1))
            log_line "KEPT   $f reason=unmeasurable-mtime (the age gate could not answer; NOT removed)"; continue; }
        if [ "$fm" -gt "$cutoff_s" ]; then
            KEPT=$((KEPT + 1))
            log_line "KEPT   $f reason=too-young (newer than ${SCRATCH_DAYS}d)"
            continue
        fi
        defer_shared_overlap "$f" && continue
        defer_removal "$f" "$d/_work/_temp" && continue
        sz="$(du_mb "$f")" || sz=""
        reap_one "$f" "${sz:-?}" scratch "$d"
    done
    cutoff_l=$(( $(now) - LOG_DAYS * 86400 ))
    # ⛔ THE NEWEST LOG IS THE LISTENER'S *CURRENT* ONE, AND UNLINKING IT RECLAIMS NOTHING and credits
    # bytes that do not exist (#4169 review, P3). `_diag/Runner_<ts>-utc.log` is held OPEN by the
    # listener for its whole lifetime: with no jobs its mtime ages past `REAP_RC_LOG_DAYS`, the age gate
    # admits it, `rm` succeeds — and the inode survives through the open descriptor, so the `du -sk`
    # taken before the delete went into `FREED_MB`/`REAPED` for bytes no `df` pair will ever show, while
    # the box lost the diagnostics an operator needs for the NEXT failure. Exactly one file per install
    # is kept — the newest, which is the one a live listener holds — and the older, closed logs under
    # here are still reaped on the same age bound.
    # ⛔ AND THE POPULATION IS CENSUSED IN CHUNKS, NOT ONE `stat` PER FILE (see `stat_census`):
    # mtime and allocated blocks for every log arrive from ~n/256 forks, so the scan that USED to eat
    # the whole pass budget now costs a handful of processes. The per-file `mtime_of` path below is
    # kept as the FAIL-SAFE for a census that did not answer — never as the plan. ⛔ AND THE FAIL-SAFE IS
    # NOT AN ABSTENTION: a file whose census cells are empty is measured per file and may STILL be
    # removed on that measurement (the pre-fix path); what never happens is a removal on a number no
    # probe produced. A chunk that cannot be answered is re-measured ONE OPERAND AT A TIME, so one
    # vanished log cannot throw the whole population's census away — that fallback would cost exactly
    # the 4-forks-per-file the batch exists to remove, and with the scratch arm now running LAST it
    # would spend the budget before any SUMMARY line (#4361 review, P1).
    for f in "$d/_diag"/*.log; do
        [ -e "$f" ] || [ -L "$f" ] || continue
        logs+=("$f")
    done
    if [ "${#logs[@]}" -gt 0 ]; then
        stat_flavour
        _sf="$STAT_FLAVOUR"
        while [ "$i" -lt "${#logs[@]}" ]; do
            chunk=("${logs[@]:$i:$CENSUS_CHUNK}")
            _want="${#chunk[@]}"
            _cmt=(); _ckb=(); _got=0
            part="$(stat_census "$_sf" "${chunk[@]}")" && while IFS= read -r line; do
                [ -n "$line" ] || continue
                _cmt+=("${line%% *}")
                _ckb+=("${line##* }")
                _got=$(( _got + 1 ))
            done <<< "$part"
            if [ "$_got" -ne "$_want" ]; then
                # ── the chunk could not be answered WHOLE: re-measure just this chunk, per operand ──
                CENSUS_CHUNK_FALLBACK=$((CENSUS_CHUNK_FALLBACK + 1))
                _cmt=(); _ckb=()
                for _f in "${chunk[@]}"; do
                    if _one="$(stat_census "$_sf" "$_f")" && [ -n "$_one" ]; then
                        _cmt+=("${_one%% *}")
                        _ckb+=("${_one##* }")
                    else
                        _cmt+=(""); _ckb+=("")
                        CENSUS_FALLBACK=$((CENSUS_FALLBACK + 1))
                    fi
                done
            fi
            log_mt+=("${_cmt[@]}")
            log_kb+=("${_ckb[@]}")
            i=$(( i + CENSUS_CHUNK ))
        done
        if [ "$(( CENSUS_CHUNK_FALLBACK - _fb0 ))" -gt 0 ] || [ "$(( CENSUS_FALLBACK - _fu0 ))" -gt 0 ]; then
            log_line "reap-runner-cache: census_fallback chunks=$(( CENSUS_CHUNK_FALLBACK - _fb0 )) unmeasured=$(( CENSUS_FALLBACK - _fu0 )) (a chunk's batched \`stat\` could not answer — one unreadable operand makes GNU \`stat\` exit 1 and its partial output is discarded, because which operands were omitted cannot be known — so that chunk was re-measured one operand at a time; the rest of the population stayed batched)"
        fi
        newest_log=""; newest_lm=-1
        i=0
        for f in "${logs[@]}"; do
            _lm="${log_mt[$i]}"
            i=$(( i + 1 ))
            # ⛔ A SYMLINK CAN NEVER BE THE KEPT FILE, so it must not be allowed to WIN the newest scan
            # either (#4361 review round 2, P2 — pre-existing, in the block this change rewrites). The
            # removal loop skips a symlink before the newest check, so a fresh `_diag/*.log` symlink
            # (`ln -s` gives it a NOW mtime) took `newest_log`, protected nothing, and let the listener's
            # REAL current log be aged-and-reaped — against this line's promise that exactly one file
            # per install is kept. Skipped here, the keep lands on the newest REAL file.
            [ -L "$f" ] && continue
            case "$_lm" in ''|*[!0-9]*) _lm="$(mtime_of "$f")" || continue ;; esac
            [ "$_lm" -gt "$newest_lm" ] && { newest_lm="$_lm"; newest_log="$f"; }
        done
        i=0
        diag_young_logged=0
        diag_young_suppressed=0
        for f in "${logs[@]}"; do
            fm="${log_mt[$i]}"; _kb="${log_kb[$i]}"
            i=$(( i + 1 ))
            [ -L "$f" ] && { KEPT=$((KEPT + 1)); log_line "KEPT   $f reason=symlink (never followed in a delete path)"; continue; }
            _bad=0
            # ⛔ AND IT IS RESET HERE, PER ENTRY (#4361 review round 3 / VGATE): `_need_du` is a
            # function-local, so setting it in the degraded arm and never clearing it made the deferral
            # STICKY — after ONE un-answerable cell every following HEALthy entry re-ran `du` and had its
            # census-derived size overwritten, which is the per-file `du` fork this whole change removes.
            _need_du=0
            case "$fm" in ''|*[!0-9]*) _bad=1 ;; esac
            case "$_kb" in ''|*[!0-9]*) _bad=1 ;; esac
            if [ "$_bad" = 1 ]; then
                # the chunk's fallback could not answer for THIS entry: measure its mtime alone.
                # ⛔ BOTH HALVES, SAID (#4361 review round 5, P2). If even that fails the entry is NOT
                # removed AND it is counted `unmeasurable=`, which is what fails the pass closed (rc 3) —
                # so a log that vanished between the glob and the probe really does paint the class
                # fail-closed, and the comment must not claim otherwise. (Bounded: the next pass does not
                # carry it, so this is a record-accuracy cost, not a durable false red on this path.)
                # ⛔ THE SIZE IS DEFERRED TOO (#4361 review round 2, P2): `du` used to run HERE, before the
                # age and newest gates, so every too-young and the kept newest log paid a fork and an IO
                # read for a number nothing was going to delete — in exactly the degraded mode where this
                # class's pass budget is the thing that dies. It is resolved just above `reap_one`.
                fm="$(mtime_of "$f")" || { UNMEASURABLE=$((UNMEASURABLE + 1))
                    log_line "KEPT   $f reason=unmeasurable-mtime (the age gate could not answer; NOT removed)"; continue; }
                _need_du=1
            else
                # `%b` is 512-byte blocks; `du -sk` reports KiB and `du_mb` divides to MiB, so
                # `blocks / 2048` is the same reading in the same unit the ledger already prints.
                sz=$(( _kb / 2048 ))
            fi
            if [ "$fm" -gt "$cutoff_l" ]; then
                KEPT=$((KEPT + 1))
                if [ "$diag_young_logged" -lt 20 ]; then
                    diag_young_logged=$((diag_young_logged + 1))
                    log_line "KEPT   $f reason=too-young (newer than ${LOG_DAYS}d)"
                else
                    diag_young_suppressed=$((diag_young_suppressed + 1))
                fi
                continue
            fi
            if [ -n "$newest_log" ] && [ "$f" = "$newest_log" ]; then
                KEPT=$((KEPT + 1))
                log_line "KEPT   $f reason=newest-log (the listener's CURRENT log: held open, so unlinking it reclaims no bytes and costs the next failure its diagnostics; the aged-and-closed logs beside it are still reaped)"
                continue
            fi
            [ "$_need_du" = 1 ] && { sz="$(du_mb "$f")" || sz=""; }
            reap_one "$f" "${sz:-?}" diag "$d"
        done
        if [ "$diag_young_suppressed" -gt 0 ]; then
            log_line "KEPT   $d/_diag summary_too_young_suppressed=$diag_young_suppressed reason=too-young (newer than ${LOG_DAYS}d — capped per-file log lines at 20 to prevent syslog bloat)"
        fi
    fi
    return 0
}

# ── the shared per-box cache root (what stops N installs holding N copies) ──────────────────────
# ⛔ ITS GATE IS STRICTER THAN A PER-INSTALL ONE: the root is used by EVERY install on the box, so it
# may only be reaped when NO install has a job in flight. Reaped only after the install sweep, so the
# answer it needs (`ANY_LIVE`) is already known.
ANY_LIVE=0
ANY_UNKNOWN=0
sweep_shared() {
    local root="$1" sz e sz2 is_inst free_mb
    [ -d "$root" ] || return 0
    # ⛔ `ANY_LIVE` IS THE CLASSIFICATION, NOT THE GATE. It was established by `sweep_install`, the one
    # place every install's liveness is read, and it is what reports the skip (and what makes cleanup
    # of a huge root cheap when a job is already known to be running). The GATE is the per-entry
    # re-probe in `reap_one` (`-` = the population question), against a FRESH census: the entries are
    # removed minutes after this classification on a box whose `du` is slow, and a job that started in
    # that window must not lose the cache it is reading.
    if [ "$CENSUS" != ok ]; then
        UNMEASURABLE=$((UNMEASURABLE + 1))
        log_line "KEPT   $root reason=census-unreadable (the SHARED root is used by every install; liveness is UNKNOWN)"
        return 0
    fi
    if [ -L "$root" ]; then
        KEPT=$((KEPT + 1))
        log_line "KEPT   $root reason=symlinked-cache (a POLICY keep, not an abstention: this class never follows a symlink in a delete path — a symlinked shared root is the operator's own layout, named here so the pass does not fail closed on it forever)"
        return 0
    fi
    # ⛔ SCOPE, BEFORE ANY DELETE AND BEFORE ANY `du` (#4169 review, P2). The install arm is
    # marker-gated (`is_install`) for the reason the header argues at length; this arm had NO equivalent,
    # so the ONE-TONK error this seam invites — naming `$RUNNER_ROOT` instead of `$RUNNER_ROOT/_cache` —
    # turned a delete surface over the runner INSTALL tree (`bin/`, `config.sh`, `.runner`, `_work/`).
    # The liveness gate does not save it: a runner between jobs is `idle-listener` BY DESIGN, so every
    # idle install under a mis-typed root is deletable. Two `stat`s close it — the root must not BE an
    # install, and must not CONTAIN one — and a refusal is the whole pass's, so nothing is deleted
    # before it (the shape `reap-runner-work.sh` already uses for a refused root).
    if is_install "$root"; then
        REFUSED=$((REFUSED + 1))
        log_line "REFUSED $root reason=shared-root-is-an-install (a shared CACHE root must not be a runner INSTALL: the seam is one component short, e.g. '\$RUNNER_ROOT' for '\$RUNNER_ROOT/_cache'; sweeping it would delete bin/, config.sh and _work/ of a live install)"
        return 0
    fi
    is_inst=""
    for e in "$root"/*; do
        [ -e "$e" ] || [ -L "$e" ] || continue
        is_install "$e" && { is_inst="$e"; break; }
    done
    if [ -n "$is_inst" ]; then
        REFUSED=$((REFUSED + 1))
        log_line "REFUSED $root reason=shared-root-contains-an-install first=$is_inst (the glob named the installs' PARENT — the seam is one component short, e.g. '\$RUNNER_ROOT' for '\$RUNNER_ROOT/_cache'; nothing under it was touched)"
        return 0
    fi
    # ⛔ THE ROOT'S READING IS TAKEN ONCE AND IS PART OF THE CLASS'S TOTAL (#4169 review, P2).
    # `cache_mb_runner_cache=` is documented as "the total bytes held by the class's caches", and this
    # root — the one the durable half creates, where every pooled install's writes land — was never
    # summed: on a pool box the record read `cache_mb_runner_cache=0 … freed_mb_runner_cache=20480`, a
    # number contradicting itself in a PR whose heading is "the numbers are printed, not implied".
    sz="$(du_mb "$root")" || sz=""
    case "$sz" in ''|*[!0-9]*) ;; *) CACHE_TOTAL_MB=$((CACHE_TOTAL_MB + sz)) ;; esac   # shared-root reading joins the class total
    if [ "$INSTALLS" -eq 0 ]; then
        if proc_has "listener ?" || proc_has "worker ?"; then
            UNMEASURABLE=$((UNMEASURABLE + 1))
            log_line "KEPT   $root reason=unattributed-runner-process live=unknown"
        else
            KEPT=$((KEPT + 1))
            log_line "KEPT   $root reason=no-runner-install"
        fi
        return 0
    fi
    if [ "$ANY_UNKNOWN" = 1 ] || proc_has "listener ?" || proc_has "worker ?"; then
        UNMEASURABLE=$((UNMEASURABLE + 1))
        log_line "KEPT   $root reason=unknown-shared-consumer live=unknown"
        return 0
    fi
    # ⛔ PRESSURE-GATED, NOT AGE-GATED (#4169 review, P3). This root has no size bound of its own, so an
    # unconditional sweep on the HOURLY pass empties a warm machine-wide cache on a box with hundreds of
    # GB free — every job then re-downloads the same packages, and the class becomes a tax on a healthy
    # machine. It is reaped only below `REAP_RC_SHARED_TRIGGER_FREE_MB` (the same 40 GB the size-triggered
    # pass uses), so the frequent pass owns it under pressure and the hourly pass leaves it warm. ⛔ THE
    # GATE SITS AFTER THE LIVENESS SKIP, so a root a job is actually using is always reported as
    # `skipped-live` — the safety verdict outranks the policy one.

    if [ "$ANY_LIVE" = 1 ]; then
        SKIPPED_LIVE=$((SKIPPED_LIVE + 1))
        log_line "SKIPPED-LIVE $root reason=skipped-live:an-install-has-a-job-running cache_mb=${sz:-?} (the SHARED cache is used by every install on this box)"
        READINGS="${READINGS}${READINGS:+
}INSTALL ${root} cache_mb=${sz:-?} live=yes reason=shared-with-a-live-install"
        return 0
    fi
    if [ "$SHARED_TRIGGER_FREE_MB" -gt 0 ]; then
        free_mb="$(free_mb_for_path "$root")"
        case "${free_mb:-}" in
            ''|*[!0-9]*)
                UNMEASURABLE=$((UNMEASURABLE + 1))
                log_line "KEPT   $root reason=free-unmeasurable ('$DF_BIN -Pk' could not answer for this root, so the free-space gate cannot say whether the box is under pressure; NOTHING under it was removed)"
                READINGS="${READINGS}${READINGS:+
}INSTALL ${root} cache_mb=${sz:-?} live=no reason=shared-free-unmeasurable"
                return 0 ;;
        esac
        if [ "$free_mb" -ge "$SHARED_TRIGGER_FREE_MB" ]; then
            KEPT=$((KEPT + 1))
            log_line "KEPT   $root reason=shared-free-above-trigger free_mb=${free_mb} trigger_mb=${SHARED_TRIGGER_FREE_MB} (a WARM shared cache on a box with space: the gate keeps it, and the size-triggered pass reaps it once free space falls below the trigger)"
            READINGS="${READINGS}${READINGS:+
}INSTALL ${root} cache_mb=${sz:-?} live=no reason=shared-kept-warm-above-trigger"
            return 0
        fi
    fi
    defer_shared_root "$root" && return 0
    READINGS="${READINGS}${READINGS:+
}INSTALL ${root} cache_mb=${sz:-?} live=no reason=shared-root-no-job-running"
    # ⛔ THE SHARED ROOT IS RECLAIMED IN PLACE, NOT DELETED. It is the `XDG_CACHE_HOME` a running
    # listener was started with: removing the DIRECTORY itself is fine for an idle box, but keeping it
    # (and emptying it) means a listener that starts between this pass and its re-probe cannot land in
    # a missing directory. Its CONTENTS are the cache.
    for e in "$root"/*; do
        [ -e "$e" ] || [ -L "$e" ] || continue
        [ -L "$e" ] && { KEPT=$((KEPT + 1)); log_line "KEPT   $e reason=symlink (never followed in a delete path)"; continue; }
        defer_managed_cache "$e" && continue
        sz2="$(du_mb "$e")" || sz2=""
        reap_one "$e" "${sz2:-?}" shared-cache "-"
    done
    return 0
}

# ── discovery ───────────────────────────────────────────────────────────────────────────────────
# ⛔ NO PATHNAME EXPANSION IN THE LIST SPLIT. An unquoted `for g in $RC_GLOBS` ALSO performs globbing,
# so on a box where `/opt/gh-runner*` matches twelve installs the loop receives twelve WORDS and the
# metacharacter strip never sees a pattern — the exact defect the entry point's `rw_df_targets`
# records. `set -f` around the split gives one word per PATTERN.
INSTALL_DIRS=""
discover() {
    local g p other _had_f=0
    case $- in *f*) _had_f=1 ;; esac
    set -f
    for g in $RC_GLOBS; do
        # The expansion is done EXPLICITLY (`compgen -G`) and never by the shell, so each element of
        # `$RC_GLOBS` is one PATTERN: with `set -f` above, a pattern that matches twelve installs
        # cannot arrive here as twelve words.
        # shellcheck disable=SC2086
        for p in $(compgen -G "$g" 2>/dev/null); do
            [ -d "$p" ] || continue
            is_install "$p" || continue
            case "$SEEN_INSTALLS" in *" $p "*) continue ;; esac
            # Two glob spellings of one slot must never receive independent verdicts.
            for other in $INSTALL_DIRS; do
                [ "$p" -ef "$other" ] && continue 2
            done
            SEEN_INSTALLS="$SEEN_INSTALLS$p "
            INSTALL_DIRS="${INSTALL_DIRS}${INSTALL_DIRS:+
}$p"
        done
    done
    [ "$_had_f" = 1 ] || set +f
    return 0
}

# glob_matched_dirs <list> — the directories a glob list matches, one per line (empty when none).
# ⛔ "MATCHED A DIRECTORY" IS NOT "MATCHED AN INSTALL", AND CONFLATING THEM WAS THE FAIL-OPEN (#4169
# review, BLOCKING). This helper used to be a yes/no directory test, so an operator-set seam that
# matched a tree holding no `bin/Runner.Listener` passed the refusal gate, fell through to the
# "measured empty population" line, and exited 0 with `census=ok installs=0` — an inert class whose
# record read `verdict_runner_cache=ok` over the sink it exists to free. Returning the MATCHES lets the
# refusal name them, so the operator sees a broken install / a seam one component short instead of
# having to re-derive why a matching glob produced no install.
glob_matched_dirs() {
    local g p _had_f=0
    case $- in *f*) _had_f=1 ;; esac
    set -f
    for g in $1; do
        # shellcheck disable=SC2086
        for p in $(compgen -G "$g" 2>/dev/null); do
            [ -d "$p" ] && printf '%s\n' "$p"
        done
    done
    [ "$_had_f" = 1 ] || set +f
    return 0
}

mkdir -p "$STATE_DIR" "$(dirname "$LOG_FILE")" 2>/dev/null || true
: >"$LOG_FILE" 2>/dev/null || LOG_FILE=""

log_line "reap-runner-cache: mode=$( is_dry && printf dry-run || printf apply ) install_globs='$RC_GLOBS' shared_globs='$SHARED_GLOBS' min_cache_mb=${MIN_CACHE_MB} scratch_days=${SCRATCH_DAYS} log_days=${LOG_DAYS} job_window=${JOB_WINDOW_S}s max_mb=${MAX_MB} live_cache_cap_mb=${LIVE_CACHE_CAP_MB} install_trigger_free_mb=${INSTALL_TRIGGER_FREE_MB} shared_trigger_free_mb=${SHARED_TRIGGER_FREE_MB}"

discover
census_read || { CENSUS="unreadable"; log_line "reap-runner-cache: ⛔ CENSUS UNREADABLE — '$PS_BIN -axww -o pid=,command=' did not answer, so no install's liveness can be proved. NOTHING will be removed and this pass is FAIL-CLOSED (a cache deleted under a live job fails the job)."; }

if [ -z "$INSTALL_DIRS" ]; then
    if [ "$RC_EXPLICIT" = 1 ]; then
        # ⛔ "MATCHED NO INSTALL" IS THE REFUSAL, NOT "MATCHED NO DIRECTORY" (#4169 review, BLOCKING).
        # The operator asserted a layout and the class found no install in it. Whether the globs matched
        # nothing at all or matched directories carrying no install marker, the class would scan
        # NOTHING — and a class that scans nothing is not a pass. Both refuse (exit 3) and both publish
        # `census=no-roots`, which `disk-reaper.sh` maps to `misconfigured` + `?`, never to a measured 0.
        _mdirs="$(glob_matched_dirs "$RC_GLOBS" | tr '\n' ' ')"
        if [ -n "${_mdirs// /}" ]; then
            _n="$(printf '%s' "$_mdirs" | wc -w | tr -d ' ')"
            printf '%s: FAIL-CLOSED — REAP_RC_GLOBS (%s) matched %s director%s [%s], but NONE carries the install marker bin/Runner.Listener; a class that scans NO INSTALL is not a pass. A directory is an install by its MARKER, never by the glob — fix the seam (or the install), do not widen it\n' \
                "$SCRIPT_NAME" "$RC_GLOBS" "$_n" "$( [ "$_n" = 1 ] && printf 'y' || printf 'ies')" "$_mdirs" >&2
        else
            printf '%s: FAIL-CLOSED — REAP_RC_GLOBS (%s) matched NO directory, and it was set EXPLICITLY; a class that scans nothing is NOT a pass\n' "$SCRIPT_NAME" "$RC_GLOBS" >&2
        fi
        log_line "reap-runner-cache: SUMMARY class=${CLASS_NAME} census=no-roots installs=0 candidates=0 reaped=0 skipped_live=0 kept=0 unmeasurable=0 refused=0 failed=0 freed_mb=0 cache_mb=0 capped=0 remaining=0"
        exit 3
    fi
    log_line "reap-runner-cache: no runner install matched $RC_GLOBS — a MEASURED empty population (this box runs no CI runner in those layouts)"
fi

# Discover shared roots before selecting local candidates. Sweep them only
# after every installation has contributed its liveness reading.
# ⛔ THE MATCHED PATHS ARE COLLECTED UNDER `set -f` AND SWEPT AFTER IT IS RESTORED. `set -f` exists to
# split the GLOB LIST into patterns; leaving it on while the sweep runs disabled GLOBBING INSIDE
# `sweep_shared`, so its `for e in "$root"/*` iterated the literal string `$root/*`, matched nothing,
# and the shared per-box cache root — the durable half of this class — was NEVER emptied. `candidates=`
# stayed 0 and the class read as a measured "nothing to do" (#4169 review: no row covered this root;
# the row it does cover is why it was found). `discover`/`INSTALL_DIRS` is the same shape: collect
# under the flag, consume after it.
SEEN_SHARED=" "
SHARED_DIRS=""
SHARED_DERIVED=""
# add_shared_dir <path> [derived] — one place that decides "is this a candidate at all", so the two
# sources below cannot disagree about existence or about the de-duplication.
add_shared_dir() {
    local p="${1%/}" _derived="${2:-}"
    [ -n "$p" ] || p="/"
    case "$SEEN_SHARED" in *" $p "*) return 0 ;; esac
    [ -d "$p" ] || return 0
    SEEN_SHARED="$SEEN_SHARED$p "
    SHARED_DIRS="${SHARED_DIRS}${SHARED_DIRS:+
}$p"
    [ "$_derived" = derived ] && SHARED_DERIVED="${SHARED_DERIVED}${SHARED_DERIVED:+ }$p"
    return 0
}
if [ -n "$SHARED_GLOBS" ]; then
    _had_f=0
    case $- in *f*) _had_f=1 ;; esac
    set -f
    for g in $SHARED_GLOBS; do
        # shellcheck disable=SC2086
        for p in $(compgen -G "$g" 2>/dev/null); do
            add_shared_dir "$p"
        done
    done
    [ "$_had_f" = 1 ] || set +f
fi
# ⛔ THE DEFAULT HAS ONE SOURCE AND IT IS THE LAYOUT, NOT AN ENVIRONMENT VARIABLE (#4169 review,
# BLOCKING). The pool writes to `${RUNNER_CACHE_ROOT-$RUNNER_ROOT/_cache}` and puts every install at
# `$RUNNER_ROOT/gh-runner-*`, so a discovered install's PARENT IS `$RUNNER_ROOT` and its `_cache` is the
# pool's default — on any box, whatever a scheduled unit happens to render into its `Environment=`.
# ⛔ DERIVING FROM `${RUNNER_ROOT:-…}` IN THIS PROCESS' ENV WAS NOT ONE SOURCE: the two units render only
# `TRIGGER_FREE_MB`/`PASS_CAP_MB`, so on `RUNNER_ROOT=/opt` (the layout `docs/ops/fleet-capacity.md`
# tells operators to use) this process saw no `RUNNER_ROOT`, derived `/tmp/actions-runner/_cache`, and
# the pool's real `/opt/_cache` sat one component away from every glob with nothing reaping it — the
# unbounded sink #4168 exists to remove, reported healthy. The derivation below cannot disagree with the
# pool, because it is read off the installs the pool itself created.
for d in $INSTALL_DIRS; do
    _p="${d%/*}"; [ -n "$_p" ] || _p="/"
    add_shared_dir "$_p/_cache" derived
done
[ -n "$SHARED_DERIVED" ] && log_line "reap-runner-cache: shared_root=derived ($SHARED_DERIVED) — a discovered install's parent is \$RUNNER_ROOT and the pool's cache root is \$RUNNER_ROOT/_cache, so this candidate cannot disagree with the pool about the default"
for d in $INSTALL_DIRS; do
    sweep_install "$d"
done
for p in $SHARED_DIRS; do
    sweep_shared "$p"
done

# ── the SCRATCH sink LAST: every install's cache and the shared roots are already swept ─────────
# ⛔ THE ORDER IS THE FIX, not a cleanup (agent-infra#4361). The scratch arm sweeps one huge
# population per install (26 787 `_diag/*.log` files measured) and it used to run interleaved with the
# cache arm, so a pass that ran out of budget inside install 1's log loop never reached install 6's
# 10 GB cache at all — 34 GB resident while the box filled and every shard on it died on ENOSPC. What
# runs last is what loses the budget, and an install's own diagnostics are the right thing to lose it
# to. `SCRATCH_PENDING` was filled by `sweep_install` for exactly the installs whose liveness it read
# as idle, and `reap_one` still re-probes the census immediately before every removal.
if [ -n "$SCRATCH_PENDING" ]; then
    while IFS= read -r _sd; do
        [ -n "$_sd" ] || continue
        sweep_scratch "$_sd"
    done <<< "$SCRATCH_PENDING"
fi
# ⛔ A SHARED ROOT THAT MATCHED NOTHING IS PRINTED, NOT ASSUMED AWAY (#4169 review, P1). The class's
# durable half moves every pooled install's writes into ONE root the pool derives
# (`$RUNNER_ROOT/_cache`), so a box whose pool root lands outside this seam's globs has its bytes one
# directory up from every candidate: the class reads `candidates=0 verdict=ok` and the sink grows
# unread. The default now derives from the same `RUNNER_ROOT`, and this line makes the remaining case —
# an operator override on ONE of the two tools — findable in the pass record instead of silent.
if [ -n "$SHARED_GLOBS" ] && [ -z "$SHARED_DIRS" ]; then
    log_line "reap-runner-cache: shared_root=absent (shared_globs='$SHARED_GLOBS' matched no directory, and no discovered install's parent holds a _cache — a pool started with a different RUNNER_CACHE_ROOT exports its XDG_CACHE_HOME elsewhere, and NOTHING in this pass covers it: name that path in REAP_RC_SHARED_GLOBS / DISK_REAPER_RUNNER_CACHE_SHARED_GLOBS)"
fi

# ── the report ─────────────────────────────────────────────────────────────────────────────────
# ⛔ EVERY READING IS PRINTED (agent-infra#2344). "the class did nothing" and "the class could not see
# anything" are different states, and only the numbers tell them apart.
[ -n "$READINGS" ] && log_line "$READINGS"
[ -n "$CAND_NAMES" ] && log_line "$CAND_NAMES"

# ⛔ A REFUSED SCOPE IS ITS OWN CENSUS STATE, AND IT IS DECIDED HERE — AFTER every sweep, so no later
# root's liveness question is answered from a census state that is about a SCOPE problem. `refused` is
# not `unmeasurable` (an abstention is a gate that could not ANSWER; a refusal is an input that was
# WRONG) and it is emphatically not `ok`: the documented refusal had no implementation at all, which
# left the class inert while its record read `verdict_runner_cache=ok` (#4169 review, BLOCKING).
if [ "$CENSUS" = ok ] && [ "$REFUSED" -gt 0 ]; then CENSUS="refused"; fi
rc=0
[ "$FAILED" -gt 0 ] && rc=4
if [ "$CENSUS" != ok ] || [ "$UNMEASURABLE" -gt 0 ] || [ "$REFUSED" -gt 0 ]; then
    # ⛔ AN UNMEASURABLE CANDIDATE IS NOT A SUCCESS. It was KEPT because the gate could not answer, and
    # a pass that cannot answer is fail-closed (rc 3) — the same rule every other owner applies. A
    # `census=unreadable` with nothing matched at all is still 3, and a `census=refused` pass removed
    # nothing by construction (the refusal precedes every delete in `sweep_shared`).
    [ "$rc" = 0 ] && rc=3
fi
if [ "$rc" = 0 ] && is_dry && [ "$CANDIDATES" -gt 0 ]; then rc=5; fi

log_line "reap-runner-cache: SUMMARY class=${CLASS_NAME} census=$CENSUS installs=${INSTALLS} cache_mb=${CACHE_TOTAL_MB} cache_mb_unmeasured=${CACHE_NOT_MEASURED} candidates=${CANDIDATES} reaped=${REAPED} pruned=${PRUNED} pruned_mb=${PRUNED_MB} skipped_live=${SKIPPED_LIVE} kept=${KEPT} unmeasurable=${UNMEASURABLE} refused=${REFUSED} gone=${GONE} failed=${FAILED} freed_mb=${FREED_MB} capped=${CAPPED} remaining=${REMAINING} scratch_days=${SCRATCH_DAYS} log_days=${LOG_DAYS} job_window=${JOB_WINDOW_S}s max_mb=${MAX_MB} live_cache_cap_mb=${LIVE_CACHE_CAP_MB}"
# ⛔ THE LOG LINE CARRIES THE POPULATION IT SCANNED (`install_globs=` / `shared_globs=`). The stdout
# header already prints them, but the LOG is the durable artifact an operator reads after the fact, and
# it is the only way a test can prove WHICH population a pass was pinned to — which is the whole point
# of `disk-reaper.test.sh` pinning this class to its fixtures (agent-infra#4169): an unpinned suite ran
# the destructive pass against the box's real `/opt/gh-runner*` installs while claiming to be hermetic.
[ -n "$LOG_FILE" ] && log "SUMMARY census=$CENSUS installs=$INSTALLS cache_mb=$CACHE_TOTAL_MB cache_mb_unmeasured=$CACHE_NOT_MEASURED candidates=$CANDIDATES reaped=$REAPED pruned=$PRUNED pruned_mb=$PRUNED_MB skipped_live=$SKIPPED_LIVE refused=$REFUSED freed_mb=$FREED_MB install_globs=$RC_GLOBS shared_globs=$SHARED_GLOBS"
command -v tb_bound_cleanup >/dev/null 2>&1 && tb_bound_cleanup
exit "$rc"
