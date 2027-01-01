#!/usr/bin/env bash
# disk-reaper.sh — ONE entry point for the three disk sinks that stop a cell (agent-infra#2032).
#
# WHY THIS EXISTS (the measured defect)
# Disk exhaustion is the SECOND reason the cloud cells stopped working, and it fails in the most
# misleading way available: the controller keeps beating, the queue reads fine, and every dispatch is
# refused, because at ~97% used a `git worktree add` or a `uv sync` cannot write.
#   cell-3 1.7 GB free (95%) · cell-2 2.2 GB (97%) · lane-1 1.1 GB (97%) on 63 GB volumes
#   biggest single offender: a stale PR worktree, /tmp/wt-pr-8915 = 1.1 GB (its PR is MERGED)
#   /tmp/wt-pr-8839 = 291 MB (merged) · /tmp/cell-home = 524 MB
#   earlier on cell-3, ~/.cache/uv alone was 7.1 GB; clearing it freed 6-7 GB
#
# THE FLEET ALREADY HAD A POLICY OWNER FOR EACH CLASS — and no one thing that ran them. SEVERAL
# scheduled ad-hoc reap PASSES existed, among them `cloud-cell-supervisor.sh prune` (the one whose
# cache arm is ARMED — `pi-cache-reap.sh --apply`, cloud-cell-supervisor.sh:4875, unattended under
# pressure), the hourly cache pass inside `orch-loop.sh` (which hardcodes `--dry-run`,
# orchestrator-harness/orch-loop.sh:4246), `pi-reap-worktrees-launchd.py` (macOS only, so cells had
# nothing), and the per-owner launchd units in `templates/launchd/` (`pi-cache-reap` hourly,
# `worktree-hygiene` every 6 h). MOST SHIPPED DISARMED (#1678): both unit templates hardcode
# `--dry-run` (com.eldato.pi-cache-reap.plist:89, com.tortoise.worktree-reaper.plist:129; arming =
# edit that argument + re-run `install-launchd.sh`), and `worktree-hygiene` renders `--dry-run`
# unless the box is armed (`~/.pi/agent/state/worktree-hygiene.armed`). So OF THOSE LEGACY PASSES,
# on a default install only `prune` reclaims and the rest merely report, so this header must not
# credit them with reaping. This pass is a DIFFERENT case: a cell installs its timer `--apply`
# (install-disk-reaper-timer.sh:108, run unconditionally by cloud-cell-bringup.sh:2240), so it DOES
# reclaim on a default cell. The clause above scopes the legacy enumeration, not this script.
# NO COUNT is claimed: the point is not how many there were, it is that none of them answered
# "is this box being reaped, and how much did the last pass free?". This script is the
# CONSOLIDATION, not another policy: it OWNS NO DELETION RULE of its own. It resolves, schedules
# and accounts for the class owners below:
#
# ⛔ NOT one of those triggers, and never was an automation: `scripts/cleanup-worktree.sh` "at
# merge time". NO AUTOMATION invokes it — `merge-one.sh` does no worktree removal and
# `admin-merge.sh` removes only its own scratch worktree; an index-bounded `git grep -n
# 'cleanup-worktree' origin/main` finds its only operational CALLER in a MANUAL step,
# `skills/commit-workflow/workflow/05-cleanup.md:20`, which a lane has to remember to run (every
# other hit is prose or a test — its own usage line, comments, a scoping doc, the guard README,
# and guard tests asserting it is REFUSED). This pass neither schedules nor accounts for
# merge-time teardown (agent-infra#3278 plan comment §4: the mass a merge hook cannot reach is
# `no-pr`/`open-pr`, which by definition have not merged). The automated merge trigger that DOES
# exist is `pi-reap-worktrees.sh` rule 4 — inside the `worktree` class below, not a merge hook.
#
#   class      owner (the single source of the delete rule)      what it reclaims
#   ---------  -------------------------------------------------  --------------------------------
#   tmp-scratch scripts/reap-tmp-scratch.sh   (#3043)            idle producer files and marked trees
#   uv         scripts/pi-cache-reap.sh       (#1987)             machine-global uv/npm/pip caches,
#                                                                 bounded BY SIZE (default 2048 MB
#                                                                 per cache), prune-then-escalate
#   venv       scripts/reap-lane-venvs.sh     (#1932 / PR #1949)  per-worktree `.venv`s whose lane
#                                                                 is gone, proven by three liveness
#                                                                 witnesses; fail-closed
#   worktree   scripts/pi-reap-worktrees.sh   (#1095)             clean, reachable, holder-free,
#              + scripts/reap-abandoned-worktrees.sh (#2542)       un-open-PR checkouts; merged heads
#                                                                 are exempt from the 7-day floor.
#                                                                 The SECOND arm covers what that
#                                                                 policy cannot reach: abandoned
#                                                                 LINKED worktree dirs under a scratch
#                                                                 root (age > 180 min AND no live
#                                                                 process's cwd/exe inside)
#   duplicate-install  scripts/reap-duplicate-installs.sh (#2542)  surplus copies of the same tool
#                                                                 install (a runner family), removing
#                                                                 only copies PROVEN idle, always
#                                                                 keeping the newest, never the last
#   runner-work scripts/reap-runner-work.sh   (#3057)            the CI runners' `_work` checkout
#                                                                 dirs (19 G measured on one cell at
#                                                                 98%): an entry is removed ONLY when
#                                                                 its newest CONTENT is older than the
#                                                                 mtime floor, and the runner's OWN
#                                                                 `_work` namespace is retained — the
#                                                                 set is DERIVED from `WORK_LAYOUT` in
#                                                                 `scripts/reap-runner-work.sh`, which
#                                                                 is its one declaration (see the class
#                                                                 comment below); it is deliberately not
#                                                                 restated here
#   runner-cache scripts/reap-runner-cache.sh (#4168)            the CI runners' per-install PACKAGE
#                                                                 CACHE (`/opt/gh-runner-*/.cache` —
#                                                                 50.1 GB in ONE install, ≈445 GB across
#                                                                 five boxes) plus aged `_work/_temp`
#                                                                 and `_diag/*.log`. An install with a
#                                                                 JOB IN FLIGHT keeps its WORK sinks
#                                                                 whole (never touched, and counted
#                                                                 in `skipped-live` only when its
#                                                                 `.cache` is NOT pruned) while its
#                                                                 `.cache` is PRUNED to a size bound
#                                                                 (#4216); see the class comment below
#                                                                 and the owner's header
#   git-pack   scripts/reap-git-packs.sh    (#4451)              the checkouts' `.git/objects/pack`
#                                                                 (58 GB / 22,147 packs on ONE cell,
#                                                                 22,145 of them `.promisor`, with
#                                                                 `gc.auto=0` so nothing ever
#                                                                 consolidates them) plus aged
#                                                                 orphaned `tmp_pack_*` / `tmp_obj_*`
#                                                                 scratch. Repacks with `--cruft`
#                                                                 (never `git gc`, never `git worktree
#                                                                 prune`, never `git reflog expire`),
#                                                                 only above a pack-count/size
#                                                                 threshold and only with a free-space
#                                                                 floor — see the class comment below
#                                                                 and the owner's header
#
# ⛔ IT NEVER DELETES A SINK ITSELF. The only recursive delete in this file is its OWN lock dir — by the
# pass that acquired it, or a lock whose recorded owner is provably GONE and which is older than the
# staleness bound (the stale reclaim; it is never a sink) — there is no `rm` of a worktree, venv or
# cache path, and that is
# the point: a fourth copy of the policy is exactly how a live lane loses its env to a sweep whose
# author only read one of the other three. If a delegate is missing, the class is FAIL-CLOSED (exit
# 3, named loudly) — never silently skipped, because a reaper that quietly does nothing reads exactly
# like a healthy box.
#
# BYTES — TWO NUMBERS, BECAUSE ONE ALONE IS A LIE (the accounting half of #1932/#1987)
#   * dry-run: per-candidate `du` (BLOCKS OCCUPIED) for what WOULD go. `du` counts blocks shared
#     with the uv cache once per link, so it OVER-STATES what removal frees ONLY on a box that
#     shares them (hardlink OR clonefile — a PER-MACHINE property; #1851 falsified the universal
#     hardlink claim, and `scripts/worktree-disk-probe.sh` measures the box in front of you).
#     Every such line states that condition.
#   * apply: the `df` delta across the class — what the filesystem ACTUALLY got back. This is the
#     number the status line and the supervisor report; it is never derived from `du`.
# A `du` figure is never reported as freed bytes, and a `df` delta that is negative or zero is
# reported as 0 for the status line while the UNCLAMPED figure is printed beside it (`df_raw=…MB`).
#
# SCHEDULING (installed by the cell bring-up, see cloud-cell-bringup.sh check_disk_reaper)
#   templates/systemd/eldato-disk-reaper.{service,timer} — hourly, `--apply`, installed and enabled
#   by `cloud-cell-bringup.sh --check` on a systemd cell. Arming is an OWNER decision (#1678 is the
#   general rule: deletion tools ship dry-run and arming is a dated, reversible owner step). This
#   feature was explicitly instructed to run unattended, so the unit is armed and the arming is
#   recorded in the unit file itself, not implied by a default.
#
#   ⛔ THERE ARE TWO CADENCES ON PURPOSE, AND NEITHER REPLACES THE OTHER (#4168 point 3).
#   `templates/systemd/eldato-disk-reaper-cache.{service,timer}` runs every 10 minutes with
#   `--size-trigger`: it MEASURES free space, does nothing at all while the box is above
#   `DISK_REAPER_RUNNER_CACHE_TRIGGER_FREE_MB` (default 40960 MB = 40 GB), and when the box is BELOW
#   it runs the `runner-cache` class ALONE, capped at `DISK_REAPER_RUNNER_CACHE_PASS_CAP_MB` (default
#   20480 MB).
#     * WHY A SECOND, FASTER CLOCK: the measured failure is a CACHE WRITE RATE, not an age. A busy
#       cell writes tens of GB of package cache per hour (#4168: cell-4 reached 2.3 GB free with 40.7
#       GB in one install), so an hourly sweep can be correct and still never hold a reserve — the
#       measured pass reclaimed 187 MB while a 40 GB cache sat untouched. A pass that only fires
#       below a threshold costs one `df` when it is not needed, so it can run often without becoming
#       load. ⛔ AND WHEN IT DOES FIRE, THE TICK IS NOT A FULL PASS (#4169 review, P3): the trigger
#       fires on ANY filesystem its glob prefixes resolve to, and those prefixes include `/tmp` and
#       `$HOME` — so on the very box the install-arm pressure gate exists for (a small tmpfs `/tmp`)
#       the tick fires while the RUNNERS' filesystem holds hundreds of GB free. The owner therefore
#       takes its free-space reading FIRST and `du` only an entry it may act on, so such a tick costs
#       one `df` per install plus (when that entry is reaped) the `du` of what it is about to free —
#       never a `du` of every warm cache. The trigger itself is still prefix-derived: a genuinely low
#       tmpfs makes the tick run, and a "require ALL sink filesystems low" rule is NOT applied here
#       because pre-created sinks legitimately do not exist yet (`$RUNNER_ROOT/_cache` is created by
#       the pool's first start). The cost is bounded by the cap and by the owner's cheap-first reading.
#     * WHY THE HOURLY PASS STAYS: the other five classes are not size-triggered and MUST NOT be — a
#       worktree, venv or runner `_work` sweep is gated on AGE and emptiness, and firing it harder
#       under pressure is exactly the "reclaim the box harder" instinct that deletes live work. The
#       hourly `--apply` pass remains the one place they run, on every class, with the gh veto.
#     * WHY THE TRIGGER PASS IS CAPPED: it is the one pass that can run 144 times a day, so an
#       uncapped pass would itself be the load problem it exists to fix. It stops at the cap and
#       reports `capped=1 remaining=<n>`; the next tick continues where it stopped.
#   The trigger pass writes its OWN record ($STATE_DIR/disk-reaper-cache.status) so it can never
#   overwrite the hourly pass's record — `--print-status` still answers for the full pass, and the
#   hourly record carries the class's own `freed_mb_runner_cache=` either way.
#
# STATUS — the supervisor's `status` verb reads this pass record (`--print-status` prints it):
#   $STATE_DIR/disk-reaper.status   key=value, written ATOMICALLY at the end of every pass
# It carries the mode, the exit code, per-class `df` bytes reclaimed, and the dry-run candidates, so
# "did the last run succeed and how much did it free" is answerable without reading a log.
#
# Usage:
#   disk-reaper.sh [--dry-run] [--apply] [--repo PATH]... [--only LIST]
#                  [--aged-days N] [--min-age S] [--print-status] [--help]
#
#   (no mode flag)   dry-run: report what WOULD be removed, with byte counts; remove NOTHING
#   --dry-run        explicit dry-run (wins over DISK_REAPER_DRY_RUN=0)
#   --apply          armed pass
#   --repo PATH      a repo whose worktrees the venv/worktree classes scan (repeatable)
#   --only LIST      comma list of uv,venv,worktree,duplicate-install,runner-work,runner-cache,git-pack,docker,logs,tmp-scratch
#                    (default: all of them)
#   --size-trigger   SIZE-TRIGGERED pass (#4168): measure free space on the runner installs'
#                    filesystem; above the threshold do NOTHING (exit 0, and say so with the reading),
#                    below it run the runner-cache class ALONE, capped. Implies --only runner-cache.
#   --aged-days N    worktree age floor passed to the owner (default 7; merged heads exempt)
#   --min-age S      venv GC age floor passed to the owner (default 1800)
#   --print-status   print the last pass record and exit (0 ok, 3 failed/stale/never, 2 usage)
#   --help           this text (exit 0)
#
# Env seams:
#   DISK_REAPER_STATE_DIR      status/log dir            (default $HOME/.pi/agent/state)
#   DISK_REAPER_STATE_DIR_FALLBACKS  colon-separated dirs used IN ORDER when the state dir above
#                              cannot be written (a full disk). Default: $XDG_RUNTIME_DIR/pi-disk-reaper
#                              (when set) then <DISK_REAPER_TMPFS_ROOT>/pi-disk-reaper-<uid>. An EMPTY
#                              value disables the fallback and restores the hard refusal (#2443)
#   DISK_REAPER_TMPFS_ROOT     where the default fallback lives, AND the root of the ONE canonical
#                              pass lock (<root>/pi-disk-reaper/disk-reaper.lock) every pass derives
#                              (default /dev/shm). Pin it identically on every pass on a box — a pass
#                              with a different value cannot see the others' canonical lock (#2443)
#   DISK_REAPER_LOG            pass log                  (default $STATE_DIR/disk-reaper.log)
#   DISK_REAPER_REPOS          colon-separated repos when no --repo is given
#   DISK_REAPER_ONLY           classes (same as --only)
#   DISK_REAPER_DRY_RUN        0 supplies the default mode only (an explicit flag always wins)
#   DISK_REAPER_WT_AGED_DAYS   worktree floor            (default 7)
#   DISK_REAPER_VENV_MIN_AGE   venv floor in seconds     (default 1800)
#   DISK_REAPER_RUNNER_GLOBS   space-separated globs naming the CI runners' `_work` roots, handed to
#                              the runner-work owner (default: /opt/gh-runner*/_work,
#                              $HOME/actions-runner*/_work, $HOME/actions-runner/*/_work,
#                              /home/*/actions-runner*/_work, /home/*/actions-runner/*/_work,
#                              /tmp/actions-runner*/_work, /tmp/actions-runner/*/_work). ⛔ BOTH
#                              DEPTHS ARE SHIPPED and the nested pair is not optional: `ci_runner_pool.sh`
#                              resolves `RUNNER_ROOT` to a durable home default (#1698; legacy `/tmp/actions-runner`)
#                              and copies the template into `$RUNNER_ROOT/<name>`, so the pooled layout
#                              puts `_work` ONE LEVEL DEEPER (`$RUNNER_ROOT/<name>/_work`) than the flat
#                              `/opt/gh-runner*/_work` installs — a flat-only default missed every pooled
#                              instance, published `roots=0 census=ok`, and left the class INERT ON A CELL
#                              WHILE READING HEALTHY (#3057 review, measured). A SET-but-EMPTY value is a
#                              REFUSAL at startup, never "scan nothing": an emptied seam would otherwise
#                              report a measured zero for a sink nothing looked at
#   DISK_REAPER_RUNNER_MIN_AGE the runner-work mtime floor in seconds (default 7200 — the only
#                              empirically validated floor, see the class note below): a `_work` entry
#                              whose NEWEST content is older than this is reapable
#   DISK_REAPER_RUNNER_CACHE_GLOBS            space-separated globs naming the runner INSTALL dirs
#                              whose `.cache` this class owns (default: /opt/gh-runner*,
#                              $HOME/actions-runner*, $HOME/actions-runner/*, /home/*/actions-runner*,
#                              /home/*/actions-runner/*, /tmp/actions-runner*,
#                              /tmp/actions-runner/*). An entry is an INSTALL only when it carries
#                              `bin/Runner.Listener`, so a wide list costs a stat and no delete surface.
#                              A SET-BUT-EMPTY value is a REFUSAL at startup, never "scan nothing"
#                              (same rule as DISK_REAPER_RUNNER_GLOBS)
#   DISK_REAPER_RUNNER_CACHE_SHARED_GLOBS     space-separated globs naming the ONE per-box cache root
#                              that pool-started runners get as `XDG_CACHE_HOME` (default:
#                              /tmp/actions-runner/_cache, $HOME/actions-runner/_cache,
#                              /home/*/actions-runner/_cache, and
#                              ${RUNNER_ROOT:+$RUNNER_ROOT/_cache} — the fourth is DERIVED from
#                              the same variable `ci_runner_pool.sh` derives its root from, so the two
#                              tools cannot disagree on a `RUNNER_ROOT=/opt` box, the layout this repo
#                              documents as live). A SET-BUT-EMPTY
#                              value is a refusal in the owner; matching NOTHING is ordinary (a box that
#                              does not use the pool layout has no shared root), so it is not — the owner
#                              PRINTS `shared_root=absent` instead, so a pool root that landed outside
#                              this seam is visible in the pass record. This is
#                              the arm that stops N installs holding N copies of the same content
#   DISK_REAPER_RUNNER_CACHE_MIN_MB           size bound on a `.cache`: below this it is KEPT (default
#                              256 MB — reaping a few MB of a content-addressed cache buys nothing and
#                              costs the next job a re-download)
#   DISK_REAPER_RUNNER_CACHE_SCRATCH_DAYS     age bound for `_work/_temp` entries (default 7)
#   DISK_REAPER_RUNNER_CACHE_LOG_DAYS         age bound for `_diag/*.log` files   (default 7)
#   DISK_REAPER_RUNNER_CACHE_JOB_WINDOW_S     "a job is running" freshness window (default 900)
#   DISK_REAPER_RUNNER_CACHE_TRIGGER_FREE_MB  the size trigger: a `--size-trigger` pass runs when
#                              free space on the cache filesystem is BELOW this (default 40960 = 40 GB)
#                              ⛔ IT ALSO DRIVES THE CLASS'S OWN TWO PRESSURE GATES (the shared root and
#                              each install's `.cache`), forwarded as
#                              `REAP_RC_SHARED_TRIGGER_FREE_MB` / `REAP_RC_INSTALL_TRIGGER_FREE_MB`, so
#                              one dial means one policy. Without the forwarding an operator who LOWERED
#                              the trigger still had the class empty the shared root at < 40 960 MB free
#                              (#4169 review, P2), and without the INSTALL gate the pass flushed every
#                              idle install's warm cache on a box the trigger fired for a tmpfs `/tmp` it
#                              does not own (#4169 review, P2).
#   DISK_REAPER_RUNNER_CACHE_PASS_CAP_MB      per-pass reclaim cap (default 20480 = 20 GB; 0 = uncapped)
#                              ⛔ IT IS ALSO THE LIVE CACHE BOUND'S DEFAULT (the class's `--max-mb`). As a
#                              BOUND, 0 is not "uncapped" — it is the strictest setting: a live install's
#                              cache is then skipped whole, the pre-#4216 behaviour. So this one dial both
#                              removes the pass's ceiling and disables the reclaim on the population the
#                              ceiling exists for. The class NAMES that reversal in its journal every time
#                              it is in force (#4220 review, P3); set REAP_RC_LIVE_CACHE_CAP_MB to arm the
#                              bound while keeping the pass uncapped.
#   DISK_REAPER_CLASS_TIMEOUT  watchdog per class, secs  (default 1800)
#   TMP_SCRATCH_REAPER         explicit class=tmp-scratch delegate path
#   REAP_TMP_ROOT              scratch filesystem measured and swept (default /tmp)
#   SYSTEM_LOGS_REAPER         explicit class=logs delegate path (default: reap-system-logs.sh beside
#                              the canonical resolution; the class bounds journald and oversized syslog)
#   REAP_LOGS_JOURNAL_MAX_MB   journal vault size bound handed to the logs owner (default 256)
#   REAP_LOGS_SYSLOG_MAX_MB    per-file syslog truncate bound handed to the logs owner (default 256)
#   DISK_REAPER_DU_TIMEOUT     watchdog per dry-run `du`, secs (default 120)
#   DISK_REAPER_STALE_SECONDS  a status older than this is STALE (default 7200)
#   CACHE_REAPER / VENV_REAPER / WORKTREE_REAPER  explicit delegate paths
#   BOUNDED_LIB                the bounded-execution helper (default: lib/bounded.sh beside this
#                              script, then $HOME/.pi/agent/scripts/lib/); a SET-but-missing value is
#                              a refusal at startup, never a silent different file (#2046)
#   TB_TIMEOUT_BIN             pin the watchdog binary (`timeout`/`gtimeout`); unusable => refusal
#   TB_TIMEOUT_FORCE_INTERNAL  1 = use the internal watchdog even where `timeout` exists
#
# BOUNDED EXECUTION (#2046). Every subprocess here runs under a wall-clock bound resolved ONCE by
# scripts/lib/bounded.sh: `timeout` -> `gtimeout` -> an internal background watchdog (same contract,
# 124 == timeout). macOS ships neither binary, so before #2046 every class failed closed with rc=3 and
# the pass completed anyway. The resolved mechanism is recorded in the pass record (`watchdog=`);
# when it is NOT GNU `timeout` the pass prints one line naming it, so the fallback is visible without
# changing the report on a host that has the real binary.
#
# Exit codes — TWO DIFFERENT OUTCOMES SHARE ONE NUMBER IN THE DELEGATES' OWN VOCABULARIES (#2036), so
# every delegate code enters this pass through `delegate_rc`, which maps it PER CLASS. The scheduled
# unit's SuccessExitStatus is written against this table:
#
#   0  pass completed, every class ok                                       unit GREEN
#   2  usage                                                                unit RED
#   3  fail-closed — the condition was NOT claimed clean: a delegate returned its own fail-closed 3
#      (a probe unavailable, a cache that could not be measured or verified, a log unwritable), a
#      delegate could not run as asked (rc 2 bad arguments, 124 its own timeout, 126/127 missing
#      binary), a class had NO repo to scan or its delegate is ABSENT (recorded as `misconfigured` +
#      `not-run`, never as a measured zero), the pass record could not be written, or a startup
#      refusal (the bounded-execution library is missing / a numeric seam is not a number).
#      ⛔ A DELEGATE'S 3 IS NOT GREEN. All three owners use 3 for "I could not do the work";
#      flattening it into the green arm made a permanently INERT reaper read as a succeeding hourly
#      job (measured: PS_BIN=/nonexistent → venv class exit 3 on a box that cannot prove any lane
#      dead) — the inert-enforcer shape this whole feature is for.
#   4  a class completed but at least one removal FAILED; also a lock directory that cannot be
#      created at all (a filesystem problem), and a pass whose record could not be written while its
#      verdict was a green one (with no record there is no alarm channel left).          unit RED
#   5  a class reported an OVER-BOUND condition: a cache over its bound in a dry run, or (in an APPLY
#      pass) the venv owner finishing BELOW its own free-disk floor — `reap-lane-venvs.sh` 5, #1949.
#      ⛔ IT IS KEPT, not discarded: `worst_rc` used to drop it and the venv class recorded
#      `rc=0 verdict=ok` for exactly that state — the #2156 false PASS. In APPLY mode it RANKS WITH A
#      FAIL-CLOSED CLASS (3), because the condition the floor exists to surface is still present and
#      nothing was reclaimed; in a dry run it is informative (and `ok=1`).                unit RED (apply)
#                                                                                        unit GREEN (dry)
#   6  a delegate DEFERRED the pass — it ran, declined to act, and claimed nothing: another pass holds
#      its lock (pi-cache-reap.sh 4), or a live `uv` holds the cache so evicting it would be
#      unprovable (pi-cache-reap.sh 7, #2036) — OR this pass itself did not run because another
#      disk-reaper holds THIS lock (routine when a manual pass outruns the hourly tick).
#      That is the routine state of a busy cell, so it must not paint the unit red — an alarm that
#      fires hourly on a healthy box is one nobody reads — while the RECORD still says
#      `ok=0 verdict_<class>=deferred`. The verdict channel is the record; the unit's colour is not.
#      ⛔ DEFERRED IS NOT FAIL-CLOSED. Only codes that mean "ran, declined, claimed nothing" may
#      become 6; anything that means "I could not do the work" stays 3 and stays red.
#   8  SKIPPED-WITHOUT-RUNNING, SUSTAINED — the pass did not run because a live holder kept THIS lock for
#      DISK_REAPER_SKIP_ALERT_AFTER consecutive ticks OF ITS OWN CADENCE (agent-infra#4460). Distinct from
#      6 ON PURPOSE: 6 is one overlap, 8 is the scheduled work not happening for hours. The count is PER
#      CADENCE because the two units tick at 3600 s and 600 s: the default is the number of that unit's
#      ticks spanning three hours (3 hourly, 18 at 600 s), so one slow working cache pass — bounded by
#      CLASS_TIMEOUT=1800 s, i.e. three of its own ticks — cannot redden a unit that is doing its job.
#      A run that did not happen is
#      the no-op-gate class (#4336), so it must NOT stay green — the unit does not accept 8 and
#      `systemctl --failed` shows it.                                                       unit RED
#
# Severity, worst wins: 3 > 4 > 6 > 5 > 0 — in `_rc_rank`, one place.
#
set -uo pipefail

SCRIPT_NAME="disk-reaper.sh"

STATE_DIR="${DISK_REAPER_STATE_DIR:-${HOME:-}/.pi/agent/state}"
LOG="${DISK_REAPER_LOG:-$STATE_DIR/disk-reaper.log}"
STATUS="$STATE_DIR/disk-reaper.status"
LOCK_DIR="$STATE_DIR/disk-reaper.lock"
LOCK_STALE_SECONDS="${DISK_REAPER_LOCK_STALE_SECONDS:-1800}"

DRY_RUN="${DISK_REAPER_DRY_RUN:-1}"
ONLY="${DISK_REAPER_ONLY:-uv,venv,worktree,duplicate-install,runner-work,runner-cache,git-pack,docker,logs,tmp-scratch}"
ONLY_GIVEN=0      # 1 when --only was passed, so an EMPTY list is a refusal and not the default
WT_AGED_DAYS="${DISK_REAPER_WT_AGED_DAYS:-7}"
VENV_MIN_AGE="${DISK_REAPER_VENV_MIN_AGE:-1800}"
# ── class=runner-work (the CI runners' `_work` sink) ─────────────────────────────────────────────
# ⛔ `-` NOT `:-`, AND SET-BUT-EMPTY IS A REFUSAL (see the startup check below). `${X:-default}` would
# substitute the DEFAULTS for an emptied seam, so an operator (or a rendered unit) that emptied the
# glob list to "turn the class off" would instead get the WIDEST possible sweep — the delete direction.
# This is the same rule BOUNDED_LIB gets: a set value is authoritative, and a wrong one is loud.
# ⛔ BOTH DEPTHS: a flat install (`/opt/gh-runner-x64/_work`, cell c1) and the POOLED layout
# `ci_runner_pool.sh` creates (`$RUNNER_ROOT/<name>/_work`, durable home default per #1698, legacy
# `/tmp/actions-runner`). Only the flat form shipped first, and on a pooled cell it matched nothing —
# which the class is designed to read as a MEASURED EMPTY POPULATION (`census=ok`), so the sink filled
# while the hourly pass read healthy. The owner's basename-is-`_work` gate makes the wider patterns safe
# and `SEEN_ROOTS` dedupes the overlap, so widening costs one comparison and no deletion surface.
RUNNER_GLOBS="${DISK_REAPER_RUNNER_GLOBS-/opt/gh-runner*/_work $HOME/actions-runner*/_work $HOME/actions-runner/*/_work /home/*/actions-runner*/_work /home/*/actions-runner/*/_work /tmp/actions-runner*/_work /tmp/actions-runner/*/_work}"
RUNNER_GLOBS_EXPLICIT=0
if [ -n "${DISK_REAPER_RUNNER_GLOBS+set}" ]; then RUNNER_GLOBS_EXPLICIT=1; fi
# The floor: a `_work` entry whose NEWEST CONTENT is older than this is reapable. ⛔ THE SHIPPED VALUE IS
# THE ONLY ONE ANYTHING VALIDATED (7200 s, the 120-minute hand reap that took c1 98 % → 90 % with no job
# disturbed) and it was 3600 s at an earlier head — HALF the measured floor, in a class that is in the
# default `DISK_REAPER_ONLY` below and is installed by a timer whose `ExecStart` carries `--apply`. A
# default is what runs when nobody reads the header, so it may not be the aggressive side of a measured
# trade. It is a SEAM because a box running long quiet steps needs a higher one, and raising it is the
# intended response — never a process-check (see the owner's header).
RUNNER_MIN_AGE="${DISK_REAPER_RUNNER_MIN_AGE:-7200}"
# ── class=runner-cache (#4168: the per-install `.cache`, 50.1 GB in ONE install) ─────────────
# ⛔ `-` NOT `:-` ON BOTH GLOB LISTS, AND SET-BUT-EMPTY IS A REFUSAL — the same rule and the same reason
# as DISK_REAPER_RUNNER_GLOBS above: `${X:-default}` would substitute the WIDEST list for an operator
# who emptied the seam to turn the class off, which is the DELETE direction.
# ⛔ THE INSTALL GLOBS ARE NOT `${RUNNER_GLOBS%/\/_work}`. They list INSTALL dirs, and the owner decides
# what an install is by its `bin/Runner.Listener` marker — never by what the glob matched. A seam ONE
# COMPONENT SHORT has already swept a runner install tree in this family (`REAPED …/gh-runner-x//bin`,
# recorded in docs/ops/disk-reaper.md), so the marker is the gate and the glob is only a search.
RUNNER_CACHE_GLOBS="${DISK_REAPER_RUNNER_CACHE_GLOBS-/opt/gh-runner* $HOME/actions-runner* $HOME/actions-runner/* /home/*/actions-runner* /home/*/actions-runner/* /tmp/actions-runner* /tmp/actions-runner/*}"
RUNNER_CACHE_GLOBS_EXPLICIT=0
if [ -n "${DISK_REAPER_RUNNER_CACHE_GLOBS+set}" ]; then RUNNER_CACHE_GLOBS_EXPLICIT=1; fi
RUNNER_CACHE_SHARED_GLOBS="${DISK_REAPER_RUNNER_CACHE_SHARED_GLOBS-/tmp/actions-runner/_cache $HOME/actions-runner/_cache /home/*/actions-runner/_cache ${RUNNER_ROOT:+$RUNNER_ROOT/_cache}}"
# ⛔ THE GLOBS ABOVE ARE NOT THE ONLY SOURCE OF THE SHARED ROOT (#4169 review, BLOCKING). The owner also
# asks every DISCOVERED install's parent for `_cache`, because that is the pool's own default
# (`ci_runner_pool.sh`: `CACHE_ROOT=${RUNNER_CACHE_ROOT-$RUNNER_ROOT/_cache}`, installs at
# `$RUNNER_ROOT/gh-runner-*`) read off the layout instead of off this process' environment — which
# renders no `RUNNER_ROOT` in either artifact, so the `${RUNNER_ROOT:-…}` entry above is only correct
# when the invoicing shell happens to export it. On `RUNNER_ROOT=/opt` (the cells' measured layout) the
# owner reaches `/opt/_cache` through the derivation whether or not this list matches anything.
# `rc_df_targets` deliberately stays on the globs: the derived root sits beside the installs, so the
# per-filesystem `df` pair taken for the install globs already covers the bytes it frees.
# 7 days, not the runner-work class's 2 hours: `_work/_temp` holds a LIVE job's `$RUNNER_TEMP`
# (`reap-runner-work.sh` retains it for exactly that reason), and this class only touches it when the
# install is provably IDLE — but the floor is still the operator's dial, and a week is far above the
# longest job this fleet runs. Lowering it is a deliberate act, never a default.
RUNNER_CACHE_MIN_MB="${DISK_REAPER_RUNNER_CACHE_MIN_MB:-256}"
RUNNER_CACHE_SCRATCH_DAYS="${DISK_REAPER_RUNNER_CACHE_SCRATCH_DAYS:-7}"
RUNNER_CACHE_LOG_DAYS="${DISK_REAPER_RUNNER_CACHE_LOG_DAYS:-7}"
# The freshness window that turns "a listener exists" into "a job is running". 900 s: a checkout that
# has not been written for 15 minutes on an install with a live listener has no job in flight.
RUNNER_CACHE_JOB_WINDOW="${DISK_REAPER_RUNNER_CACHE_JOB_WINDOW_S:-900}"
# ── the size trigger and the per-pass cap (§SCHEDULING above) ──────────────────────────────────
# ⛔ A FIXED 40960 MB WAS AN UNATTAINABLE TRIGGER ON A 24 GB-FREE BOX (agent-infra#4460). The default
# reserve is now RELATIVE — `PCT` of the capacity of the filesystem the sinks live on, floored and
# CLAMPED BELOW THAT CAPACITY — so it is clearable BY CONSTRUCTION. Measured on pi-cell-3: `/` is
# 257844 MB total with 24064 MB free, so the old 40960 MB sat 16 GB above what the box holds, the
# trigger NEVER cleared, the 10-minute pass fired for ever, its 1800 s class timeout made it a
# permanent lock holder, and the hourly pass deferred every hour with "not running (benign)" — an
# enacting enforcer turned inert by its own threshold.
# ⛔ THE PERCENTAGE ALONE WAS NOT ENOUGH, AND THE OLD SENTENCE HERE WAS FALSE (P2 on #4377). It claimed
# "a fraction of capacity cannot exceed the space the box can have" — true of the fraction, FALSE of the
# `max(FLOOR, fraction)` the code actually returns: on any filesystem at or below FLOOR (a 4 GB tmpfs,
# a small overlay) the result was the floor, which is `>= total`, so free could never exceed it and the
# fast pass fired every tick for ever — the #4460 failure, relocated to a smaller mount. The clamp in
# `resolve_trigger_mb` is what makes the sentence true, and it is asserted by
# `scripts/disk-reaper-4460.test.sh` rather than trusted.
# ⛔ AN EMPTY MB DIAL MEANS "DERIVE" AND IS NOT THE SAME AS 0. `0` keeps its documented meaning
# (both class gates disabled, fast pass can never fire); empty resolves to the relative default at the
# point of use (`resolve_trigger_mb`), so an operator's explicit MB still wins outright.
RUNNER_CACHE_TRIGGER_FREE_MB="${DISK_REAPER_RUNNER_CACHE_TRIGGER_FREE_MB-}"
RUNNER_CACHE_TRIGGER_FREE_PCT="${DISK_REAPER_RUNNER_CACHE_TRIGGER_FREE_PCT:-8}"
RUNNER_CACHE_TRIGGER_FREE_FLOOR_MB="${DISK_REAPER_RUNNER_CACHE_TRIGGER_FREE_FLOOR_MB:-4096}"
# ⛔ ONE DIAL, THREE CONSUMERS — WITH ONE STATED EXCEPTION (P2 on #4377). `RUNNER_CACHE_TRIGGER_FREE_MB`
# decides whether the frequent pass RUNS, and an EXPLICIT value is forwarded verbatim to both class
# gates (install + shared), so the operator's unit file and the class can never disagree about what
# "40 GB" means. ⛔ AN EMPTY DIAL IS DERIVED PER SINK INSTEAD: `size_trigger_gate` resolves per target,
# and the delegate's two gates are resolved from the install globs and the shared root respectively (see
# `reap_runner_cache`), because ONE number taken from `$STATE_DIR` and applied to a different mount is
# two derivation bases wearing one dial's name. The only fan-out that remains is intra-sink-kind (one
# number for N install mounts), which is `reap-runner-cache.sh`'s own interface.
# ⛔ AND `0` IS THREE DECISIONS, NOT ONE: it can never fire the fast pass (free < 0 is impossible) AND
# it disables BOTH class pressure gates, so an operator who sets 0 to stop the 10-minute clock silently
# turns the HOURLY pass into an ungated warm-cache flusher. It stays legal (the suites pin it to keep
# fixtures host-independent), and `reap_runner_cache` NAMES it in the journal and the record every pass
# it is in force — see the comment there. Disabling the timer unit is how to stop only the clock.
# Resolved lazily in `reap_runner_cache` (an empty dial is derived there, once, from the box).
RUNNER_CACHE_INSTALL_TRIGGER_FREE_MB="$RUNNER_CACHE_TRIGGER_FREE_MB"
RUNNER_CACHE_SHARED_TRIGGER_FREE_MB="$RUNNER_CACHE_TRIGGER_FREE_MB"
RUNNER_CACHE_PASS_CAP_MB="${DISK_REAPER_RUNNER_CACHE_PASS_CAP_MB:-20480}"
SIZE_TRIGGER=0   # 1 = a `--size-trigger` pass (`--only runner-cache` + the free-space gate)
# ⛔ D1 (#4460): how long a tick WAITS for a live holder before it records a skip, and how many
# consecutive skips make that skip a FAILURE instead of a routine overlap. 120 s converts an ordinary
# short overlap into a real pass (the measured holder age was 735–773 s, so the threshold fix — not
# this wait — is what removes that case).
# ⛔ THE COUNT IS PER CADENCE, AND THAT IS NOT A REFINEMENT (P1 on #4377). The threshold means "the
# scheduled work did not happen for THREE HOURS", and the two units that take this lock tick at
# different rates: the hourly pass every 3600 s, the `--size-trigger` cache pass every 600 s
# (`eldato-disk-reaper-cache.timer`, `OnCalendar=*:0/10`). ONE tick count therefore meant THREE HOURS
# on one unit and THIRTY MINUTES on the other, and the cache unit was not merely early — it was WRONG:
# a single legitimate cache pass may run to `CLASS_TIMEOUT` (1800 s = 3 of its OWN ticks), so one slow
# working pass produced skips 1,2,3 and exited 8 with the unit RED while the pass was doing exactly
# what it exists for. That converts the routine overlap the old code called `benign` into a failure,
# which is the opposite of the distinction this file draws. So the counter is keyed per cadence (each
# unit counts only its own ticks, never the other's) and the DEFAULT count is the number of that
# cadence's ticks that span three hours: 3 hourly, 18 at 600 s. Both units then mean the same interval
# the comment and the exit-8 log line claim. `DISK_REAPER_SKIP_ALERT_AFTER` still overrides both.
SKIP_ALERT_AFTER_DIAL="${DISK_REAPER_SKIP_ALERT_AFTER:-}"
SKIP_ALERT_DEFAULT_HOURLY=3    # 3 x 3600 s = 3 h
SKIP_ALERT_DEFAULT_CACHE=18    # 18 x 600 s = 3 h
SKIP_ALERT_AFTER="${SKIP_ALERT_AFTER_DIAL:-$SKIP_ALERT_DEFAULT_HOURLY}"
# Which cadence THIS tick belongs to. An explicit `DISK_REAPER_CADENCE` wins (an operator running a
# hand-written timer says so); otherwise `--size-trigger` IS the cache cadence by construction — the
# cache unit's ExecStart is the only caller that passes it, and the hourly unit's does not.
SKIP_CADENCE="${DISK_REAPER_CADENCE:-hourly}"
CACHE_TICK_SECONDS=600
LOCK_WAIT_SECONDS="${DISK_REAPER_LOCK_WAIT_SECONDS:-120}"
CLASS_TIMEOUT="${DISK_REAPER_CLASS_TIMEOUT:-1800}"
DU_TIMEOUT="${DISK_REAPER_DU_TIMEOUT:-120}"
# One bound for the small non-delegate probes (git / ps). They are cheap; a hung mount is not.
GIT_TIMEOUT="${DISK_REAPER_GIT_TIMEOUT:-60}"
# One budget for the whole per-candidate sizing sweep (not per candidate): a pass over N checkouts
# must not be able to hold the lock for N x DU_TIMEOUT and age itself out of it.
DU_BUDGET="${DISK_REAPER_DU_BUDGET:-300}"
STALE_SECONDS="${DISK_REAPER_STALE_SECONDS:-7200}"
# ⛔ THE STALE THRESHOLD IS VALIDATED BEFORE ITS FIRST READER, not here — see the `--print-status` block
# below (a reader must never be the one place a seam is unvalidated), and the numeric-seam sweep after
# argv for every other value. Deliberately ONE check, one message.

DU_BIN="${DU_BIN:-du}"
DF_BIN="${DF_BIN:-df}"
PS_BIN="${PS_BIN:-/bin/ps}"

REPOS_ARG=""
REPOS=""
FREED_UV=0; FREED_VENV=0; FREED_WT=0
RAW_UV=0; RAW_VENV=0; RAW_WT=0
# 1 = `df` answered for that class. 0 = it could not, and NOTHING may then be reported as a measured 0.
DF_UV_OK=1; DF_VENV_OK=1; DF_WT_OK=1
WOULD_UV=0; WOULD_VENV=0; WOULD_WT=0
CAND_UV=0; CAND_VENV=0; CAND_WT=0
CLASSIFIED_VENV=0; PRESERVED_VENV=0
HAVE_WT_TALLY=0
HAVE_WT_CAND=0
DEFERRED_REMOVE_WT=0
HAVE_VENV_TALLY=0
HAVE_VENV_CAND=0
# 1 = every repo the venv class SCANNED answered its tally, so the summed counts are an answer for the
# CLASS. 0 = at least one repo did not, and the sum is only a lower bound (`?`, or the row count in a
# dry pass). Initialised here because the venv arm's fail-closed arms `return 3` BEFORE the loop — with
# `set -u`, an unset read there would abort the pass instead of recording the failure.
VENV_FULL_COVER=0
# ⛔ THE OTHER TWO CLASSES GET REAL SENTINELS TOO. `uv` and `duplicate-install` publish no tally of
# their own, and overloading the VERDICT for the purpose was wrong twice: `fail-closed` (the delegate
# RAN and could not measure) is not a measurement either, and an ARMED pass has no `DRY-RUN` rows to
# count for uv at all. So `HAVE_*_CAND` says "this pass MEASURED the count", set only where a
# measurement actually happened: uv's dry-run row scan, and dup's dry sweep or its owner's own
# `SUMMARY candidates=` (which the dup delegate prints in BOTH modes).
HAVE_UV_CAND=0
HAVE_DUP_CAND=0
VENV_TALLY_COVER=0/0
WT_TALLY_COVER=0/0
RC_UV=0; RC_VENV=0; RC_WT=0; RC_DUP=0
VERDICT_UV="not-run"; VERDICT_VENV="not-run"; VERDICT_WT="not-run"; VERDICT_DUP="not-run"
NOTE_UV=""; NOTE_VENV=""; NOTE_WT=""; NOTE_DUP=""
# ── class=duplicate-install (#2542): the second missing sink, measured at 11.3 GB on cell-1 ──────
# A whole class per sink is this file's existing idiom (see the three above): the record carries one
# key per class so an operator can answer "how much did THIS class free" without parsing a log. The
# record keys use `duplicate_install` (the class name is `duplicate-install`) because a `sed` key
# with a hyphen is a footgun for every reader that already does `s/^freed_mb_//p`.
FREED_DUP=0; RAW_DUP=0
DF_DUP_OK=1
WOULD_DUP=0; CAND_DUP=0
WANT_DUP=0
# ── class=runner-work (the CI runners' `_work` sink; record key `runner_work`) ───────────────────
# MEASURED (2026-10-28, cell c1 `vm-efa6cc8fdb974e61b5c054acf41d8846`, 8 cores, 12 runners): `/` at
# **98% used, 3.5 G free**, with **19 G** in `/opt/gh-runner-x64-{2,4,5,6,7,8}/_work` — checkout left
# by jobs that finished or were killed. A runner cleans its own `_work` only on a NORMAL job end, so a
# cancelled or OOM-killed job's tree stays for ever, and NO class matched it: not a cache (`uv`), not a
# lane env (`venv`), not a tracked checkout (`worktree`), not a duplicate install. The hand reap of that
# sink took the box 98% → 90% without disturbing a running job — that hand reap is the class's gate.
# The record keys use `runner_work` (the class name is `runner-work`) for the same reason
# `duplicate_install` does: a `sed` key with a hyphen is a footgun for every `s/^freed_mb_//p` reader.
FREED_RW=0; RAW_RW=0
DF_RW_OK=1
# ⛔ FILE-SCOPE, not a local: the under-reclaim sum and the alert live in `record_body()`, a DIFFERENT
# function from the one that learns this. 1 = the owner never answered its ledger, so the class's freed
# figure is not attributable to this class and must not be consumed as a 0 by either surface.
RW_FREED_UNATTRIB=0
WOULD_RW=0; CAND_RW=0
WANT_RW=0
# 1 = this pass MEASURED the candidate count (a lifted, fully-answered SUMMARY). 0 = it did not, and the
# record must say `?` rather than the initialised 0 — the sentinel every other class already carries.
HAVE_RW_CAND=0
# 1 = the owner took a census it could NOT MEASURE (every entry it reached under a matched root was
# unreadable, so it reported `census=abstained`). The count is then UNKNOWN — never the owner's 0 — and
# the class verdict says `abstained` instead of `ok`. Deliberately NOT a failure: an abstention exits 0
# on the owner side, and rc stays 0 here, because the alarm channel is the RECORD (`verdict_runner_work`
# + `candidates_runner_work=?`) and not the unit's colour — see the `ok=` contract at `record_body`.
RW_ABSTAINED=0
# 1 = the owner's census was PARTIAL: something WAS reached and something was not — the owner decides
# this on REACHED-NESS (`candidates + kept + retained + reaped + failed + gone > 0`), NOT on
# `candidates>0`. `partial` with `candidates=0` is therefore an ORDINARY HEALTHY shape (a fresh checkout
# was read and an unlistable root was not), and this line said `unmeasurable>0 AND candidates>0` until a
# review measured `roots=2 candidates=0 … unmeasurable=1 … census=partial` on exactly that fixture — the
# same `candidates=0` conflation the owner's own block records as a bug it removed. Distinct from
# `abstained` because the two need different words and the count is
# still usable: the candidate tally IS a measurement of what was seen (published as a LOWER BOUND), while
# the class verdict — the one field a reader keys on — must not be `ok`. Deliberately NOT a failure, for
# the same reason `abstained` is not: rc stays 0 and the RECORD carries the alarm.
RW_PARTIAL=0
# The owner's `unmeasurable=` tally: entries it KEPT because the bounded walk could not ANSWER (a
# permission error, a vanished mount, a watchdog 124, or a TOCTOU re-probe that could not answer).
# ⛔ THIS IS THE CLASS'S ONLY "COULD NOT DECIDE" OUTCOME AND IT NEEDED ITS OWN CHANNEL. The entry point
# lifted seven SUMMARY fields and dropped this one, so in the record a pass that read "nothing wrote here
# for an hour" (proof of death, reaped) and one that read "I could not read it at all" (kept, fail-closed)
# were the same number — `kept=`/`failed=` alone cannot tell a decision from an abstention, which is the
# distinction the whole class rests on. `?` until a fully-answered SUMMARY lifts a numeric value, the
# same sentinel `HAVE_RW_CAND` carries (an initialised 0 is never published as a measurement).
RW_UNMEAS='?'
# ⛔ TWO MORE TALLIES THE OWNER ANSWERS AND THE RECORD USED TO DROP (#3057 review, P2s). Same sentinel
# discipline as `RW_UNMEAS` and for the same reason: `?` until a lifted SUMMARY answers a numeric value,
# so an UNANSWERED tally is never published as the initialised 0.
#   `reaped=` — how many entries the owner REMOVED. Without it the record could not say what a cut-short
#               (CLASS_TIMEOUT) pass had deleted, and the arm that attributes an unexplained `df` delta
#               then asserted the class had removed NOTHING (the P1 the note arm now gates on
#               `HAVE_RW_REAPED`).
#   `gone=`   — entries/roots that VANISHED under the pass (a job finished and the runner cleaned its own
#               checkout). A FACT, not an abstention; the owner already feeds it into its census decision
#               and cases (s)/(t) exist to keep it out of `unmeasurable=` — but the record had no field for
#               it, so "the sink was empty" and "the whole population vanished while we looked" were the
#               same record (`candidates_runner_work=0 verdict_runner_work=ok`).
REAPED_RW='?'; HAVE_RW_REAPED=0
GONE_RW='?';   HAVE_RW_GONE=0
RC_RW=0
VERDICT_RW="not-run"
NOTE_RW=""
# ── class=runner-cache (#4168; record key `runner_cache`) ──────────────────────────────────────
# The record keys use `runner_cache` (the class name is `runner-cache`) for the same reason
# `runner_work`/`duplicate_install` do: a `sed` key with a hyphen is a footgun for every reader that
# already does `s/^freed_mb_//p`.
# ⛔ ITS OWN SENTINELS, NOT THE runner-work ONES. This class publishes a DIFFERENT ledger (a cache is
# reaped whole; a `_work` entry is age-gated), and `skipped_live` is a state no other class has — the
# number that matters most here is "how many paths did we NOT prune". Its arms are enumerated once,
# at `record_body` below; ⛔ since #4216 a live install whose cache WAS pruned is NOT counted here, so
# "not touched because a job was running" has not been what this counter means since then.
FREED_RC=0; RAW_RC=0
DF_RC_OK=1
WOULD_RC=0; CAND_RC=0
WANT_RC=0
HAVE_RC_CAND=0
REAPED_RC='?';      HAVE_RC_REAPED=0
SKIPPED_LIVE_RC='?'; HAVE_RC_SKIPPED=0
RC_UNMEAS='?'      # the owner's `unmeasurable=` (a candidate it could not measure) — `?` when unanswered
RC_CACHE_MB='?'    # the total bytes held by the class's caches at reading time (a REPORT, never a reclaim)
RC_CAPPED='?'      # 1 = the pass stopped at the per-pass cap (the next tick continues)
RC_RC=0
VERDICT_RC="not-run"
NOTE_RC=""
# ── class=git-pack (#4451; record key `git_pack`) ─────────────────────────────────────────────
# The record keys use `git_pack` (the class name is `git-pack`) for the same reason
# `runner_work`/`runner_cache`/`duplicate_install` do: a `sed` key with a hyphen is a footgun for every
# reader that already does `s/^freed_mb_//p`.
# ⛔ ITS LEDGER IS ITS OWN. This class performs TWO different actions on ONE object store (`tmp_removed`
# scratch files, `repacked` whole stores), and the entry point is where "what did it actually DO" must
# be answerable — so both counters are lifted from the owner's SUMMARY instead of being inferred, and
# `kept`/`deferred`/`failed` ride beside them.
# ⛔ AND THE `df` DELTA IS ONLY THIS CLASS'S WHEN IT DID SOMETHING. Every one of its no-work arms exits
# 0 having removed nothing, and a pass that credits a foreign reclaim to a class that acted on nothing
# is the #2157 misreport — so `FREED_GP` is attributed only when `tmp_removed + repacked > 0`.
FREED_GP=0; RAW_GP=0
DF_GP_OK=1
# ⛔ THIS CLASS PUBLISHES NO MB ESTIMATE, IN EITHER MODE, AND THAT IS A DECISION RATHER THAN AN OMISSION.
# A `du -sk` of a 58 GB / 22,147-pack directory per pass IS the load problem the class exists to remove,
# and there is no honest way to estimate a repack's reclaim without one. So the dry-run figure is the
# CANDIDATE COUNT (`candidates_git_pack=`) and this field says `n/a` — a `0` here would read as "it
# would free nothing", which is the misreading a sentinel prevents.
WOULD_GP="n/a"; CAND_GP=0
WANT_GP=0
HAVE_GP_CAND=0
TMP_REMOVED_GP='?'; HAVE_GP_TMP=0
REPACKED_GP='?';     HAVE_GP_REPACKED=0
GP_KEPT='?';         GP_DEFERRED='?';  GP_FAILED='?'
RC_GP=0
VERDICT_GP="not-run"
NOTE_GP=""
# ── class=docker (#4165; record key `docker`) ───────────────────────────────────────────────────
# MEASURED (2026-12-11, five cells): 27.4 GB of `LINKS=0` named `buildx_buildkit_builder-<uuid>_state`
# volumes on pi-cell-5 alone, 152 volumes and 235 running containers fleet-wide, 3.4 GB of unused
# images on pi-cell-4 — and `docker volume prune -f` reclaimed **0 B** of the named ones, because
# Docker 23 made that verb ANONYMOUS-only. The class did not exist: `verdict_uv/venv/worktree/
# duplicate_install/runner_work/runner_cache` appeared in every record and there was NOTHING for
# docker, so a reader could not tell "docker is fine" from "docker is not measured".
# ⛔ THE POLICY IS NOT HERE. `scripts/reap-docker.sh` is the ONLY delete rule (four strictly scoped
# arms, disjoint from `lane-container-reap.sh`'s per-lane population); this arm measures, delegates
# and accounts, exactly as it does for the other seven. Its own suite pins that it contains no `rm`.
# ⛔ THIS ARM DOES NOT RE-DECLARE THE CLASS'S DIALS (REAP_DOCKER_*_AGE_SECONDS, …_HOURS, …_TIMEOUT).
# They are `env`-inherited by the delegate, and ONE declaration is what `heartbeat-progress-edges.ts`
# registers — a second copy here would be a second bound that drifts from the one in the unit file.
FREED_DOCKER=0; RAW_DOCKER=0
DF_DOCKER_OK=1
WOULD_DOCKER=0; CAND_DOCKER=0
WANT_DOCKER=0
HAVE_DOCKER_CAND=0
REAPED_DOCKER='?';   HAVE_DOCKER_REAPED=0
DOCKER_UNMEAS='?'    # the owner's `unmeasurable=` — `?` until a lifted SUMMARY answers it
DOCKER_CENSUS=""     # the owner's `census=` — read to pick the class VERDICT, never printed raw
DOCKER_ROOT_MEASURED=""  # the path THIS pass measured `df` against (the owner reports its own)
RC_DOCKER=0
VERDICT_DOCKER="not-run"
NOTE_DOCKER=""
# ── class=logs (#4361) — the cell's own journal/syslog sinks ─────────────────────────────────────
# MEASURED 2026-12-19 on pi-cell-4 (0 bytes free on `/`): /var/log/syslog 12.6G and /var/log/journal
# 4.1G; truncating syslog and `journalctl --vacuum-size=200M` reclaimed ~17G and unblocked the box, but
# NO class owned these sinks. `scripts/reap-system-logs.sh` is the owner; this arm delegates and accounts.
FREED_LOGS=0; RAW_LOGS=0
DF_LOGS_OK=1
WOULD_LOGS=0; CAND_LOGS=0
WANT_LOGS=0
HAVE_LOGS_CAND=0
REAPED_LOGS='?'; HAVE_LOGS_REAPED=0
LOGS_UNMEAS='?'
LOGS_CENSUS=""
RC_LOGS=0
VERDICT_LOGS="not-run"
NOTE_LOGS=""

WANT_TS=0; RC_TS=0; VERDICT_TS=not-run; NOTE_TS=""
DF_TS_OK=1; FREED_TS=0; WOULD_TS=0
HAVE_TS_CAND=0; CAND_TS=0; REAPED_TS='?'; KEPT_TS='?'; FAILED_TS='?'; TS_UNMEAS='?'
# The worktree class's SECOND arm (abandoned scratch worktrees). It reports into the worktree class's
# own keys — it is the same sink — and these are its accumulators.
AW_FREED=0; AW_RAW=0; AW_MEASURED=1; AW_OUT=""; AW_NOTE=""
# The worktree class's THIRD arm (LANDED trees inside a repo's own `.worktrees`, #4194). Same sink, same
# keys, its own accumulators — and its own counter, because the class-level "nothing removed ⇒ the df
# delta is not ours" rule has to see THIS arm's removals too or a pass that reaped only landed trees
# would report its own reclaim as another process's work.
LW_FREED=0; LW_RAW=0; LW_MEASURED=1; LW_OUT=""; LW_NOTE=""; LW_REAPED=0; LW_SETUP_FAIL=0
# Repos whose PR-state gate could not be verified, and the reason, as `<repo>[<reason>]` — one entry
# each. A SKIPPED repo is not a failed CLASS: its own checkouts are untouched (fail closed) while the
# other repos in the same class are still reclaimed. Reported per repo so a single unverifiable repo
# cannot hide what the pass did do, and cannot disable the repos it could not reach (#2443).
SKIPPED_WT=""; SKIPPED_WT_N=0
# Set when a class could not be set up AT ALL (delegate absent, no repo to scan). That is one of the
# things exit 3 means; a delegate that RAN and DEFERRED is 6, and one that ran and failed closed is
# also 3 but with a per-class verdict, not `misconfigured`. Keeping the two apart is the whole point
# of #2036 — see the exit-code table above.
MISCONFIG=""

log_line() { printf '%s\n' "$*"; }
log() { printf '%s\n' "$*" >>"$LOG" 2>/dev/null || true; }
die() { printf '%s: %s\n' "$SCRIPT_NAME" "$*" >&2; exit 2; }

# seam_too_large <value> — true when a (already all-digits) seam is too large for `[ ... ]` to compare.
# ⛔ "ALL DIGITS" IS NOT A VALIDATED SEAM (#2173 review; the same residual #2158 closed in
# reap-lane-venvs.sh). `[ -lt ]`/`[ -gt ]` parse with strtoimax, so a value above intmax_t makes the
# COMPARISON ITSELF error; with `set -u` and no `-e` the `if` then takes the ELSE arm. Measured:
#   age=999999; S=99999999999999999999
#   bash: [: 99999999999999999999: integer expression expected  ->  NOT-STALE
# So a digit-only out-of-range DISK_REAPER_STALE_SECONDS reported an arbitrarily old record as
# `status=ok` and --print-status exited 0 — and every reader that gates on that rc went green:
# cloud-cell-supervisor.sh `status` prints its healthy line, install-disk-reaper-timer.sh --status
# allow-lists 0/5/6 and certifies CELL READY, fleet-health reports no alarm. The digited-only check is
# therefore bounded by MAGNITUDE too.
# Leading zeros are harmless to `[` (base 10), so they are stripped before the length test rather than
# refused. Nine significant digits is ~31 years of seconds (and 999,999,999 days or MB): no real seam
# can exceed it, and anything above it cannot be compared at all.
seam_too_large() {
    local _n="${1#"${1%%[!0]*}"}"
    [ -n "$_n" ] || _n=0
    [ "${#_n}" -gt 9 ]
}


usage() {
    # ⛔ `$0` IS NOT THIS SCRIPT under a piped start. The macOS agent runs the pass as
    # `/bin/bash -s -- …` (pi-reap-worktrees-launchd.py execs exactly that argv), so `$0` is the bash
    # BINARY's path and `${BASH_SOURCE[0]}` is empty: awk on `$0` would print a shell's header, not this
    # one. Fall back to a synopsis that names the real doc.
    if [ -r "${BASH_SOURCE[0]:-}" ]; then
        awk 'NR==1{next} /^set -uo pipefail$/{exit} {sub(/^# ?/,""); print}' "${BASH_SOURCE[0]}"
    else
        printf '%s\n' "usage: $SCRIPT_NAME [--dry-run|--apply] [--repo PATH]... [--only uv,venv,worktree]"
        printf '%s\n' "                        [--aged-days N] [--min-age S] [--print-status] [--help]"
        printf '%s\n' "       full documentation: docs/ops/disk-reaper.md (this start has no script path to read the header from)"
    fi
    exit 0
}

# ── argv ─────────────────────────────────────────────────────────────────────────────────────────
while [ $# -gt 0 ]; do
    case "$1" in
        --dry-run)  DRY_RUN=1; shift ;;
        --apply)    DRY_RUN=0; shift ;;
        --repo)     [ $# -ge 2 ] || die "--repo needs a path"; REPOS_ARG="${REPOS_ARG}${REPOS_ARG:+
}$2"; shift 2 ;;
        --only)     [ $# -ge 2 ] || die "--only needs a list"; ONLY="$2"; ONLY_GIVEN=1; shift 2 ;;
        --aged-days)
            [ $# -ge 2 ] || die "--aged-days needs a number"
            case "$2" in ''|*[!0-9]*) die "--aged-days must be a number (got '$2')" ;; esac
            WT_AGED_DAYS="$2"; shift 2 ;;
        --min-age)
            [ $# -ge 2 ] || die "--min-age needs a number"
            case "$2" in ''|*[!0-9]*) die "--min-age must be a number (got '$2')" ;; esac
            VENV_MIN_AGE="$2"; shift 2 ;;
        --print-status) PRINT_STATUS=1; shift ;;
        --size-trigger) SIZE_TRIGGER=1; shift ;;
        --help|-h)  usage ;;
        *) die "unknown argument: $1 (see --help)" ;;
    esac
done

# A class list that names nothing would run nothing and report a healthy box (a false PASS): a typo
# silently drops a sink, and an empty list means "reap nothing, forever" while the timer says ok.
# ⛔ VALIDATE UNCONDITIONALLY. The guard used to be `if [ -n "$ONLY" ]`, so `--only ""` skipped it
# entirely: ZERO classes ran and the pass exited 0 with `ok=1 classes=`. (Only the ARGV form can be
# empty: `ONLY="${DISK_REAPER_ONLY:-uv,venv,worktree,duplicate-install,runner-work,runner-cache,git-pack,docker,logs,tmp-scratch}"` substitutes the default for an empty env value.)
# ⛔ `git-pack` and `docker` ARE APPENDED AT THE END ON PURPOSE (#4451, #4165). They are the newest
# classes: `uv` and the worktree arms free the most on a full box, and a failing delegate must never be
# the reason they did not run. Appending also keeps the `only=uv,venv,worktree` PREFIX that
# `disk-reaper.test.sh` T36 pins byte-for-byte.
if [ -z "$ONLY" ]; then die "--only was given an empty list (valid: uv, venv, worktree, duplicate-install, runner-work, runner-cache, git-pack, docker, logs, tmp-scratch)"; fi
ONLY_CLASSES=""
for c in $(printf '%s' "$ONLY" | tr ',' ' '); do
    case "$c" in
        logs|system-logs) c=logs ;;
        uv|venv|worktree|duplicate-install|runner-work|runner-cache|git-pack|docker|tmp-scratch) ;;
        *) die "unknown --only class '$c' (valid: uv, venv, worktree, duplicate-install, runner-work, runner-cache, git-pack, docker, logs, tmp-scratch)" ;;
    esac
    ONLY_CLASSES="${ONLY_CLASSES}${ONLY_CLASSES:+,}$c"
done
[ -n "$ONLY_CLASSES" ] || die "--only was given an empty list (valid: uv, venv, worktree, duplicate-install, runner-work, runner-cache, git-pack, docker, logs, tmp-scratch)"
ONLY="$ONLY_CLASSES"
# ⛔ THE SIZE-TRIGGERED PASS IS THE `runner-cache` CLASS AND NOTHING ELSE. Forcing the list here (rather
# than documenting "pass --only too") means a unit that got the arguments wrong cannot turn a frequent
# pass into a 144-times-a-day venv/worktree sweep — the classes whose gates are about AGE, not space.
if [ "$SIZE_TRIGGER" = 1 ]; then ONLY="runner-cache"; fi
# ⛔ THE CADENCE IS RESOLVED HERE, AFTER ARGV, BECAUSE `--size-trigger` IS WHAT DECIDES IT (D1/#4460,
# P1 on #4377). Before the fix the counter was ONE file shared by both units, so the 10-minute cache
# tick incremented the streak the hourly unit reads: `SKIP_ALERT_AFTER=3` meant 30 minutes on the cache
# unit while the log asserted "the SCHEDULED PASS HAS NOT RUN" for three hours — a false statement
# printed as evidence — and one slow cache pass (bounded by CLASS_TIMEOUT, 3 of its own ticks) reddened
# a unit that was doing work. Keying the streak per cadence makes each unit count only its own ticks,
# and the per-cadence default count makes the threshold the same THREE HOURS on both. A per-cadence
# counter changes nothing about WHICH REMOVALS ARE PERMITTED: it only decides when a run of skips is
# reported as a failure, so the reaping predicate is untouched.
case "$SKIP_CADENCE" in
    hourly|cache) ;;
    *)
        printf '%s: ⛔ FAIL-CLOSED at startup — DISK_REAPER_CADENCE=%s is not a cadence this pass knows (hourly|cache); it keys the skip-streak file, so an unknown value would silently start a THIRD counter that nothing reads.\n' \
            "$SCRIPT_NAME" "'$SKIP_CADENCE'" >&2
        exit 3 ;;
esac
if [ "$SKIP_CADENCE" = hourly ] && [ "$SIZE_TRIGGER" = 1 ]; then
    SKIP_CADENCE=cache
fi
case "$SKIP_CADENCE" in
    cache) [ -n "$SKIP_ALERT_AFTER_DIAL" ] || SKIP_ALERT_AFTER=$SKIP_ALERT_DEFAULT_CACHE ;;
esac
# FAIL-CLOSED ON A ZERO THRESHOLD: 0 would make `_streak >= 0` true on the FIRST skip and exit 8 on a
# box that is merely busy, which is the false alarm this fix exists to remove, arriving by another door.
case "$SKIP_ALERT_AFTER" in
    ''|*[!0-9]*)
        printf '%s: ⛔ FAIL-CLOSED at startup — DISK_REAPER_SKIP_ALERT_AFTER must be a whole number of consecutive skips (got %s).\n' \
            "$SCRIPT_NAME" "'$SKIP_ALERT_AFTER'" >&2
        exit 3 ;;
esac
if [ "$SKIP_ALERT_AFTER" -lt 1 ]; then
    printf '%s: ⛔ FAIL-CLOSED at startup — DISK_REAPER_SKIP_ALERT_AFTER=0 would satisfy `_streak >= 0` on the FIRST skip and redden a box that is merely busy; one overlap is not a sustained failure. Use at least 1.\n' \
        "$SCRIPT_NAME" >&2
    exit 3
fi
# A class the operator did not select did not run: its reclaim is NOT a measured zero, and the record
# must not present it as one (the supervisor renders these per-class values verbatim).
WANT_UV=0; WANT_VENV=0; WANT_WT=0

# ── status record ────────────────────────────────────────────────────────────────────────────────
# One key per line, so the supervisor can read it with `sed -n 's/^k=//p'` and no jq. Written to a
# temp file and renamed: a reader never sees a half-written record (the supervisor prints this while
# a timer may be running).
status_field() { [ -f "$STATUS" ] || return 0; sed -n "s/^$1=//p" "$STATUS" | head -1; }

# _tally_num <have_tally> <value> — a count, or `?` when the class ran but produced NO tally.
# ⛔ `${sum_classified:-?}` CANNOT SAY THIS: the counters are initialised to 0, so the `:-` never fires
# and an unanswerable pass is recorded as a measured zero — the exact false PASS the tally exists to
# remove, one layer up. `?` is the class line's vocabulary for it; the record says `not-run` when the
# class was not selected at all (see `_tally_rec`).
_tally_num() { [ "${1:-0}" = 1 ] && printf '%s' "$2" || printf '?'; }

# _tally_rec <want> <have_tally> <value> — the pass-record form: `not-run` (class not selected),
# `?` (selected, no tally) or the value. One vocabulary per surface, and never an invented 0.
_tally_rec() {
    [ "${1:-0}" = 1 ] || { printf 'not-run'; return 0; }
    [ "${2:-0}" = 1 ] || { printf '?'; return 0; }
    [ -n "$3" ] && printf '%s' "$3" || printf '?'
}

# _class_rec <verdict> <want> <have> <value> — the pass-record form for a class that publishes no
# TALLY of its own (`uv`, `duplicate-install`). Four states, and the ORDER is the whole point:
#
#     misconfigured -> `?`         (selected, could not be SET UP: NOTHING was measured)
#     not-run      -> `not-run`    (the class was not selected: nothing to measure)
#     want != 1    -> `not-run`    (deselected by a setup-failure arm that also resets WANT_*)
#     have != 1    -> `?`          (selected, but THIS PASS measured no count: a refusal, or an armed
#                                   pass with no tally to lift — a `0` here is an INVENTED zero)
#     otherwise    -> the value, or `?` if it is empty
#
# ⛔ `misconfigured` is tested FIRST because those arms also reset `WANT_*` to 0, and asking `want`
# first would report `not-run` for a class that WAS selected and failed to run — erasing the
# distinction #2036 exists to keep.
# ⛔ `have` is NOT redundant with the verdict: `fail-closed` means the delegate RAN and could not do the
# work, which is also not a measurement, and an armed uv pass has no rows to count at all. Overloading
# the verdict for this (the first cut of this fix) left `candidates_uv=0` beside `verdict_uv=fail-closed`,
# and recorded `0` on every armed pass — the same invented zero, one state over.
# ⛔ A class that DOES publish a tally keeps `_tally_rec`: that is the stronger evidence, and a second
# definition of "measured" is how the two surfaces drift apart again.
_class_rec() {
    case "${1:-not-run}" in
        misconfigured) printf '?'; return 0 ;;
        not-run)       printf 'not-run'; return 0 ;;
    esac
    [ "${2:-0}" = 1 ] || { printf 'not-run'; return 0; }
    [ "${3:-0}" = 1 ] || { printf '?'; return 0; }
    [ -n "$4" ] && printf '%s' "$4" || printf '?'
}

# kv_field <line> <key> — one `k=v` token out of a delegate's machine-readable line.
# The delegate's `SUMMARY` is the ONLY tally a pass produces; the entry point lifts it instead of
# re-deriving it, because a second implementation of "how many were preserved" is a second answer.
kv_field() {
    printf '%s\n' "$1" | tr ' ' '\n' | sed -n "s/^$2=//p" | head -1
}

# _dclass <verdict> -> `B` (an ordinary reading of a pass, or an abstention) | `A` (the ALARM class).
# ⛔ The BENIGN side is an ALLOW-LIST, so a verdict the reaper gains later and this reader was never
# taught classifies as an ALARM and is PRINTED. An unrecognised spelling must never become silence —
# that is the whole fail-loud property the `⛔ worktree-delegate=` line depends on (#3058 review, P1).
_dclass() {
    case "${1:-}" in
        ''|ok|'?'|not-run|dry-run|reclaimed|idle|mixed-benign) printf 'B' ;;
        *) printf 'A' ;;
    esac
}

print_status() {
    local epoch mode ok rc freed iso age status
    if [ ! -f "$STATUS" ]; then
        log_line "status=never"
        log_line "detail=no pass has been recorded at $STATUS"
        return 3
    fi
    epoch="$(status_field epoch)"; mode="$(status_field mode)"; ok="$(status_field ok)"
    rc="$(status_field rc)"; freed="$(status_field freed_mb)"
    iso="$(status_field iso)"
    # ⛔ AN UNUSABLE EPOCH IS STALE, NOT OK. `age=-1` failed `[ "$age" -ge 0 ]` and fell through to
    # `status=ok`, so a record with no readable timestamp read healthy — while fleet-health called the
    # same record an alarm. One record, one verdict: cannot-age is cannot-prove-liveness.
    # ⛔ AND AGE IS DECIDED FIRST, BEFORE `ok`. Computed only inside the ok=1 branch, an ok=0 record three
    # weeks old was reported `failed` with its old rc — and the readiness gate that allow-lists rc 5/6
    # then passed it, so a box certified CELL READY with no completed pass for weeks. fleet-health
    # already computes staleness first and calls the same bytes STALE; the two readers must agree.
    case "$epoch" in ''|*[!0-9]*) age=-1 ;; *) age=$(( $(date +%s) - epoch )) ;; esac
    if [ "$age" -lt 0 ] || [ "$age" -gt "$STALE_SECONDS" ]; then
        status=stale
    elif [ "$ok" = "1" ]; then
        status=ok
    else
        status=failed
    fi
    log_line "status=$status"
    log_line "epoch=$epoch"
    log_line "iso=$iso"
    log_line "age_seconds=$age"
    log_line "mode=$mode"
    log_line "watchdog=$(status_field watchdog)"
    log_line "rc=$rc"
    log_line "freed_mb=$freed"
    log_line "freed_mb_uv=$(status_field freed_mb_uv)"
    log_line "freed_mb_venv=$(status_field freed_mb_venv)"
    log_line "freed_mb_worktree=$(status_field freed_mb_worktree)"
    log_line "freed_mb_duplicate_install=$(status_field freed_mb_duplicate_install)"
    log_line "freed_mb_runner_work=$(status_field freed_mb_runner_work)"
    log_line "freed_mb_runner_cache=$(status_field freed_mb_runner_cache)"
    log_line "freed_mb_docker=$(status_field freed_mb_docker)"
    log_line "freed_mb_unmeasured=$(status_field freed_mb_unmeasured)"
    log_line "would_free_mb_uv=$(status_field would_free_mb_uv)"
    log_line "would_free_mb_venv=$(status_field would_free_mb_venv)"
    log_line "would_free_mb_worktree=$(status_field would_free_mb_worktree)"
    log_line "would_free_mb_duplicate_install=$(status_field would_free_mb_duplicate_install)"
    log_line "would_free_mb_runner_work=$(status_field would_free_mb_runner_work)"
    log_line "would_free_mb_runner_cache=$(status_field would_free_mb_runner_cache)"
    log_line "would_free_mb_docker=$(status_field would_free_mb_docker)"
    log_line "candidates_uv=$(status_field candidates_uv)"
    log_line "candidates_venv=$(status_field candidates_venv)"
    log_line "candidates_worktree=$(status_field candidates_worktree)"
    log_line "classified_venv=$(status_field classified_venv)"
    log_line "preserved_venv=$(status_field preserved_venv)"
    log_line "classified_worktree=$(status_field classified_worktree)"
    log_line "preserved_worktree=$(status_field preserved_worktree)"
    log_line "preserved_reasons_worktree=$(status_field preserved_reasons_worktree)"
    log_line "main_proof=$(status_field main_proof)"
    log_line "pr_merged=$(status_field pr_merged)"
    log_line "candidates_duplicate_install=$(status_field candidates_duplicate_install)"
    log_line "candidates_runner_work=$(status_field candidates_runner_work)"
    log_line "candidates_runner_cache=$(status_field candidates_runner_cache)"
    log_line "candidates_docker=$(status_field candidates_docker)"
    log_line "reaped_docker=$(status_field reaped_docker)"
    log_line "unmeasurable_docker=$(status_field unmeasurable_docker)"
    log_line "note_docker=$(status_field note_docker)"
    log_line "reaped_runner_cache=$(status_field reaped_runner_cache)"
    log_line "skipped_live_runner_cache=$(status_field skipped_live_runner_cache)"
    log_line "unmeasurable_runner_cache=$(status_field unmeasurable_runner_cache)"
    log_line "cache_mb_runner_cache=$(status_field cache_mb_runner_cache)"
    log_line "capped_runner_cache=$(status_field capped_runner_cache)"
    log_line "note_runner_cache=$(status_field note_runner_cache)"
    log_line "cand_runner_work=$(status_field cand_runner_work)"
    log_line "note_runner_work=$(status_field note_runner_work)"
    # ⛔ A FIELD THE READER DOES NOT PRINT DOES NOT EXIST (the rule this block already carries for
    # `skipped_worktree=`): `unmeasurable_runner_work=` is written every pass, so it must be readable
    # without opening the record file — it is the only surface that distinguishes "nothing was written
    # for an hour" (reaped) from "the walk could not answer" (kept).
    log_line "unmeasurable_runner_work=$(status_field unmeasurable_runner_work)"
    # … and its two siblings, on the same rule (#3057 review, P2s): a field written every pass and printed
    # by nobody does not exist. `reaped_runner_work=?` is the only way a reader can see that a cut-short
    # armed pass did not answer what it deleted, and `gone_runner_work=` is the only surface that separates
    # an empty sink from a population that vanished under the pass.
    log_line "reaped_runner_work=$(status_field reaped_runner_work)"
    log_line "gone_runner_work=$(status_field gone_runner_work)"
    log_line "verdict_uv=$(status_field verdict_uv)"
    log_line "verdict_venv=$(status_field verdict_venv)"
    log_line "verdict_worktree=$(status_field verdict_worktree)"
    # ⛔ AND THE DELEGATE'S OWN VERDICT (#3041), on the same rule: `verdict_worktree=` above is the
    # EXIT-CODE reading, and an ineffective reap exits 0 by design — so a reader that saw only that
    # field reported `worktree=ok` for a pass that reclaimed nothing on a full box. Written every pass,
    # so it must be printable, or it does not exist (the rule two paragraphs down).
    log_line "delegate_verdict_worktree=$(status_field delegate_verdict_worktree)"
    log_line "verdict_runner_work=$(status_field verdict_runner_work)"
    log_line "verdict_runner_cache=$(status_field verdict_runner_cache)"
    # ⛔ WRITTEN EVERY PASS ⇒ PRINTABLE HERE (the rule this block already states for
    # `unmeasurable_runner_work`). `verdict_git_pack` and `verdict_docker` are what
    # `cloud-cell-supervisor.sh` and `fleet-health.py` read to put class status on an operator's
    # screen; with no line here a field would be parsed from a verb that never emitted it — the exact
    # false PASS #3057 found for `verdict_duplicate_install`.
    log_line "verdict_git_pack=$(status_field verdict_git_pack)"
    log_line "freed_mb_git_pack=$(status_field freed_mb_git_pack)"
    log_line "would_free_mb_git_pack=$(status_field would_free_mb_git_pack)"
    log_line "candidates_git_pack=$(status_field candidates_git_pack)"
    log_line "tmp_removed_git_pack=$(status_field tmp_removed_git_pack)"
    log_line "repacked_git_pack=$(status_field repacked_git_pack)"
    log_line "kept_git_pack=$(status_field kept_git_pack)"
    log_line "deferred_git_pack=$(status_field deferred_git_pack)"
    log_line "failed_git_pack=$(status_field failed_git_pack)"
    log_line "note_git_pack=$(status_field note_git_pack)"
    for key in verdict freed_mb would_free_mb candidates reaped kept failed unmeasurable note; do
        log_line "${key}_tmp_scratch=$(status_field "${key}_tmp_scratch")"
    done
    log_line "verdict_logs=$(status_field verdict_logs)"
    log_line "freed_mb_logs=$(status_field freed_mb_logs)"
    log_line "would_free_mb_logs=$(status_field would_free_mb_logs)"
    log_line "candidates_logs=$(status_field candidates_logs)"
    log_line "reaped_logs=$(status_field reaped_logs)"
    log_line "unmeasurable_logs=$(status_field unmeasurable_logs)"
    log_line "note_logs=$(status_field note_logs)"
    log_line "verdict_docker=$(status_field verdict_docker)"
    # ⛔ AND `verdict_duplicate_install=` ON THE SAME RULE — it was the ONE field of the five the rule
    # above is written for that the reader still could not print (#3057 review, P1). `record_body` has
    # written it every pass since the class landed, `cloud-cell-supervisor.sh` parses it out of THIS
    # verb's output, and nothing emitted it — so `_dr_dup` was permanently empty and both operator-facing
    # trouble arms (`⏸ DEFERRED` and `⛔ NOT HEALTHY`) rendered a literal `duplicate-install=?`. `?` is
    # this record's own token for "could not measure", so the line asserted a state the record
    # contradicts: the record holds `deferred` / `fail-closed` / `removal-failed` on every such pass.
    # The healthy arm's `_dr_cls_note duplicate-install` could never fire either, for the same reason.
    # ⛔ THE REASON IT SURVIVED REVIEW IS THE TEST, not the code: `cloud-cell-supervisor.test.sh`
    # HAND-WRITES `verdict_runner_work=` into its status fixture (:3329, :3343), so the supervisor's
    # parse was asserted only against an input the PRODUCER never emitted — a false PASS. The suite this
    # line is guarded by now asserts the producer RENDERS it (that suite's `case_g`), so the fixture and
    # the producer can no longer disagree in silence.
    log_line "verdict_duplicate_install=$(status_field verdict_duplicate_install)"
    # ⛔ A FIELD THE READER DOES NOT PRINT DOES NOT EXIST. `skipped_worktree=` is the whole point of
    # #2443 (WHICH repo was skipped and WHY); leaving it out of `--print-status` would repeat the
    # `classes=`/`repos=` defect this block already documents — written every pass, read by nobody.
    log_line "skipped_worktree=$(status_field skipped_worktree)"
    # `classes=` and `repos=` were WRITTEN every pass and read by nobody, so "which sinks and which
    # checkouts did the last pass actually cover" — the first question after a bring-up changes
    # DISK_REAPER_REPOS — had no answer on any surface. The record is this feature's verdict channel,
    # so everything in it must be reachable from the reader.
    log_line "classes=$(status_field classes)"
    log_line "repos=$(status_field repos)"
    log_line "detail=$(status_field detail)"
    # Exit vocabulary matches the pass: 0 ok, 3 failed/stale/never. A `[ ... ]` here would return 1,
    # which no caller's case arm handles and which reads as "usage error" to a human.
    case "$status" in ok) return 0 ;; *) return 3 ;; esac
}

# ⛔ STALE_SECONDS IS VALIDATED *BEFORE* --print-status, because that is a READER of it. Validated with
# the other seams further down (after the early exit), a non-numeric value made `[ "$age" -gt "$30m" ]`
# error and — no `set -e` — the ELSE arm set status=ok, so --print-status answered 0 for a 56-year-old
# record while cloud-cell-supervisor gates its ⛔ line on that rc. A reader must never be the one place
# a seam is unvalidated.
case "$STALE_SECONDS" in
    ''|*[!0-9]*)
        printf '%s: ⛔ FAIL-CLOSED at startup — DISK_REAPER_STALE_SECONDS must be a whole number (got %s).\n' \
            "$SCRIPT_NAME" "'$STALE_SECONDS'" >&2
        exit 3 ;;
esac
# … and BOUNDED, not merely digit-only: a value above intmax_t makes `[ "$age" -gt "$STALE_SECONDS" ]`
# error and the ELSE arm answer `status=ok` (see seam_too_large). The reader must not be the one place
# this is unchecked, so the bound is applied HERE, beside the digits check above.
if seam_too_large "$STALE_SECONDS"; then
    printf '%s: ⛔ FAIL-CLOSED at startup — DISK_REAPER_STALE_SECONDS=%s is out of range: at most 9 digits (~31 years) can be compared, and a bound the shell cannot compare is not a bound.\n' \
        "$SCRIPT_NAME" "'$STALE_SECONDS'" >&2
    exit 3
fi

if [ "${PRINT_STATUS:-0}" = "1" ]; then
    print_status
    exit $?
fi

# ── config validation — AFTER argv, so a valid flag can override a stale env ────────────────────
# ⛔ THIS RUNS AFTER ARGV AND AFTER --print-status, on purpose. Validated where the value was first
# read, it also blocked invocations that never use it: `DISK_REAPER_VENV_MIN_AGE=30m … --print-status`
# refused to print the record, and `… --min-age 1800` refused a VALID argv. A unit file is the most
# likely place the typo lands, so the check is still a refusal (exit 3, misconfigured — a startup
# condition, not a usage error) when a bad env is actually going to be USED.
case "$VENV_MIN_AGE" in
    ''|*[!0-9]*)
        printf '%s: ⛔ FAIL-CLOSED at startup — DISK_REAPER_VENV_MIN_AGE must be a whole number of seconds (got %s).\n' "$SCRIPT_NAME" "'$VENV_MIN_AGE'" >&2
        printf '%s: refusing rather than running on a different age floor than the one written in the unit; pass --min-age to override\n' "$SCRIPT_NAME" >&2
        exit 3 ;;
esac
if seam_too_large "$VENV_MIN_AGE"; then
    printf '%s: ⛔ FAIL-CLOSED at startup — DISK_REAPER_VENV_MIN_AGE=%s is out of range: at most 9 digits (~31 years) can be compared, and a floor the shell cannot compare is not a floor.\n' \
        "$SCRIPT_NAME" "'$VENV_MIN_AGE'" >&2
    exit 3
fi
# ⛔ A SET-BUT-EMPTY GLOB LIST IS A REFUSAL, NOT "SCAN NOTHING" — and it is checked here, beside the
# other seam checks, for the reason `BOUNDED_LIB` gives: an emptied value must never silently become a
# DIFFERENT value (here, the widest default sweep, which deletes). The owner applies the same rule to
# REAP_RW_GLOBS it is handed, so neither side can be emptied into a silent behaviour change.
case "$RUNNER_GLOBS" in *[![:space:]]*) : ;; *)
    printf '%s: ⛔ FAIL-CLOSED at startup — DISK_REAPER_RUNNER_GLOBS is EMPTY.\n' "$SCRIPT_NAME" >&2
    printf '%s: an empty glob list would scan no runner `_work` root and report a measured zero for ever; unset it to take the defaults, or name the roots.\n' "$SCRIPT_NAME" >&2
    exit 3 ;;
esac
# ⛔ THE ARMING SEAM IS NOT A BOOLEAN BY FAITH. `is_dry` tests for exactly "1", so DISK_REAPER_DRY_RUN=true
# (or yes/01/a typo) used to run the pass ARMED — a deleted-file direction, one export away. Refuse a
# value that is neither 0 nor 1; the explicit flags still win and always set a valid one here.
case "$DRY_RUN" in
    0|1) ;;
    *) die "DISK_REAPER_DRY_RUN must be 0 or 1 (got '$DRY_RUN')" ;;
esac
# ⛔ EVERY NUMERIC SEAM THIS SCRIPT COMPARES IS VALIDATED HERE. `[ "$age" -gt "$STALE_SECONDS" ]`
# errors on a non-numeric value and, under `set -u` without `-e`, the error status makes the `else`
# arm run — so `DISK_REAPER_STALE_SECONDS=30m` made a 56-year-old record print `status=ok`, exit 0,
# and the supervisor (which gates its ⛔ line on that rc) read a dead reaper as healthy. Same shape the
# venv floor had (#2158), same answer: refuse at startup (3) rather than compare against a number that
# is not one.
# ⛔ AND EACH IS BOUNDED, not merely digit-checked — see `seam_too_large`: a digit string above intmax_t
# passes the case below and then makes the comparison itself error, which is the SAME fail-open one
# size class up (measured on `DISK_REAPER_STALE_SECONDS=99999999999999999999`).
# ⛔ THE UNDER-RECLAIM SEAMS ARE VALIDATED LIKE EVERY OTHER BOUND (review of #3278 round 2): read
# here, digit-and-range checked by the loop below, and reused by `record_body`. An unvalidated value
# makes the `-lt` comparison itself error — a non-numeric `DISK_REAPER_LOW_FREE_MB=abc` silently
# DISABLED the alert, the fail-open one size class up from the one this loop exists for.
_urb_min="${DISK_REAPER_UNDER_RECLAIM_MB:-512}"
_low_free="${DISK_REAPER_LOW_FREE_MB:-4096}"
# ⛔ THE TRIGGER IS VALIDATED SEPARATELY BECAUSE EMPTY IS LEGAL AND MEANS "DERIVE" (#4460).
# It used to be in the loop above, which is why an unset dial now refuses; `0` stays legal and keeps its
# documented "both class gates disabled" meaning, and any other value must be a whole number.
case "$RUNNER_CACHE_TRIGGER_FREE_MB" in
    ''|0) ;;
    *[!0-9]*)
        printf '%s: ⛔ FAIL-CLOSED at startup — DISK_REAPER_RUNNER_CACHE_TRIGGER_FREE_MB must be empty (derive from capacity), 0 (disarmed), or a whole number of MiB (got %s).\n' \
            "$SCRIPT_NAME" "'$RUNNER_CACHE_TRIGGER_FREE_MB'" >&2
        exit 3 ;;
esac
if [ -n "$RUNNER_CACHE_TRIGGER_FREE_MB" ] && seam_too_large "$RUNNER_CACHE_TRIGGER_FREE_MB"; then
    printf '%s: ⛔ FAIL-CLOSED at startup — DISK_REAPER_RUNNER_CACHE_TRIGGER_FREE_MB=%s is out of range: at most 9 digits can be compared.\n' \
        "$SCRIPT_NAME" "'$RUNNER_CACHE_TRIGGER_FREE_MB'" >&2
    exit 3
fi
for _seam in "DISK_REAPER_WT_AGED_DAYS=$WT_AGED_DAYS" \
             "DISK_REAPER_LOCK_STALE_SECONDS=$LOCK_STALE_SECONDS" \
             "DISK_REAPER_CLASS_TIMEOUT=$CLASS_TIMEOUT" \
             "DISK_REAPER_DU_TIMEOUT=$DU_TIMEOUT" \
             "DISK_REAPER_DU_BUDGET=$DU_BUDGET" \
             "DISK_REAPER_RUNNER_MIN_AGE=$RUNNER_MIN_AGE" \
             "DISK_REAPER_RUNNER_CACHE_MIN_MB=$RUNNER_CACHE_MIN_MB" \
             "DISK_REAPER_RUNNER_CACHE_SCRATCH_DAYS=$RUNNER_CACHE_SCRATCH_DAYS" \
             "DISK_REAPER_RUNNER_CACHE_LOG_DAYS=$RUNNER_CACHE_LOG_DAYS" \
             "DISK_REAPER_RUNNER_CACHE_JOB_WINDOW_S=$RUNNER_CACHE_JOB_WINDOW" \
             "DISK_REAPER_RUNNER_CACHE_PASS_CAP_MB=$RUNNER_CACHE_PASS_CAP_MB" \
             "DISK_REAPER_RUNNER_CACHE_TRIGGER_FREE_PCT=$RUNNER_CACHE_TRIGGER_FREE_PCT" \
             "DISK_REAPER_RUNNER_CACHE_TRIGGER_FREE_FLOOR_MB=$RUNNER_CACHE_TRIGGER_FREE_FLOOR_MB" \
             "DISK_REAPER_LOCK_WAIT_SECONDS=$LOCK_WAIT_SECONDS" \
             "DISK_REAPER_SKIP_ALERT_AFTER=$SKIP_ALERT_AFTER" \
             "DISK_REAPER_GIT_TIMEOUT=$GIT_TIMEOUT" \
             "DISK_REAPER_UNDER_RECLAIM_MB=$_urb_min" \
             "DISK_REAPER_LOW_FREE_MB=$_low_free"; do
    case "${_seam#*=}" in
        ''|*[!0-9]*)
            printf '%s: ⛔ FAIL-CLOSED at startup — %s must be a whole number (got %s).\n' \
                "$SCRIPT_NAME" "${_seam%%=*}" "'${_seam#*=}'" >&2
            exit 3 ;;
    esac
    if seam_too_large "${_seam#*=}"; then
        printf '%s: ⛔ FAIL-CLOSED at startup — %s='%s' is out of range: at most 9 digits can be compared, and a bound the shell cannot compare is not a bound.\n' \
            "$SCRIPT_NAME" "${_seam%%=*}" "${_seam#*=}" >&2
        exit 3
    fi
done

# ── bounded execution — the macOS half of this script (#2046) ───────────────────────────────────
# `timeout` is GNU coreutils and macOS ships it NOWHERE (`gtimeout` only with Homebrew coreutils), so
# every call site below used to fail with `timeout: command not found` (rc=127 -> fail-closed, rc=3)
# while the pass completed and printed `verdict=fail-closed` per class — a false PASS that removed
# nothing. The resolver lives in ONE place (scripts/lib/bounded.sh: `timeout` -> `gtimeout` -> an
# internal background watchdog with the same status contract, 124 == timeout) and is shared with
# `pi-reap-worktrees.sh`, which already carried that watchdog as `run_bounded`. A missing library is a
# REFUSAL AT STARTUP, never a pass whose classes all quietly fail closed.
# ⛔ `${BASH_SOURCE[0]:-}` IS LOAD-BEARING, NOT DEFENSIVE TIDINESS. The macOS LaunchAgent starts this
# script through pi-reap-worktrees-launchd.py, which pipes it into `bash -s` (TCC: a launchd-spawned
# bash cannot read the file itself). Under `bash -s` there is NO BASH_SOURCE[0], and with `set -u` a
# bare reference aborts the substitution, leaving SELF_DIR empty — so the beside-script arm searched
# `/lib/bounded.sh`, the pass refused at startup, and the installed hourly job would have been inert
# on the very platform the installer was just extended to schedule. Measured: rc=3 every pass, with
# `BASH_SOURCE[0]: unbound variable` on stderr.
SELF_DIR=""
if [ -n "${BASH_SOURCE[0]:-}" ]; then
    SELF_DIR="$(cd "$(dirname "${BASH_SOURCE[0]:-}")" 2>/dev/null && pwd)"
fi
BOUNDED_LIB="${BOUNDED_LIB:-}"
if [ -z "$BOUNDED_LIB" ]; then
    for cand in "$SELF_DIR/lib/bounded.sh" \
                "${HOME:-}/.pi/agent/scripts/lib/bounded.sh"; do
        [ -n "$cand" ] || continue
        [ -f "$cand" ] && { BOUNDED_LIB="$cand"; break; }
    done
fi
if [ ! -f "$BOUNDED_LIB" ]; then
    printf '%s: ⛔ FAIL-CLOSED at startup — the bounded-execution library is missing (%s).\n' \
        "$SCRIPT_NAME" "${BOUNDED_LIB:-not beside this script ($SELF_DIR/lib/) and not in ${HOME:-}/.pi/agent/scripts/lib/}" >&2
    printf '%s: refusing to start, because without it every class reports verdict=fail-closed and the pass completes looking like a run (#2046)\n' "$SCRIPT_NAME" >&2
    printf '%s: an installer/unit must pin it: BOUNDED_LIB=<reaper dir>/lib/bounded.sh — a start that cannot derive its own path (a piped `bash -s` launch) has no other way to find it\n' "$SCRIPT_NAME" >&2
    exit 3
fi
# shellcheck source=lib/bounded.sh
. "$BOUNDED_LIB"
# ⛔ THE PORTABILITY SHIM IS RESOLVED FROM THE SAME `lib/` AS `bounded.sh`, and the sibling is the
# FIRST candidate because the installer already pins `BOUNDED_LIB` to the installed copy — a pin is
# authoritative and its sibling is exactly as trustworthy, so no second unit pin is needed (and a
# second pin is a second thing that can be stale). `scripts/lib/box.sh` owns `box_uid_owner`, the
# primitive D3 needed and did not have: a bare `stat -c '%u'` answers on Linux and returns NOTHING on
# macOS, which made the cross-uid escalation silently Linux-only on the flavour whose launchd unit
# the installer also ships (agent-infra#4460). See `lock_uid_owner` for the degraded path.
BOX_LIB="${BOX_LIB:-}"
if [ -z "$BOX_LIB" ]; then
    # ⛔ THE PIN'S SIBLING IS SPELLED AS A `lib/` DIRECTORY, NOT THROUGH `dirname` ON THE PIN FILE.
    # The value is the same file either way; the SPELLING is what differs, and it is load-bearing —
    # including in THIS COMMENT, which is why the old spelling is described and not written out.
    # `test-setup-no-nesting.sh` derives the lane-producer population from these exec sites, and its
    # F2 form reads a bare `dirname` expression followed by a file name as the FLAT destination
    # `scripts/<name>` — so the directory form claimed `script:box.sh` was DELIVERED BY NOTHING and
    # reddened `bash-suites (3)` on agent-infra#4377, over a file `lib_srcs` does deliver. The class
    # this candidate actually resolves is `lib/` (it sits beside the `bounded.sh` the pin names), so
    # it is named that way and the scan derives `lib:box.sh` from the two rungs below. Behaviour is
    # unchanged: `${BOUNDED_LIB%/*}` is `dirname` without the subprocess.
    _bounded_lib_dir="${BOUNDED_LIB%/*}"
    for cand in "$_bounded_lib_dir/box.sh" \
                "$SELF_DIR/lib/box.sh" \
                "${HOME:-}/.pi/agent/scripts/lib/box.sh"; do
        [ -n "$cand" ] || continue
        [ -f "$cand" ] && { BOX_LIB="$cand"; break; }
    done
fi
if [ -f "$BOX_LIB" ]; then
    # shellcheck source=lib/box.sh
    . "$BOX_LIB"
    BOX_SHIM="$(basename "$BOX_LIB")"
else
    # ⛔ NOT A REFUSAL, ON PURPOSE. `bounded.sh` fails closed at startup because without it every class
    # reports fail-closed and the pass fakes a run; a missing shim only degrades ONE diagnostic (the
    # owner uid in the EACCES message) and ONE escalation hint. Refusing to start would make a disk
    # reaper inert on a full box because a helper file was not farmed — the inert-enforcer shape this
    # whole reaper exists to remove, with the fail direction backwards. The degraded path NAMES itself
    # in the log (`uid-unreadable`), so it can never be mistaken for "the owner is this pass".
    BOX_SHIM=""
fi
# ⛔ THE EXIT TRAP IS INSTALLED BEFORE ANY SCRATCH EXISTS. It used to be installed ~190 lines later, so
# the two STARTUP REFUSALS below (an unusable TB_TIMEOUT_BIN, an uncreatable state dir) exited without
# removing the probe scratch — one leaked `bounded.*` directory per refused start, hourly on a
# misconfigured unit. `release_lock` is a no-op until the lock is held (LOCK_HELD defaults to 0).
LOCK_HELD=0
bound_cleanup_early() {
    command -v tb_bound_cleanup >/dev/null 2>&1 && tb_bound_cleanup
    return 0
}
trap bound_cleanup_early EXIT
# ⛔ CREATE THE PROBE SCRATCH IN THE PARENT, BEFORE ANY PROBE RUNS. `tb_timeout` is called inside
# command substitutions — i.e. SUBSHELLS — so a lazily-created `TB_BOUND_TMP` was created in the CHILD
# and the parent's EXIT trap then had nothing to remove: one `bounded.*` directory per pass leaked on
# every host with no GNU `timeout` (macOS). A subshell inherits the parent's variable, so creating it
# here means every probe reuses THIS directory and `tb_bound_cleanup` can actually reap it.
tb_bound_tmp || printf '%s: warn: no writable TMPDIR — bounded probes will run without a scratch dir\n' "$SCRIPT_NAME" >&2
if [ "${TB_TIMEOUT_KIND:-}" = "invalid" ]; then
    printf '%s: ⛔ FAIL-CLOSED at startup — TB_TIMEOUT_BIN=%s cannot be executed.\n' "$SCRIPT_NAME" "${TB_TIMEOUT_BIN:-}" >&2
    printf '%s: refusing instead of falling back, because a pinned watchdog that is silently ignored is the defect this refusal exists to prevent\n' "$SCRIPT_NAME" >&2
    exit 3
fi

# ── delegate resolution ──────────────────────────────────────────────────────────────────────────
# The SAME chain every other caller uses (${X:-} -> the FARMED copy -> the copy beside this script),
# so a reaper that is farmed and one that is run from a checkout are the same file, and one override
# cannot be honoured by the timer and ignored by the operator.
find_delegate() { # find_delegate <env-value> <basename>
    local cand
    # ⛔ AN EXPLICIT OVERRIDE IS AUTHORITATIVE, INCLUDING WHEN IT IS WRONG. A `${X}` that names a
    # missing file falls through to the farm/beside-script copy in the other callers, which means an
    # operator who pinned a path is silently running a DIFFERENT file — and the class then reports
    # healthy. Here a set-but-missing override is a fail-closed answer, named with the path tried.
    if [ -n "$1" ]; then
        [ -f "$1" ] && { printf '%s' "$1"; return 0; }
        return 1
    fi
    for cand in "${HOME:-}/.pi/agent/scripts/$2" \
                "${SELF_DIR:+$SELF_DIR/}$2"; do
        [ -n "$cand" ] || continue
        [ -f "$cand" ] && { printf '%s' "$cand"; return 0; }
    done
    return 1
}

CACHE_REAPER_PATH=""; VENV_REAPER_PATH=""; WORKTREE_REAPER_PATH=""; ABANDONED_WT_REAPER_PATH=""; LANDED_WT_REAPER_PATH=""; DUP_INSTALL_REAPER_PATH=""; RUNNER_WORK_REAPER_PATH=""
CACHE_REAPER_PATH="$(find_delegate "${CACHE_REAPER:-}" pi-cache-reap.sh)" || CACHE_REAPER_PATH=""
VENV_REAPER_PATH="$(find_delegate "${VENV_REAPER:-}" reap-lane-venvs.sh)" || VENV_REAPER_PATH=""
WORKTREE_REAPER_PATH="$(find_delegate "${WORKTREE_REAPER:-}" pi-reap-worktrees.sh)" || WORKTREE_REAPER_PATH=""
ABANDONED_WT_REAPER_PATH="$(find_delegate "${ABANDONED_WT_REAPER:-}" reap-abandoned-worktrees.sh)" || ABANDONED_WT_REAPER_PATH=""
LANDED_WT_REAPER_PATH="$(find_delegate "${LANDED_WT_REAPER:-}" reap-landed-worktrees.sh)" || LANDED_WT_REAPER_PATH=""
DUP_INSTALL_REAPER_PATH="$(find_delegate "${DUP_INSTALL_REAPER:-}" reap-duplicate-installs.sh)" || DUP_INSTALL_REAPER_PATH=""
RUNNER_WORK_REAPER_PATH="$(find_delegate "${RUNNER_WORK_REAPER:-}" reap-runner-work.sh)" || RUNNER_WORK_REAPER_PATH=""
RUNNER_CACHE_REAPER_PATH="$(find_delegate "${RUNNER_CACHE_REAPER:-}" reap-runner-cache.sh)" || RUNNER_CACHE_REAPER_PATH=""
GIT_PACK_REAPER_PATH="$(find_delegate "${GIT_PACK_REAPER:-}" reap-git-packs.sh)" || GIT_PACK_REAPER_PATH=""
DOCKER_REAPER_PATH="$(find_delegate "${DOCKER_REAPER:-}" reap-docker.sh)" || DOCKER_REAPER_PATH=""
TMP_SCRATCH_REAPER_PATH="$(find_delegate "${TMP_SCRATCH_REAPER:-}" reap-tmp-scratch.sh)" || TMP_SCRATCH_REAPER_PATH=""
SYSTEM_LOGS_REAPER_PATH="$(find_delegate "${SYSTEM_LOGS_REAPER:-}" reap-system-logs.sh)" || SYSTEM_LOGS_REAPER_PATH=""
# ── bounded probes ──────────────────────────────────────────────────────────────────────────────
# Every subprocess that reads the filesystem runs under a watchdog: a reaper that HANGS the cell is
# worse than the disk it was reclaiming. `du` is charged to the class watchdog, and a timeout is a
# FAILURE of the class (never a silent 0). `tb_timeout` is the ONE bounded-execution helper (#2046):
# `timeout` -> `gtimeout` -> the internal watchdog, so the bound exists on macOS too.
now() { date +%s; }

# free_kb <path> — filesystem free KiB, or empty when df cannot answer (never read as "enough").
# ⛔ BOUNDED. The doc (and this file's own claim) says every filesystem probe runs under a watchdog; `df`
# against a dead or degraded mount could hang the whole pass WHILE IT HOLDS THE LOCK — the "reaper that
# hangs the cell" the bound exists to prevent.
free_kb() { tb_timeout "$DU_TIMEOUT" "$DF_BIN" -Pk "$1" 2>/dev/null | awk 'NR==2 && $4 ~ /^[0-9]+$/ {print $4}'; }

# free_kb_for_path <path> — walk up to the nearest existing ancestor, so measuring a sink that is
# about to be created/reaped still names the filesystem it lives on.
free_kb_for_path() {
    local p="$1" i
    for i in 1 2 3 4 5 6 7 8; do
        [ -e "$p" ] && { free_kb "$p"; return; }
        [ "$p" = "/" ] && break
        p="$(dirname "$p")"
    done
    free_kb "/"
}

# total_kb_for_path <path> — capacity of the filesystem a sink lives on, resolved the same way
# `free_kb_for_path` resolves its mount (walk up to the nearest existing ancestor).
total_kb_for_path() {
    local p="$1" i
    for i in 1 2 3 4 5 6 7 8; do
        [ -e "$p" ] && { tb_timeout "$DU_TIMEOUT" "$DF_BIN" -Pk "$p" 2>/dev/null | awk 'NR==2 && $2 ~ /^[0-9]+$/ {print $2}'; return; }
        [ "$p" = "/" ] && break
        p="$(dirname "$p")"
    done
    tb_timeout "$DU_TIMEOUT" "$DF_BIN" -Pk / 2>/dev/null | awk 'NR==2 && $2 ~ /^[0-9]+$/ {print $2}'
}

# resolve_trigger_mb <path> — the EFFECTIVE free-space trigger in MiB for the filesystem at <path>.
# An explicit MB dial (including 0, the documented "disarmed") is returned untouched; an empty dial
# yields `max(FLOOR, PCT% of capacity)`, CLAMPED below that filesystem's capacity. The floor exists
# because 8% of a small tmpfs is a handful of MB, and a reserve that tiny would fire on noise.
# ⛔ THE CLAMP IS NOT BELT-AND-BRACES (P2 on #4377): `max(FLOOR, …)` can EXCEED the capacity. On any
# filesystem whose total is at or below the floor — a 4 GB tmpfs, a small overlay — the trigger was
# `FLOOR >= total`, so free could NEVER exceed it, the pass fired on EVERY tick, and the #4460 failure
# this whole fix removes was re-created on a smaller mount. Half the capacity is the rule: it is
# reachable by construction (a box above 50% free does not need the fast pass) and it keeps the
# "relative" half of the default relative, which a fixed number cannot be.
# Prints nothing when the capacity cannot be read — the caller treats that as "measure it and fire",
# which is `size_trigger_gate`'s existing rule.
resolve_trigger_mb() {
    local mb total_kb total_mb pct
    mb="$RUNNER_CACHE_TRIGGER_FREE_MB"
    case "$mb" in ''|*[!0-9]*) ;; *) printf '%s' "$mb"; return 0 ;; esac
    total_kb="$(total_kb_for_path "$1")"
    case "$total_kb" in ''|*[!0-9]*) return 0 ;; esac
    total_mb=$(( total_kb / 1024 ))
    pct="$RUNNER_CACHE_TRIGGER_FREE_PCT"
    case "$pct" in ''|*[!0-9]*) pct=8 ;; esac
    mb=$(( total_mb * pct / 100 ))
    [ "$mb" -lt "$RUNNER_CACHE_TRIGGER_FREE_FLOOR_MB" ] && mb="$RUNNER_CACHE_TRIGGER_FREE_FLOOR_MB"
    # ⛔ CLAMP AFTER THE FLOOR, NOT INSTEAD OF IT — the floor is what makes a small filesystem's
    # reserve sane, and the clamp is what stops it from swallowing the whole filesystem. `total_mb -gt 0`
    # is load-bearing: a capacity read that answered `0` is a FAILED read, and clamping it to 0 would
    # turn "unknown" into "never fire", which is the fail-open direction the gate must not take.
    if [ "$total_mb" -gt 0 ] && [ "$mb" -ge "$total_mb" ]; then
        mb=$(( total_mb / 2 ))
        [ "$mb" -ge 1 ] || mb=1
    fi
    printf '%s' "$mb"
}

# file_mtime <path> — epoch mtime, portable across GNU and BSD stat. Empty when unstatable.
# ⛔ THE TARGET DECIDES THE FLAVOUR, NOT `$0`. The old probe was `stat -f '%m' "$0"`: it used `$0` only
# to pick the FLAVOUR and took the VALUE from the target, so on this host it happened to work — but the
# flavour then depends on the interpreter's path existing. Under the macOS agent's `/bin/bash -s -- …`
# start `$0` IS /bin/bash (the launcher execs that argv), so it resolved; a start where `$0` does not
# exist (a piped `sh -s`, a deleted interpreter path) takes BSD's `stat -c`, which BSD rejects, and the
# mtime comes back EMPTY — `age` then pins at 0 and the stale-lock reclaim never fires. (Under review
# cycle 6 this was relabelled: the defect is a latent fail-open, not the over-firing earlier prose
# claimed.) Probing the file we care about removes the dependency entirely.
file_mtime() {
    local m
    m="$(tb_timeout "${GIT_TIMEOUT:-$DU_TIMEOUT}" stat -f '%m' "$1" 2>/dev/null)"
    case "$m" in ''|*[!0-9]*) ;; *) printf '%s' "$m"; return 0 ;; esac
    tb_timeout "${GIT_TIMEOUT:-$DU_TIMEOUT}" stat -c '%Y' "$1" 2>/dev/null
}

# lock_uid_owner <path> — the numeric uid owning <path>, empty when it cannot be read. Empty is a
# NAMED state at every call site (`uid=?` / `uid-unreadable`), never a silent pass.
# ⛔ WHY THIS WRAPPER EXISTS AT ALL. `scripts/lib/box.sh` (box_uid_owner) is the shim, and it is
# preferred. But the shim is resolved at startup from the `lib/` beside `bounded.sh`, and a box whose
# farm predates it has no copy: the probe below is the LAST-RESORT arm, and it deliberately repeats
# the SHAPE `scripts/pi-cache-reap.sh`'s `mtime_of` already uses — BSD `stat -f` FIRST and GNU
# `stat -c` only after it declined — because that shape is what the portability detector accepts
# (the GNU form is guarded by the BSD attempt, not left bare, which is the defect `stat-c-gnu` names).
lock_uid_owner() {
    local u=""
    if command -v box_uid_owner >/dev/null 2>&1; then
        box_uid_owner "$1" && return 0
    fi
    u="$(stat -f %u "$1" 2>/dev/null)" || u="$(stat -c %u "$1" 2>/dev/null)" || u=""
    case "$u" in ''|*[!0-9]*) return 1 ;; esac
    printf '%s\n' "$u"
}

# ⛔ BOUNDED EXECUTION HAS EXACTLY ONE IMPLEMENTATION (#2046) and it is NOT here. `scripts/lib/
# bounded.sh` resolves `timeout` -> `gtimeout` -> an internal watchdog, honours the operator's
# `TB_TIMEOUT_BIN` pin (refusing when it is unusable), and records the resolved mechanism as
# `TB_TIMEOUT_KIND` so the pass can DISCLOSE it (`watchdog=` in the pass record).
# A second resolver used to sit in this exact spot — the macOS-`timeout` fix written before the
# shared library existed. It is deleted rather than kept: it had no call sites (every probe here goes
# through `tb_timeout`), it ignored the `TB_TIMEOUT_BIN` pin, and it would have made `watchdog=` name
# a mechanism that did not bound the pass. Two copies of a resolver is how they drift; the library's
# own header says so. If a call shape is missing, add it to the LIBRARY, never to the caller.

du_mb() {
    local kb
    kb="$(tb_timeout "$DU_TIMEOUT" "$DU_BIN" -sk "$1" 2>/dev/null)" || return 1
    kb="${kb%%[[:space:]]*}"
    case "$kb" in ''|*[!0-9]*) return 1 ;; esac
    printf '%s' "$(( kb / 1024 ))"
}

# run_class <cmd...> — run a delegate under the class watchdog, capture combined output.
# Sets CLASS_OUT / CLASS_RC. A timeout is rc=124, which every caller treats as fail-closed.
CLASS_OUT=""; CLASS_RC=0
run_class() {
    CLASS_OUT="$(tb_timeout "$CLASS_TIMEOUT" "$@" 2>&1)"; CLASS_RC=$?
    return 0
}

# ── one pass ────────────────────────────────────────────────────────────────────────────────────
# ── the state dir: a FULL DISK MUST NOT STOP THE PASS (#2443) ───────────────────────────────────
# MEASURED (2026-10-23 06:53Z, cell-1): `df /` = 100%, 0 bytes available, and the hourly pass printed
#   disk-reaper.sh: cannot create state dir /home/cmux/.pi/agent/state
# having run NO class — on the box, at the moment, whose disk it exists to free. The state dir is not
# "just a log location": the lock and the pass record live there, so without a writable one the reaper
# cannot run at all, which is the exact inert-enforcer shape this feature exists to remove. Its state
# therefore has to live somewhere the exhausted filesystem cannot reach.
#
# ⛔ THE CONFIGURED DIR IS STILL THE PRIMARY. It is used whenever it can be written; the fallback
# exists ONLY for the case where it cannot, and it is tmpfs — a DIFFERENT filesystem, so "full" is a
# property of the primary and never of the fallback. Every fallback is DISCLOSED: loudly on the pass's
# stdout (journald keeps it) and in the record (`state_dir_primary=`), never silently.
# ⛔ MUTUAL EXCLUSION IS NOT WEAKENED. A fallback pass takes a lock — that is why a pass with no
# writable candidate REFUSES below rather than running unlocked — and it is the CANONICAL lock, the one
# path every pass on the box derives from the tmpfs root alone (see CANONICAL_LOCK_DIR). So a pass that
# took the configured dir's lock before the disk filled is still excluded, in both orderings, and the
# concurrent-deletion hazard those two locks used to create is closed by construction rather than by
# enumerating environments the checker does not control.
state_dir_writable() { # <dir> — create it and PROVE a byte can be written
    local d="$1" p
    [ -n "$d" ] || return 1
    mkdir -p "$d" 2>/dev/null || return 1
    p="$d/.disk-reaper-probe.$$"
    # ⛔ NEVER WRITE THROUGH A PRE-PLANTED NAME. `-e` follows a symlink, so a DANGLING one would create
    # its target; `-L` catches that, and it is what makes a planted FIFO a refusal rather than a hang
    # (opening a FIFO for write blocks until a reader appears — measured: the pass sat in
    # wait_for_partner with no output, and the oneshot unit has no timeout).
    [ -e "$p" ] || [ -L "$p" ] && return 1
    # ⛔ A ZERO-BYTE CREATE IS NOT A FREE-SPACE PROBE. On a full filesystem an entry can be creatable
    # while a data block is not, so "the pass can write its record here" is measured with a real byte.
    # `set -C` (noclobber) makes the write itself refuse to follow an existing name, belt to the braces.
    # ⛔ THE `set -C` MUST LIVE IN A SUBSHELL. A brace group is not a subshell, so `set -C` there leaked
    # noclobber into the whole pass and every later `>` write — including the per-pass `: >"$LOG"`
    # truncation — started failing (measured: the log grew 5 -> 10 -> 15 lines across passes with one
    # error per pass). Parentheses scope it to the probe.
    ( set -C; printf 'x' >"$p" ) 2>/dev/null || { rm -f "$p" 2>/dev/null; return 1; }
    rm -f "$p" 2>/dev/null
    return 0
}
# tmpfs candidates: XDG_RUNTIME_DIR when the box has one, then /dev/shm. macOS has neither (its temp
# roots are on the data volume), so there the refusal below is the honest answer — unchanged behaviour.
# `-` (not `:-`): an EMPTY value disables the fallback, which is both a test seam and the operator's
# way to restore the old hard refusal on a box where a record off the primary path would be worse.
STATE_DIR_PRIMARY="$STATE_DIR"
STATE_DIR_PRIMARY_NOTE=""
# ⛔ ONE CANONICAL LOCK PATH, DERIVED FROM THE TMPFS ROOT ALONE (#2443). It is deliberately NOT
# keyed on the uid, on $XDG_RUNTIME_DIR, or on which fallback candidate this pass resolved: those are
# exactly the inputs that differ between a system unit, an interactive shell and a root repair pass,
# and a lock whose NAME depends on them is a lock those three do not share. tmpfs is writable when the
# disk is full, which is the only property the fallback needs from it.
CANONICAL_LOCK_DIR="${DISK_REAPER_TMPFS_ROOT:-/dev/shm}/pi-disk-reaper"
# The CONFIGURED dir's lock, set below ONLY when this pass fell back (a healthy pass's own lock IS
# that path, and `same_file` skips it). ⛔ DECLARED HERE, NOT NEAR ITS READER — initialising it after
# `resolve_state_dir` runs wipes the value that function sets (measured: the fallback then ran beside
# the live primary pass, the exact hazard the check exists for).
PRIMARY_LOCK_DIR=""
# An operator's own `DISK_REAPER_LOG` pin wins over the fallback's log path (resolve_state_dir below).
LOG_PINNED="${DISK_REAPER_LOG:-}"
STATE_DIR_FALLBACKS="${DISK_REAPER_STATE_DIR_FALLBACKS-${XDG_RUNTIME_DIR:+$XDG_RUNTIME_DIR/pi-disk-reaper}:${DISK_REAPER_TMPFS_ROOT:-/dev/shm}/pi-disk-reaper-$(id -u 2>/dev/null || printf 0)}"

resolve_state_dir() { # sets STATE_DIR/LOCK_DIR/STATUS/LOG, or refuses (exit 3)
    local cand seen=" "
    state_dir_writable "$STATE_DIR" && return 0
    while IFS= read -r cand; do
        [ -n "$cand" ] || continue
        case "$seen" in *" $cand "*) continue ;; esac
        seen="$seen$cand "
        [ "$cand" = "$STATE_DIR" ] && continue
        # ⛔ OWNERSHIP IS CHECKED BEFORE THE PROBE, NOT AFTER IT. A fallback candidate is only adopted
        # when this user owns it: /dev/shm is 1777 and the name is guessable, so a pre-existing foreign
        # dir carrying a planted lock would become this pass's lock/log/record dir and then defer for
        # ever (exit 6, unit GREEN, no record). Checking it AFTER `state_dir_writable` was the bug: that
        # function WRITES into the directory (at a predictable `.disk-reaper-probe.$$` name) before the
        # guard ran, so in a foreign dir it truncated whatever that name resolved to — a planted symlink
        # to a victim file was truncated to one byte, and a planted FIFO HUNG the pass (openat in
        # wait_for_partner) with the unit being Type=oneshot and unbounded, i.e. the reaper silently
        # disarmed. The canonical branch below already had this order; the two must not disagree.
        # The CONFIGURED dir is exempt from ownership (a shared or root-run state dir is legitimate).
        # An ABSENT candidate is fine — this pass will create it, and then owns what it created. Only a
        # PRE-EXISTING directory can be foreign, so only that case is refused.
        if [ -e "$cand" ] || [ -L "$cand" ]; then
            [ -O "$cand" ] || continue
        fi
        state_dir_writable "$cand" || continue
        STATE_DIR_PRIMARY_NOTE="unwritable"
        STATE_DIR="$cand"
        # ⛔ THE LOCK DOES NOT MOVE WITH THE STATE DIR. It moves to ONE canonical path every pass on
        # this box derives identically — `${DISK_REAPER_TMPFS_ROOT}/pi-disk-reaper/disk-reaper.lock`,
        # no uid, no candidate choice — so a fallback pass and a healthy pass contend on the SAME lock
        # whichever ordering they start in. Enumerating "candidate" or "per-uid" locks was tried and
        # abandoned: it needed every checker to reconcile environments it does not control (a system
        # unit has no $XDG_RUNTIME_DIR, a root repair pass has a different uid), and each enumeration
        # gap was another way for two passes to delete concurrently. One name cannot drift.
        # The log, record and scratch DO follow the state dir (they are data, not identity).
        if mkdir -p "$CANONICAL_LOCK_DIR" 2>/dev/null && [ -O "$CANONICAL_LOCK_DIR" ] && state_dir_writable "$CANONICAL_LOCK_DIR"; then
            LOCK_DIR="$CANONICAL_LOCK_DIR/disk-reaper.lock"
        else
            # Degraded, and DISCLOSED: no tmpfs at all means we can only exclude within this state dir.
            LOCK_DIR="$STATE_DIR/disk-reaper.lock"
            printf '%s: ⚠ the canonical lock dir %s is unusable too — this pass can only exclude against passes that resolved the same state dir\n' \
                "$SCRIPT_NAME" "$CANONICAL_LOCK_DIR" >&2
        fi
        STATUS="$STATE_DIR/disk-reaper.status"
        [ -n "$LOG_PINNED" ] || LOG="$STATE_DIR/disk-reaper.log"
        return 0
    done <<<"$(printf '%s\n' "$STATE_DIR_FALLBACKS" | tr ':' '\n')"
    # ⛔ NO WRITABLE STATE DIR ANYWHERE IS STILL A REFUSAL, and now it is a *stated* one: every
    # candidate tried is named. A pass that cannot record is a pass no reader can see, and a pass
    # without a lock is not a pass at all (#2036/T46).
    # ⛔ NAME WHAT WAS TRIED. With the fallback seam emptied there is no candidate list, and printing
    # `(tried: )` would be a refusal whose reason is invisible — the operator cannot tell "every
    # candidate was unwritable" from "no candidate exists", which are different remediations.
    if [ -n "${STATE_DIR_FALLBACKS//:/}" ]; then
        # ⛔ RENDER ONLY THE CANDIDATES THAT EXIST. With $XDG_RUNTIME_DIR unset the default list's `:`
        # join leaves an EMPTY first entry, and the old `${VAR//:/, }` printed it verbatim — "(tried: ,
        # /dev/shm/…)" names a candidate with no name, so the message was not "every candidate it tried".
        tried8="$(printf '%s\n' "$STATE_DIR_FALLBACKS" | tr ':' '\n' | sed '/^$/d' | tr '\n' ',' | sed 's/,$//; s/,/, /g')"
        printf '%s: cannot create state dir %s — and no fallback was writable (tried: %s)\n' \
            "$SCRIPT_NAME" "$STATE_DIR_PRIMARY" "$tried8" >&2
    else
        printf '%s: cannot create state dir %s — and no fallback is configured (DISK_REAPER_STATE_DIR_FALLBACKS is empty)\n' \
            "$SCRIPT_NAME" "$STATE_DIR_PRIMARY" >&2
    fi
    printf '%s: refusing to start — this pass would run with no lock and no readable record (exit 3).\n' "$SCRIPT_NAME" >&2
    printf '%s: free space by hand, or point DISK_REAPER_STATE_DIR at a writable filesystem.\n' "$SCRIPT_NAME" >&2
    exit 3
}

resolve_state_dir
# ⛔ THE SIZE-TRIGGERED PASS WRITES ITS OWN RECORD AND LOG (#4168). It runs every 10 minutes and the
# hourly pass owns `disk-reaper.status` — one record, one pass, or `--print-status` would report a
# cache-only pass as if it were the box's last full sweep, and the hourly record's per-class
# `freed_mb_*` would be silently replaced by a single-class one. The LOCK is deliberately NOT
# redirected: both passes must exclude each other, so the second one defers (rc 6, green).
if [ "$SIZE_TRIGGER" = 1 ]; then
    STATUS="$STATE_DIR/disk-reaper-cache.status"
    [ -n "${LOG_PINNED:-}" ] || LOG="$STATE_DIR/disk-reaper-cache.log"
fi
if [ -n "$STATE_DIR_PRIMARY_NOTE" ]; then
    # ⛔ THE DELEGATES GET THE SAME DIR, AND THAT IS THE POINT OF THE FALLBACK. Each of the three
    # owners keeps its own lock and log under `$HOME/.pi/agent/state`; left alone on a full disk they
    # fail closed in THAT directory (pi-cache-reap.sh: "cannot create the lock directory … exit 3";
    # pi-reap-worktrees.sh: "FAIL-CLOSED abort: lock held"), so the pass would "run", free nothing and
    # report fail-closed — the same inert outcome through a longer path. Only seams the operator has
    # not pinned are set, so an explicit CACHE_REAP_LOCK/REAP_WT_STATE_DIR/… still wins.
    export CACHE_REAP_LOCK="${CACHE_REAP_LOCK:-$STATE_DIR/pi-cache-reap.lock}"
    export CACHE_REAP_LOG="${CACHE_REAP_LOG:-$STATE_DIR/pi-cache-reap.log}"
    export REAP_WT_STATE_DIR="${REAP_WT_STATE_DIR:-$STATE_DIR}"
    export REAP_WT_LOG="${REAP_WT_LOG:-$STATE_DIR/pi-reap-worktrees.log}"
    export REAP_VENV_LOG="${REAP_VENV_LOG:-$STATE_DIR/reap-lane-venvs.log}"
    # ⛔ THE NEW OWNERS GET IT TOO. Left alone on a full disk they fail closed in $HOME with "cannot
    # create the lock dir" — the same inert outcome through a longer path (#2443). An operator's own
    # pin still wins.
    export REAP_AW_STATE_DIR="${REAP_AW_STATE_DIR:-$STATE_DIR}"
    export REAP_AW_LOG="${REAP_AW_LOG:-$STATE_DIR/reap-abandoned-worktrees.log}"
    export REAP_DI_STATE_DIR="${REAP_DI_STATE_DIR:-$STATE_DIR}"
    export REAP_DI_LOG="${REAP_DI_LOG:-$STATE_DIR/reap-duplicate-installs.log}"
    # …and the runner `_work` owner, for the same reason. Without this it keeps its lock and log in
    # `$HOME/.pi/agent/state` and reports `SKIP reason=lock-uncreatable` (rc 3, `candidates=?`) on
    # EXACTLY the pass the fallback exists for, so the class would be inert on a full disk (#3043).
    export REAP_RW_STATE_DIR="${REAP_RW_STATE_DIR:-$STATE_DIR}"
    export REAP_RW_LOG="${REAP_RW_LOG:-$STATE_DIR/reap-runner-work.log}"
    export REAP_RC_STATE_DIR="${REAP_RC_STATE_DIR:-$STATE_DIR}"
    # ⛔ THE FILENAME IS THE OWNER'S OWN DEFAULT (`reap-runner-cache.sh`: `$STATE_DIR/runner-cache-reap.log`).
    # It used to read `reap-runner-cache.log` here, and the owner neither honoured this seam nor used that
    # name — so the fallback path silently wrote a DIFFERENT log from the normal path, on the one pass
    # (a full disk) where the log is the only record anyone reads afterwards (#4169 review, P3).
    export REAP_RC_LOG="${REAP_RC_LOG:-$STATE_DIR/runner-cache-reap.log}"
    # …and the git-pack owner, for the same reason: without it the per-repo locks and the pass log stay
    # in `$HOME` and the class reports `lock-uncreatable` (rc 3) on EXACTLY the pass the fallback exists
    # for — an inert class on a full disk is the shape #2443 removed for every other owner.
    export REAP_GP_STATE_DIR="${REAP_GP_STATE_DIR:-$STATE_DIR}"
    export REAP_GP_LOG="${REAP_GP_LOG:-$STATE_DIR/reap-git-packs.log}"
    # Scratch too: the bounded probes and the venv owner's `mktemp` would otherwise still target the
    # exhausted filesystem. `tb_bound_tmp` is lazy and idempotent, so the retry below only creates the
    # scratch that the earlier attempt could not.
    mkdir -p "$STATE_DIR/tmp" 2>/dev/null && export TMPDIR="$STATE_DIR/tmp"
    tb_bound_tmp 2>/dev/null || true
    printf '%s: ⚠ state dir %s is unusable (%s) — running this pass on %s (lock, log, scratch, record; the delegates get it too)\n' \
        "$SCRIPT_NAME" "$STATE_DIR_PRIMARY" "$STATE_DIR_PRIMARY_NOTE" "$STATE_DIR" >&2
    # ⛔ THE LOCK THE OTHER PASS HOLDS IS THE PRIMARY ONE, AND IT IS STILL READABLE ON A FULL DISK.
    # `state_dir_writable` can only fail here, so this pass takes its lock on tmpfs — a DIFFERENT lock
    # from a pass that started while the configured dir was still writable and is STILL RUNNING. Left
    # unchecked the two would run the same three delegates over the same caches, and because this pass
    # hands the delegates ITS state dir (CACHE_REAP_LOCK, REAP_WT_STATE_DIR — see above) their own locks
    # would not exclude each other either: two `uv cache prune`s, or two `git worktree remove`/`prune`s,
    # over one tree. The disclosure is NOT enough — that is concurrent deletion, not an accounting
    # artefact. So a fallback pass refuses to run beside a LIVE primary holder (checked after it takes
    # its own lock, below).
    PRIMARY_LOCK_DIR="$STATE_DIR_PRIMARY/disk-reaper.lock"
fi

# proc_lstart <pid> — the process's start time as `ps` prints it, pinned to C so BOTH sides of the
# comparison are spelled the same way (en_GB prints `Sun 18 Oct …`, C prints `Sun Oct 18 …` — the same
# defect pi-cache-reap.sh's lock fixed). Empty when it cannot be read, which is NOT "a different
# process": an unreadable side suppresses the recycle verdict rather than inventing one.
proc_lstart() {
    # Bounded too: a wedged `ps` under a debugger or on a hung /proc holds the lock just as well.
    tb_timeout "${GIT_TIMEOUT:-$DU_TIMEOUT}" env LC_ALL=C "$PS_BIN" -o lstart= -p "$1" 2>/dev/null \
        | sed 's/^[[:space:]]*//;s/[[:space:]]*$//'
}

# ⛔ MUTUAL EXCLUSION. Two concurrent passes computing `df` deltas over one filesystem credit each
# other's reclaim — the same reason each delegate locks. A lock we cannot create is a refusal, not a
# pass; a STALE lock (older than LOCK_STALE_SECONDS) is removed and named.
# reset_skip_streak — a pass that RAN clears the consecutive-skip counter (D1, #4460). Best-effort by
# design: the counter is an observability aid, and the journal line is the authoritative record, so an
# unwritable state dir must never turn a successful pass into a failure.
# ⛔ PER CADENCE (P1 on #4377): `skip_streak_file` is the ONE place the key is built, so a reader and a
# writer cannot disagree about which counter they mean.
skip_streak_file() { printf '%s/disk-reaper-skipped-streak.%s' "$STATE_DIR" "${SKIP_CADENCE:-hourly}"; }
reset_skip_streak() { printf 'skips=0\n' >"$(skip_streak_file)" 2>/dev/null || true; }

# pid_seen <pid> — is a process with that pid visible, and what is its start time? Sets PID_LSTART.
# Returns 0 = exists (ANY uid, including one `kill -0` cannot signal), 1 = absent, 2 = could not look.
# ⛔ THE EXIT STATUS IS THE POINT: `ps -p PID` exits 1 for "no such process" and 0 for "here it is",
# INCLUDING a process owned by another uid — which is exactly the case `kill -0` gets wrong (EPERM).
pid_seen() {
    local _pid="$1" out rc
    out="$(tb_timeout "${GIT_TIMEOUT:-$DU_TIMEOUT}" env LC_ALL=C "$PS_BIN" -o lstart= -p "$_pid" 2>/dev/null)"; rc=$?
    PID_LSTART="$(printf '%s' "$out" | sed 's/^[[:space:]]*//;s/[[:space:]]*$//')"
    case "$rc" in
        0) [ -n "$PID_LSTART" ] && return 0; return 2 ;;
        1) [ -n "$PID_LSTART" ] && return 0; return 1 ;;
        *) [ -n "$PID_LSTART" ] && return 0; return 2 ;;
    esac
}

# holder_verdict — 0 = the token names a LIVE holder, 1 = no live holder, 3 = a RECYCLED pid.
# Reads `owner` / `owner_lstart` from acquire_lock's scope (bash dynamic scoping) and sets PID_LSTART.
# A token with no `lstart=` fence is treated as LIVE, matching the deliberate fail-closed choice the
# header records for old-release tokens: a permanent false block is recoverable, a broken live lock is
# not.
holder_verdict() {
    [ -n "$owner" ] || return 1
    pid_seen "$owner"; local _st=$?
    case "$_st" in
        1) return 1 ;;
        0) ;;
        *) return 0 ;;
    esac
    [ -z "$owner_lstart" ] && return 0
    [ "$owner_lstart" = "$PID_LSTART" ] || return 3
    return 0
}

# record_skip <what-was-established> — THIS PASS DID NOT RUN, and says so unambiguously (D1, #4460).
# `benign` is not in the vocabulary: a scheduled pass that did not execute is the no-op-gate class
# (#4336), and the word is what stopped anyone noticing five consecutive hourly ticks that never ran.
# The CONSECUTIVE count is carried so a run of skips cannot read like a single one, and past
# DISK_REAPER_SKIP_ALERT_AFTER the code stops being the green one: the unit does not accept 8.
# ⛔ THE COUNTER IS PER CADENCE (`skip_streak_file`), because the two units that take this lock tick at
# 3600 s and 600 s: one count cannot mean the same interval on both, and the reviewer measured both
# consequences of pretending it did (P1 on #4377 — see the SKIP_ALERT_AFTER declaration).
record_skip() {
    local _why="$1" _sfile _streak _ticks_secs
    _sfile="$(skip_streak_file)"
    _streak=0
    [ -r "$_sfile" ] && _streak="$(sed -n 's/^skips=\([0-9][0-9]*\).*/\1/p' "$_sfile" 2>/dev/null | head -1)"
    case "$_streak" in ''|*[!0-9]*) _streak=0 ;; esac
    _streak=$((_streak + 1))
    printf 'skips=%s cadence=%s last_pid=%s last_started=%s waited=%s at=%s\n' \
        "$_streak" "${SKIP_CADENCE:-hourly}" "${owner:-?}" "${owner_started:-?}" "${waited:-0}" "$(now)" >"$_sfile" 2>/dev/null || true
    if [ "$_streak" -ge "$SKIP_ALERT_AFTER" ]; then
        # ⛔ THE SPAN IS THE CLAIM, SO THE LINE CARRIES IT. "The scheduled pass has not run" is only
        # evidence if a reader can see over WHAT interval, and with a per-cadence count that interval
        # is no longer the same number of ticks on both units.
        _ticks_secs=$(( _streak * 3600 ))
        [ "${SKIP_CADENCE:-hourly}" = cache ] && _ticks_secs=$(( _streak * ${CACHE_TICK_SECONDS:-600} ))
        log_line "disk-reaper: ⛔ SKIPPED-WITHOUT-RUNNING (${_streak} consecutive ${SKIP_CADENCE:-hourly} ticks) — ${_why}. This unit's scheduled work has been blocked across ${_streak} of its own ticks (${_ticks_secs}s), which is the sustained interval this threshold means. This is NOT benign: it is the scheduled work not happening. Exiting 8 so the unit is RED and systemctl --failed shows it"
        exit 8
    fi
    log_line "disk-reaper: SKIPPED-WITHOUT-RUNNING (${_streak} consecutive ${SKIP_CADENCE:-hourly} ticks) — ${_why}. This tick DID NOT RUN and reaped nothing (waited ${waited:-0}s; exit 8 after ${SKIP_ALERT_AFTER} consecutive skips on the ${SKIP_CADENCE:-hourly} cadence)"
    exit 6
}

# mkdir can succeed with the last inode or block. A pass without a token
# could lose its lock to stale recovery while it is still deleting.
finish_lock() {
    LOCK_HELD=1
    if ! printf 'pid=%s started=%s lstart=%s\n' "$$" "$(now)" "$(proc_lstart $$)" >"$LOCK_DIR/token"; then
        log_line "disk-reaper: cannot write $LOCK_DIR/token (full or read-only?) — refusing to run without mutual exclusion"
        exit 4
    fi
    reset_skip_streak
}

acquire_lock() {
    local owner owner_started owner_lstart now_lstart ABANDONED=0
    local waited=0 _live=0 lm age _n _streak _sfile _lock_uid _self_uid
    if mkdir "$LOCK_DIR" 2>/dev/null; then
        finish_lock
        return 0
    fi
    # ⛔ PARSE THE NUMBER, NOT THE LINE. The token is `pid=<pid> started=<epoch> lstart=<ps text>`, and
    # the old `s/^pid=//p` returned the WHOLE TAIL (`"1234 started=1700000000"`), so `kill -0 "$owner"`
    # was always "invalid pid" — the live-holder arm was dead code and only the age bound stood between
    # a live pass and a contender deleting its lock. (Pre-existing; found by review on #2173.) The age
    # bound is not enough on its own: a single class may run for CLASS_TIMEOUT=1800s with no heartbeat,
    # which is exactly LOCK_STALE_SECONDS — a contender could then break a LIVE lock and two passes
    # would credit each other's `df` reclaim.
    # ⛔ AND A LIVE PID IS NOT PROOF THAT IT IS THE SAME PROCESS. pids are recycled (macOS's space is
    # ~99k), so a dead pass's pid can be taken by an unrelated process within hours — treating that as
    # a live holder makes every future pass exit 4 for ever and the stale reclaim unreachable. The owner
    # is identified the way pi-cache-reap.sh's lock identifies one: by (pid, START TIME). A pid whose
    # start time does not match the token is the RECYCLED case, which the age bound may then reclaim.
    # ⛔ "COULD NOT CREATE THE LOCK" IS NOT "SOMEONE ELSE HOLDS IT". When `mkdir` fails for a filesystem
    # reason (a full or read-only state dir) there is no token, `file_mtime` on a missing dir is empty so
    # `age=0`, and the contention arm below reported it BENIGN (exit 6, unit GREEN) — a box that can never
    # reap, certified. The lock dir's ABSENCE after a failed mkdir is the discriminator.
    [ -e "$LOCK_DIR" ] || { log_line "disk-reaper: cannot create $LOCK_DIR (filesystem problem: full, read-only?) — refusing to run without mutual exclusion"; exit 4; }
    owner="$(sed -n 's/^pid=\([0-9][0-9]*\).*/\1/p' "$LOCK_DIR/token" 2>/dev/null | head -1)"
    owner_started="$(sed -n 's/.*started=\([0-9][0-9]*\).*/\1/p' "$LOCK_DIR/token" 2>/dev/null | head -1)"
    owner_lstart="$(sed -n 's/.*lstart=//p' "$LOCK_DIR/token" 2>/dev/null | head -1)"
    local age lm; lm="$(file_mtime "$LOCK_DIR")"
    case "$lm" in ''|*[!0-9]*) age=0 ;; *) age=$(( $(now) - lm )) ;; esac
    # ⛔ LOSING THE LOCK IS NOT A FAILURE, AND IT IS NOT 4 OR 5 EITHER. 4 reads as „a human must
    # look" to every reader (a removal failed), so the hourly tick that overlapped a long manual pass
    # failed readiness on a healthy box. 5 is the over-bound code, which the armed unit correctly does
    # NOT accept as success — a benign skip rendered as 5 would therefore redden the hour. The pass ran
    # and declined to act, claimed nothing: that is exactly 6 (DEFERRED), the one non-zero code the
    # unit accepts. NO record is written, so the previous one stands.
    # ⛔ D1 (agent-infra#4460) — `kill -0` CANNOT SEE A HOLDER OWNED BY ANOTHER UID. It returns EPERM,
    # which through `||` is indistinguishable from "no such process", so the ROOT cache pass (its unit is
    # User=root) was read as "not running" by the cmux hourly pass: the bounded wait below never ran (it
    # only waits for a holder it can SEE), the age arm fell through, and the tick logged `benign`.
    # MEASURED, every hourly tick for five hours: "lock … is held by pid <root pid> (735–952s) — not
    # running (benign)". `ps -o lstart=` is world-readable and its EXIT STATUS separates absent (1) from
    # could-not-look (2) — the test `peer_lock_live` already uses further down. One rule, one place.
    waited=0
    while :; do
        holder_verdict; _hv=$?
        if [ "$_hv" = 3 ]; then
            log_line "disk-reaper: lock owner pid $owner is a RECYCLED pid (start time '$PID_LSTART' != '$owner_lstart') — the recorded pass is gone"
            ABANDONED=1
            break
        fi
        if [ "$_hv" = 0 ]; then
            # A LIVE holder (or one we cannot inspect, treated as live — fail-closed, same as
            # `peer_lock_live`): wait for it, bounded, instead of reporting a skip for ever.
            if [ "$waited" -ge "$LOCK_WAIT_SECONDS" ]; then break; fi
            sleep 5; waited=$((waited + 5))
            # Re-read the token every round: the holder may release and a NEW pass may take it, and
            # `age` must follow the CURRENT holder (it is the stale-break clock).
            owner="$(sed -n 's/^pid=\([0-9][0-9]*\).*/\1/p' "$LOCK_DIR/token" 2>/dev/null | head -1)"
            owner_started="$(sed -n 's/.*started=\([0-9][0-9]*\).*/\1/p' "$LOCK_DIR/token" 2>/dev/null | head -1)"
            owner_lstart="$(sed -n 's/.*lstart=//p' "$LOCK_DIR/token" 2>/dev/null | head -1)"
            lm="$(file_mtime "$LOCK_DIR")"
            case "$lm" in ''|*[!0-9]*) age=0 ;; *) age=$(( $(now) - lm )) ;; esac
            [ -d "$LOCK_DIR" ] || break          # released during the wait — take it below
            continue
        fi
        break
    done
    # The holder released during the wait: take the lock rather than fall through to the stale age arm.
    if [ ! -d "$LOCK_DIR" ]; then
        mkdir "$LOCK_DIR" 2>/dev/null || { log_line "disk-reaper: cannot take the released lock $LOCK_DIR — refusing to run without mutual exclusion"; exit 4; }
        finish_lock
        return 0
    fi
    if [ "${_hv:-1}" = 0 ]; then
        # ⛔ NAME THE LOCK, NOT ONLY THE HOLDER. D1 (#4460) replaced the old `log_line` with
        # `record_skip` and dropped `$LOCK_DIR` from the message, so a deferred pass said a holder
        # existed but not WHICH lock it deferred to — the one datum an operator needs when the
        # configured lock and the canonical tmpfs lock disagree, which is the exact situation D1 and
        # D3 exist to make legible (T57f4/T57f6 pin it). Keep the D1 vocabulary and add the path back.
        record_skip "another live pass holds the lock ($LOCK_DIR, pid ${owner:-?}${owner_started:+, started $owner_started})"
    fi
    if [ "$age" -gt "$LOCK_STALE_SECONDS" ]; then
        log_line "disk-reaper: removing STALE lock ($LOCK_DIR, ${age}s old, pid ${owner:-?} gone)"
        rm -rf "$LOCK_DIR" 2>/dev/null || true
        # ⛔ D3 (agent-infra#4460): AN EACCES IS A PERMISSION FAILURE, NOT "cannot take the lock".
        # Measured on pi-cell-3: the 10-minute cache unit runs `User=root` while the hourly unit runs
        # `User=cmux`, so the root pass creates a lock DIRECTORY the cmux pass can never write into
        # (`touch …/disk-reaper.lock/probe` -> Permission denied). A bare `rm -rf "$LOCK_DIR" 2>/dev/null
        # || true` swallowed that, and
        # the next line said "cannot take the lock" — which reads as contention on a busy box when the
        # truth is a cross-uid lock that THIS pass can never break: an inert enforcer one state later.
        # Escalate with `sudo -n` (verified available on this fleet) and, if it still fails, COUNT AND
        # NAME the failure with the owner uid so the cause is fixed instead of re-classified as benign.
        #
        # ⛔ THE ESCALATION IS CONDITIONED ON THE LOCK SURVIVING, NOT ON THE UID BEING READABLE. The
        # first version keyed the whole `sudo -n` arm on `[ -n "$_lock_uid" ]`, and it read the uid with
        # a bare `stat -c '%u'` — which returns NOTHING on macOS. So on macOS the uid was empty, the arm
        # was skipped, and the escalation D3 exists for was silently Linux-only while the EACCES line
        # printed `owner uid=?`. A diagnostic that cannot be read must never be the gate on a repair: the
        # removal already failed without privilege, so privilege is the next thing to try, and the uid
        # now only decides HOW THE LINE READS (cross-uid permission failure vs. unexplained EACCES).
        if [ -e "$LOCK_DIR" ]; then
            _lock_uid="$(lock_uid_owner "$LOCK_DIR" 2>/dev/null)" || _lock_uid=""
            _self_uid="$(id -u 2>/dev/null)"
            if [ -n "$_lock_uid" ] && [ "$_self_uid" != "$_lock_uid" ]; then
                log_line "disk-reaper: ⛔ the stale lock $LOCK_DIR is owned by uid ${_lock_uid}, this pass is uid ${_self_uid:-?} — EACCES on removal (cross-uid lock). Escalating 'sudo -n rm -rf'"
            elif [ -n "$_lock_uid" ]; then
                log_line "disk-reaper: the stale lock $LOCK_DIR is owned by this pass (uid ${_self_uid:-?}) and was still not removable — escalating 'sudo -n rm -rf' anyway"
            else
                log_line "disk-reaper: the stale lock $LOCK_DIR could not be removed as uid ${_self_uid:-?} and its owner uid is UNREADABLE (uid-unreadable; box.sh shim ${BOX_SHIM:-NOT RESOLVED}) — escalating 'sudo -n rm -rf' rather than going inert on an unread diagnostic"
            fi
            sudo -n rm -rf "$LOCK_DIR" 2>/dev/null || true
        fi
        if [ -e "$LOCK_DIR" ]; then
            log_line "disk-reaper: ⛔ REMOVAL FAILED (EACCES) — the stale lock $LOCK_DIR could not be removed as uid $(id -u 2>/dev/null), even with sudo -n. This pass CANNOT run and will fail until the lock is removed; owner uid=$(lock_uid_owner "$LOCK_DIR" 2>/dev/null || printf 'unreadable'). Refusing to run without mutual exclusion"
            exit 4
        fi
        mkdir "$LOCK_DIR" 2>/dev/null || { log_line "disk-reaper: cannot create the lock after removing the stale one — refusing to run without mutual exclusion"; exit 4; }
        finish_lock
        return 0
    fi
    # ⛔ NAME WHAT WAS ACTUALLY PROVEN. In the recycled-pid case the arm above has just said the recorded
    # owner is GONE, so falling through to "held by pid X" contradicted it in the next line: there is no
    # holder, only a lock too young to break.
    if [ "${ABANDONED:-0}" = 1 ]; then
        record_skip "the lock is ABANDONED (its recorded owner is gone) and only ${age}s old (< ${LOCK_STALE_SECONDS}s); it self-heals past the bound"
    fi
    # ⛔ NO TOKEN, OR A TOKEN WE COULD NOT MATCH, ON A LOCK TOO YOUNG TO BREAK. The old line called this
    # "not running (benign)" — but nothing was proven about whether a holder is ALIVE, only that this
    # pass is not going to break the lock. Report what was actually established.
    record_skip "lock ${age}s old (< ${LOCK_STALE_SECONDS}s) with pid ${owner:-?} that this pass could not confirm live — no token match, so it will not break it"
}

# Only the pass that WON the lock may release it. The EXIT trap is installed before acquire_lock
# runs, so a contender that loses the race exits 4 THROUGH the trap — without this flag it would
# delete the live owner's lock and let a third pass in; two passes would then compute df deltas over
# one filesystem and credit each other's reclaim.
LOCK_HELD=0
release_lock() {
    [ "${LOCK_HELD:-0}" = 1 ] || return 0
    LOCK_HELD=0
    rm -rf "$LOCK_DIR" 2>/dev/null || true
}
# A long but PROGRESSING pass must not age out of its own lock (a stale lock is taken by a contender).
heartbeat_lock() { [ "${LOCK_HELD:-0}" = 1 ] && touch "$LOCK_DIR" 2>/dev/null; return 0; }

# ps_can_see_self — can this `ps` report a process at all? A control probe, because `ps -p PID` exits 1
# BOTH for "no such process" and for "could not see it", and the two mean opposite things here. Cheap,
# and only consulted on the rc-1 arm.
ps_can_see_self() {
    local out
    out="$(tb_timeout "${GIT_TIMEOUT:-$DU_TIMEOUT}" env LC_ALL=C "$PS_BIN" -o lstart= -p "$$" 2>/dev/null)" || return 1
    [ -n "$(printf '%s' "$out" | tr -d '[:space:]')" ]
}

# peer_lock_live <lock-dir> — is another live pass holding THAT lock? The SAME identity rule this
# script's own lock uses (pid AND its start time): a live pid alone is not a holder, because pids are
# recycled and a recycled one would block every future pass for ever; a token without `lstart=` is
# treated as LIVE, matching acquire_lock's deliberate fail-closed choice for old-release tokens.
peer_lock_live() {
    local d="$1" owner owner_lstart now_lstart age lm ps_out ps_rc
    [ -n "$d" ] && [ -d "$d" ] || return 1
    owner="$(sed -n 's/^pid=\([0-9][0-9]*\).*/\1/p' "$d/token" 2>/dev/null | head -1)"
    owner_lstart="$(sed -n 's/.*lstart=//p' "$d/token" 2>/dev/null | head -1)"
    if [ -z "$owner" ]; then
        # A lock directory without a readable token still excludes us during acquisition,
        # including older holders that ignored a failed write on a full disk. An
        # entry can be creatable while a data block is not — so on a full disk `mkdir` can succeed and
        # the token's write fail. Reading that as "free" let a fallback pass run beside that live
        # holder: the exact concurrent-reap hazard this gate closes. A tokenless lock younger than the
        # stale bound is therefore LIVE; past it, it is debris and the pass proceeds (self-healing).
        lm="$(file_mtime "$d")"
        case "$lm" in ''|*[!0-9]*) age=0 ;; *) age=$(( $(now) - lm )) ;; esac
        [ "$age" -le "$LOCK_STALE_SECONDS" ]
        return $?
    fi
    # ⛔ NOT `kill -0`. It returns EPERM — indistinguishable from "no such process" through `|| return
    # 1` — for a LIVE process owned by another uid, so a root repair pass's lock read as dead and the
    # two passes reaped concurrently (measured: rc=0 beside a live root holder). `ps -o lstart=` IS
    # world-readable, so readability is the existence test: if the start time can be read the process
    # exists, and the token's own `lstart` then decides identity (recycled pid => not a holder).
    # ⛔ THE EXIT STATUS IS WHAT SEPARATES "GONE" FROM "COULD NOT LOOK", and `proc_lstart` throws it away.
    # `ps -p PID` exits 1 when there is no such process, and 0 when there is — including a process owned
    # by ANOTHER uid, which is why `kill -0` cannot be used (it returns EPERM for exactly that case and
    # read a live root holder as dead: measured, a fallback pass ran beside it). A non-1 failure (a
    # broken PS_BIN, a `ps` that timed out on a hung /proc, hidepid) means we cannot tell, and THAT must
    # fail closed — reading it as "no holder" ran a pass beside a live one (measured with
    # PS_BIN=/nonexistent: rc=0, class ran). The stale window bounds both arms, so a genuinely dead
    # holder cannot hold the pass for ever (a permanent exit 6 is the inert reaper this feature removes).
    ps_out="$(tb_timeout "${GIT_TIMEOUT:-$DU_TIMEOUT}" env LC_ALL=C "$PS_BIN" -o lstart= -p "$owner" 2>/dev/null)"; ps_rc=$?
    now_lstart="$(printf '%s' "$ps_out" | sed 's/^[[:space:]]*//;s/[[:space:]]*$//')"
    # ⛔ rc 1 IS NOT ONLY "ABSENT". It is also "could not look" — a hardened /proc (hidepid), a sandboxed
    # cell, or a PS_BIN shim that exits 1 on error — and folding the third outcome into "absent" is
    # fail-OPEN: the live holder becomes invisible and the pass runs beside it (measured with a
    # PS_BIN that exits 1: rc=0, class ran, while a working ps gives rc=6 on the same fixture). The
    # control probe decides which reading applies, exactly as scripts/orchestrator-harness/claims.sh
    # does: if ps cannot report OUR OWN pid's start time, rc 1 carries no information.
    if [ "$ps_rc" -eq 1 ] && ps_can_see_self; then
        return 1                            # ps works and does not know this pid: definitely not a holder
    fi
    if [ -z "$now_lstart" ]; then
        lm="$(file_mtime "$d")"
        case "$lm" in ''|*[!0-9]*) age=0 ;; *) age=$(( $(now) - lm )) ;; esac
        [ "$age" -le "$LOCK_STALE_SECONDS" ]
        return $?
    fi
    [ -z "$owner_lstart" ] || [ "$owner_lstart" = "$now_lstart" ]
}

# same_file <a> <b> — are these two spellings the SAME lock? A trailing slash, or a symlink/–ef alias,
# otherwise makes a pass compare its own lock with itself, fail to recognise it, and REFUSE (exit 6) —
# which the unit treats as GREEN, so the reaper would silently never reap: this feature's own named
# failure, produced by a comparison. Measured with `...FALLBACKS=/tmp/x/fb-slash/`: rc=6, and the pid
# it named as the holder was the pass itself.
same_file() {
    local a b
    a="$(printf '%s' "$1" | sed 's#/*$##')"
    b="$(printf '%s' "$2" | sed 's#/*$##')"
    [ -n "$a" ] && [ "$a" = "$b" ] && return 0
    [ -e "$1" ] && [ -e "$2" ] && [ "$1" -ef "$2" ]
}

# peer_lock_dirs — the locks that mean "a pass is already working this box". Exactly TWO, and neither
# depends on the checker's uid, $XDG_RUNTIME_DIR, or which fallback candidate it resolved: the
# configured dir's lock and the ONE canonical tmpfs lock. ⛔ EVERY ENUMERATION VARIANT WAS TRIED AND
# ABANDONED (#2443 review cycles 3-5): "my configured candidates", "my uid's tmpfs dir", "every
# pi-disk-reaper-* uid dir" each left a reachable ordering where two passes reaped concurrently,
# because each made the SET a function of the checker's environment — the one thing a system unit, an
# interactive shell and a root repair pass do NOT share. A single fixed name cannot drift, and it is
# why a healthy pass can check it too (below) without any hermeticity problem: one path, one stat.
peer_lock_dirs() {
    printf '%s\n' "$PRIMARY_LOCK_DIR"
    # ⛔ OBEY ONLY A LOCK WE COULD HAVE TAKEN OURSELVES. /dev/shm is 1777, so on a shared host any local
    # user can create this directory first and plant a token naming a long-lived pid: obeying it holds
    # every pass — root's included — at exit 6, the one non-zero code the unit accepts, with no record
    # written (measured). Obeying only an owned dir turns that permanent disarm into a disclosed
    # degradation to state-dir locking, which the pass already reports.
    [ -O "$CANONICAL_LOCK_DIR" ] || return 0
    printf '%s\n' "$CANONICAL_LOCK_DIR/disk-reaper.lock"
}

# check_peer_locks — no pass may run beside a live pass holding either of the TWO locks that exist: the
# canonical one and this pass's configured one. It runs for EVERY pass, not only a fallback one: a
# healthy pass takes the configured lock while a fallback pass takes the canonical one, so leaving the
# healthy side unchecked was the mirror ordering (healthier pass starts after the fallback freed the
# space). With ONE fixed canonical path that check is a single stat, so it is closed rather than traded.
# Only refusal is safe here: deferring (6) is the routine "another pass is doing this hour's work" code
# the unit treats as green, and unlike crediting each other's `df` deltas, it cannot delete twice.
# ⛔ THE CANONICAL LOCK IS OBEYED ONLY WHEN THIS USER OWNS ITS DIR (peer_lock_dirs): /dev/shm is 1777,
# so on a shared host a foreign token could otherwise hold every pass at 6 for ever.
check_peer_locks() {
    # ⛔ EVERY PASS, NOT ONLY A FALLBACK ONE. A healthy pass takes the configured lock and a fallback
    # pass takes the canonical one, so a healthy pass starting while a fallback pass still runs (the
    # fallback may have just freed the space that made the configured dir writable) is the mirror
    # ordering — and with ONE fixed canonical path, checking it costs a single stat, so there is no
    # reason to leave it open. The old residual (i) was priced on enumerating tmpfs dirs; one name is
    # free, which is what makes it closable rather than a trade.
    local cand owner
    while IFS= read -r cand; do
        [ -n "$cand" ] || continue
        # ⛔ NOT A STRING COMPARE: this pass's own lock can be spelled with a trailing slash or reached
        # through a symlink, and failing to recognise it makes the pass refuse against itself (exit 6,
        # unit GREEN) — the inert reaper this feature exists to remove.
        same_file "$cand" "$LOCK_DIR" && continue
        peer_lock_live "$cand" || continue
        owner="$(sed -n 's/^pid=\([0-9][0-9]*\).*/\1/p' "$cand/token" 2>/dev/null | head -1)"
        log_line "disk-reaper: another pass holds a lock this pass must not run beside ($cand, pid ${owner:-?}) — refusing to run on $LOCK_DIR: a fallback pass hands the delegates this state dir, so their locks would not exclude two concurrent reaps of the same caches"
        release_lock
        exit 6
    done <<<"$(peer_lock_dirs)"
}
# ⛔ THE BOUNDED-EXECUTION LIBRARY OWNS SCRATCH AND TIMER PROCESSES. scripts/lib/bounded.sh documents
# `tb_bound_cleanup` and `tb_watchdogs_reap` as the CALLERS' EXIT-trap obligations; without them every
# pass on a host with no GNU `timeout` (macOS — the platform this PR adds) leaks its probe scratch dirs.
bound_cleanup() {
    release_lock
    command -v tb_watchdogs_reap >/dev/null 2>&1 && tb_watchdogs_reap
    command -v tb_bound_cleanup  >/dev/null 2>&1 && tb_bound_cleanup
    return 0
}
trap bound_cleanup EXIT

# Class selection: a tiny membership test that cannot be fooled by substring (e.g. `venv` vs
# `reap-lane-venvs`), because the list is split on commas.
want_class() {
    local c
    local IFS=,
    for c in $ONLY; do [ "$c" = "$1" ] && return 0; done
    return 1
}

# applies_mode / dry_flags — the delegate's own flag, so each owner keeps its own defaulting rules.
mode_flag() { [ "$DRY_RUN" = "1" ] && printf '%s' "--dry-run" || printf '%s' "--apply"; }
is_dry() { [ "$DRY_RUN" = "1" ]; }

# A delegate's exit code is mapped to the pass verdict ONCE, here, so every class agrees on what
# "failed" means. The labels are what the supervisor and fleet-health print, so each one names a
# DIFFERENT remedy:
#   removal-failed  the delegate ran and could not remove something          -> look at what holds it
#   over-bound      DRY-RUN: work present / the cache is over its bound       -> the box is short
#   deferred        the delegate ran, declined, claimed nothing (busy box)    -> retry later, not a bug
#   fail-closed     the delegate ran and could not do the work              -> look at the delegate
#   misconfigured   the class never RAN (delegate absent, no repo to scan)  -> fix the install
# ⛔ THE LABEL IS MODE-AWARE: 5 in a dry run means "this is over the bound / would be reaped", while 5
# on an armed pass means "the box is now UNDER its owner's stated floor" — and THAT case is ranked with
# a fail-closed class at the pass level (see the verdict loop), so both the rc and the label say the
# condition is still present. Reporting the dry-run label for it told the supervisor the opposite.
# ⛔ THE LABEL DESCRIBES WHAT HAPPENED, NOT WHICH DELEGATE SAID IT. Today only the uv family emits 5,
# and only in dry-run; the venv owner's below-floor 5 arrives with #1949.
# ⛔ A WORKTREE exit 3 IS NOT ALWAYS "LOCK HELD". That owner's 3 is its generic fail-closed code (gh
# unavailable, git enumeration failed, ps failed, log unwritable, library missing); only ONE of its
# arms is the lock. Special-casing it to "lock held" told the operator "retry later" for a broken box,
# so the family is deliberately NOT special-cased here.
class_verdict() { # class_verdict <rc>
    case "$1" in
        0) printf 'ok' ;;
        4) printf 'removal-failed' ;;
        5) if is_dry; then printf 'over-bound'; else printf 'fail-closed'; fi ;;
        6) printf 'deferred' ;;
        # `misconfigured` is set explicitly by the setup-failure arms (see MISCONFIG), because
        # `fail-closed` means the delegate RAN and could not do the work — a different remedy from
        # "there was nothing to run".
        *) printf 'fail-closed' ;;
    esac
}

# delegate_rc <class> <delegate-exit> — translate a DELEGATE's own exit vocabulary into the pass's
# class code. EVERY delegate rc enters the pass through here, never raw, because the three owners do
# NOT share a vocabulary and a single number->meaning table would be wrong for all three:
#
#   rc   pi-cache-reap.sh                reap-lane-venvs.sh        pi-reap-worktrees.sh
#   2    usage error                     usage error               usage error
#   3    fail-closed (could not          fail-closed (a probe      fail-closed (lib/git/gh/log,
#        measure/verify, log)             unavailable)              or the lock is held)
#   4    DID NOT RUN (lock held)         a removal FAILED          a removal FAILED
#   5    OVER BOUND (dry-run only)       BELOW THE FREE FLOOR      —
#   7    DEFERRED (a live tool holds     —                         —
#        the cache; nothing acted on)
#
#   reap-runner-cache.sh and reap-git-packs.sh share this table's MEANINGS but not its spellings:
#   `reap-git-packs.sh` emits 7 for "a live git writer is active in a repo that HAS work" (a deferral,
#   the routine state of a busy cell) and 3 for an unreadable census / a refused headroom gate, so its
#   7 is mapped to DEFERRED (6) and nothing else is widened.
#
# So 4 means the OPPOSITE in the cache owner to what it means in the other two, and only the cache
# owner has genuinely benign non-zero outcomes. Mapping is therefore per class:
#   * uv 4 (did not run) and uv 7 (deferred) -> 6 DEFERRED. Both mean "ran, declined, claimed
#     nothing", which is the routine state of a busy cell (#2036).
#   * 4 for venv/worktree -> 4, "a removal FAILED".
#   * 3 for ALL THREE -> 3, RED. A fail-closed delegate has not done the work; making it green is the
#     inert-enforcer false PASS (measured: a box whose `ps` probe is missing would report a green
#     hourly venv reaper while reaping nothing, forever).
#   * 5 survives for every class (#2156); it is ranked with 3 at the pass level when APPLYING.
#   * anything else (2/124/126/127/…) -> 3: it could not run as asked.
delegate_rc() { # delegate_rc <class> <delegate-exit>
    case "$2" in
        0) printf '0' ;;
        5) printf '5' ;;
        4) case "$1" in uv) printf '6' ;; *) printf '4' ;; esac ;;
        7) case "$1" in uv|git-pack) printf '6' ;; *) printf '3' ;; esac ;;
        *) printf '3' ;;
    esac
}

# note_for <delegate> <rc> [family] — the record's `detail`, which is what a supervisor prints when
# ok=0. It must NAME the condition: "exited 5" leaves the reader to look up a table, "below its stated
# floor" does not. ⛔ THE FAMILY MATTERS BECAUSE THE DELEGATES' VOCABULARIES DISAGREE: in the uv family
# exit 4 is "another pass holds the lock" (benign, and routine — orch-loop.sh takes the same lock
# hourly), while in venv/worktree it is "a removal FAILED"; and in the worktree family exit 3 is
# "lock held" (benign) while in the others it is fail-closed. Each owner's header states its own
# mapping and forbids applying a sibling's.
note_for() { # note_for <delegate> <rc> [family]
    # ⛔ THE DELEGATE'S OWN CODE COMES FIRST, ALWAYS. `detail=` is what a supervisor prints when ok=0,
    # and the first thing a reader needs is WHICH code the owner returned — the pass's mapped code is in
    # `rc=`, one field up, and the two must never be confused. The words after the em dash are the
    # remedy, and they are per-FAMILY because the owners' vocabularies genuinely disagree.
    case "$2" in
        0) return 0 ;;
        5) if is_dry; then printf '%s exited 5 — it reports work it would do' "$1"
           else printf "%s exited 5 — it ended BELOW its owner's stated floor (apply mode: the box is still short)" "$1"; fi ;;
        4) case "${3:-}" in
               uv) printf '%s exited 4 — it did not run: another pass holds the lock' "$1" ;;
               *)  printf '%s exited 4 — a removal FAILED' "$1" ;;
           esac ;;
        3) printf '%s exited 3 — it FAILED CLOSED (could not do the work; see its log)' "$1" ;;
        7) case "${3:-}" in
               uv) printf '%s exited 7 — DEFERRED: a live tool holds the cache' "$1" ;;
               git-pack) printf '%s exited 7 — DEFERRED: a live git writer (index-pack/pack-objects/repack/gc/fetch-pack/…) is active in a repo that HAS work, so nothing was removed or repacked there' "$1" ;;
               *)  printf '%s exited %s' "$1" "$2" ;;
           esac ;;
        *) printf '%s exited %s' "$1" "$2" ;;
    esac
}

# _rc_rank <code> — the severity order in ONE place: 3 (fail-closed) > 4 (a removal FAILED) >
# 6 (a delegate deferred) > 5 (over bound) > 0 (ok). Written as ranks rather than a case lattice so
# adding a code cannot silently fall through an arm nobody re-read (#2156) — and the catch-all ranks
# an UNRECOGNISED code as the MOST severe, never as ok: an unnamed value must never be read as
# success (the fleet's allow-list polarity rule).
_rc_rank() {
    case "$1" in
        0) printf '0' ;;
        5) printf '1' ;;
        6) printf '2' ;;
        4) printf '3' ;;
        3) printf '4' ;;
        *) printf '4' ;;
    esac
}

# worst_rc <current> <incoming> — the pass keeps the most severe class code, so one repo's failure
# cannot be masked by another repo's success, and a DEFERRAL in one repo cannot mask a REMOVAL FAILURE
# in another.
worst_rc() {
    local cur="${1:-0}" new="${2:-0}"
    if [ "$(_rc_rank "$new")" -gt "$(_rc_rank "$cur")" ]; then printf '%s' "$new"
    else printf '%s' "$cur"; fi
}

# to_mb <token> — "6156KB" / "2048MB" / "1.5GB" -> MiB as an integer. Empty when unparseable, so a
# future format change is a MISSING number rather than a wrong one.
to_mb() {
    local t="$1" n
    case "$t" in
        *KB) n="${t%KB}"; case "$n" in ''|*[!0-9]*) return 1 ;; esac; printf '%s' "$(( n / 1024 ))" ;;
        *MB) n="${t%MB}"; case "$n" in ''|*[!0-9]*) return 1 ;; esac; printf '%s' "$n" ;;
        *GB) n="${t%GB}"; case "$n" in ''|*[!0-9]*) return 1 ;; esac; printf '%s' "$(( n * 1024 ))" ;;
        *) return 1 ;;
    esac
}

# ── class: uv (machine-global package caches, bounded by SIZE) ──────────────────────────────────
reap_uv() {
    local before after delta path would count=0 cands="" line size bound
    if [ -z "$CACHE_REAPER_PATH" ]; then
        log_line "disk-reaper: ⛔ class=uv FAIL-CLOSED — pi-cache-reap.sh not found (looked at \$CACHE_REAPER, \$HOME/.pi/agent/scripts, and beside this script)"
        NOTE_UV="pi-cache-reap.sh not found"; RC_UV=3; MISCONFIG="${MISCONFIG}${MISCONFIG:+, }uv-delegate-missing"
        # It did not RUN: `WANT_*=0` makes the record say `not-run` (not a measured zero), the verdict
        # says `misconfigured` (not `refused` — that word is for a delegate that RAN and said no), and
        # `DF_*_OK` stays 1 so the detail does not blame `df` for a class that never ran.
        WANT_UV=0; VERDICT_UV="misconfigured"; DF_UV_OK=1; return 3
    fi
    # WHERE the cache is, and WHAT the bound is, come from the owner (`--print-config`), never from a
    # second copy of the paths here — the uv cache honours XDG_CACHE_HOME and a tuned bound must not
    # be described by a different policy than the one enforced.
    path="$(tb_timeout 60 bash "$CACHE_REAPER_PATH" --print-config 2>/dev/null | sed -n 's/^cache=uv://p' | head -1)"
    # ⛔ THE FALLBACK MUST NAME THE SAME DIRECTORY THE OWNER USES. It used to fall back to
    # `$HOME/.cache/uv` only, while `pi-cache-reap.sh` honours `UV_CACHE_DIR` AND `XDG_CACHE_HOME` — so on
    # a box with either set, the `df` reading was taken on a DIFFERENT filesystem than the one reclaimed
    # and `freed_mb_uv` was attributed to the wrong mount (accounting only: no delete path).
    [ -n "$path" ] || path="${UV_CACHE_DIR:-${XDG_CACHE_HOME:-$HOME/.cache}/uv}"
    before="$(free_kb_for_path "$path")"
    run_class bash "$CACHE_REAPER_PATH" "$(mode_flag)"
    RC_UV="$CLASS_RC"
    # ⛔ 4 IN THE uv FAMILY IS NOT "a removal FAILED" (#2156 review). pi-cache-reap.sh's own contract
    # (its header, and its `*) exit 4` arm) says 4 = "did not run: another pass holds the lock" — a
    # BENIGN skip that happens routinely, because the controller's own hourly cache pass takes the
    # same lock. Mapping it to removal-failed put the unit RED on a healthy box: the exact #2036 shape,
    # reintroduced for the one class that shares its lock with the controller. Normalise it to 6 (the
    # delegate did not do its job — visible in the record, not a human-needed failure) and keep the
    # RAW code for the detail line, which is where "lock held" must be said in words.
    UV_RAW_RC="$CLASS_RC"
    # Every delegate code enters through delegate_rc, so uv's 4 (did not run) and 7 (deferred) become
    # 6 DEFERRED — "ran, declined, claimed nothing" — while its 3 stays 3 (RED).
    RC_UV="$(delegate_rc uv "$UV_RAW_RC")"
    after="$(free_kb_for_path "$path")"
    delta=""
    if [ -n "$before" ] && [ -n "$after" ]; then
        # RAW kept for the report: a negative or zero delta is CLAMPED to 0 for the status line, and the
        # unclamped figure is printed beside it — a clamp that cannot be audited is indistinguishable
        # from a measurement that never happened (the doc claimed this before the code did it).
        DF_UV_OK=1
        RAW_UV=$(( (after - before) / 1024 ))
        delta="$RAW_UV"; [ "$delta" -lt 0 ] && delta=0
        # A dry-run removed nothing: whatever df moved belongs to a concurrent writer, not to us.
        if is_dry; then FREED_UV=0; else FREED_UV="$delta"; fi
    else
        DF_UV_OK=0
    fi
    # Per-candidate would-free, from the owner's own dry-run line. Pulled out rather than recomputed:
    # "size minus bound" is the OWNER's rule, and a second implementation could disagree with it.
    while IFS= read -r line; do
        case "$line" in
            *"DRY-RUN uv "*">"*"bound"*)
                # The owner prints `<class> <path> <size> > <bound> bound ...` and the UNIT VARIES
                # (KB under 10 MB, measured: "6156KB > 1MB"). Read the tokens around `>` and convert,
                # so a small cache cannot silently drop out of the byte report.
                size="$(printf '%s' "$line" | awk '{for(i=1;i<=NF;i++) if ($i==">") {print $(i-1); exit}}')"
                bound="$(printf '%s' "$line" | awk '{for(i=1;i<=NF;i++) if ($i==">") {print $(i+1); exit}}')"
                size="$(to_mb "$size")" || continue
                bound="$(to_mb "$bound")" || continue
                count=$((count + 1)); WOULD_UV=$((WOULD_UV + size - bound))
                cands="${cands}${cands:+
}disk-reaper: WOULD-PRUNE class=uv ${size}MB -> ${bound}MB bound  ${path}"
                ;;
        esac
    done <<<"$CLASS_OUT"
    # rc 5 in dry-run means "over bound" — that is still WORK PRESENT, even when the owner printed no
    # row this pass. Counting it keeps a parse miss from becoming verdict 0.
    if is_dry && [ "$count" -eq 0 ] && [ "$RC_UV" = 5 ]; then
        count=1; cands="${cands}${cands:+
}disk-reaper: WOULD-PRUNE class=uv (? bytes — owner reported over-bound but printed no sized row) ${path}"
    fi
    CAND_UV="$count"
    VERDICT_UV="$(class_verdict "$RC_UV")"
    # ⛔ A COUNT IS OUR MEASUREMENT ONLY WHERE WE MADE ONE. In a DRY pass it is the number of
    # `DRY-RUN uv <path> <size> > <bound>` rows the owner printed, and any of its own per-cache lines
    # (over-bound, under-bound or absent) proves it ENUMERATED. A refusal prints none, and an APPLY
    # pass has no rows to count and no tally to lift — both are `?`, never the initialised 0.
    if is_dry && grep -qE '^pi-cache-reap: (DRY-RUN )?uv ' <<<"$CLASS_OUT"; then HAVE_UV_CAND=1; fi
    # A class that did not finish ok must say so in the record's `detail`, or the supervisor prints
    # `ok=0 detail=ok` — a self-contradicting line is worse than no line.
    [ "$RC_UV" = 0 ] || NOTE_UV="${NOTE_UV:-$(note_for pi-cache-reap.sh "$UV_RAW_RC" uv)}"
    log_line "$CLASS_OUT"
    [ -n "$cands" ] && log_line "$cands"
    if is_dry; then
        log_line "disk-reaper: class=uv rc=$RC_UV verdict=$(class_verdict "$RC_UV") mode=dry-run candidates=$(_tally_num "$HAVE_UV_CAND" "$CAND_UV") would_free_du=${WOULD_UV}MB (du estimate — over-counts blocks shared with the cache ONLY where this box shares them; measure with ${SELF_DIR:+$SELF_DIR/}worktree-disk-probe.sh) freed_df=0MB"
    else
        if [ "${DF_UV_OK:-0}" = 1 ]; then
            log_line "disk-reaper: class=uv rc=$RC_UV verdict=$(class_verdict "$RC_UV") mode=apply freed_df=${FREED_UV}MB df_raw=${RAW_UV}MB (df delta on $path)"
        else
            log_line "disk-reaper: class=uv rc=$RC_UV verdict=$(class_verdict "$RC_UV") mode=apply freed_df=unmeasured df_raw=? (df could not answer — this is NOT a measured zero)"
        fi
    fi
    return 0
}

# ── repos for the two per-worktree classes ──────────────────────────────────────────────────────
# An EMPTY repo list is a fail-closed condition for these classes, not a no-op: a venv/worktree pass
# that scans nothing looks identical to a clean box.
resolve_repos() {
    local r list="" seen=" " _g="" _rc=0
    REPOS=""
    list="$REPOS_ARG"
    [ -n "$list" ] || list="$(printf '%s\n' "${DISK_REAPER_REPOS:-}" | tr ':' '\n')"
    if [ -z "$list" ]; then
        # The documented candidates: the fleet exports some of these (the cell supervisor exports
        # REPO; a laptop shell exports TORTOISE_REPO/AGENT_INFRA_PATH).
        list="$(printf '%s\n' "${REPO:-}" "${TORTOISE_REPO:-}" "${AGENT_INFRA_PATH:-}")"
    fi
    while IFS= read -r r; do
        [ -n "$r" ] || continue
        case "$seen" in *" $r "*) continue ;; esac
        seen="$seen$r "
        # ⛔ BOUNDED, LIKE EVERY OTHER PROBE THIS FILE MAKES. A bare `git` on a repo whose `.git` sits on a
        # dead or hung mount blocks the pass WHILE IT HOLDS THE LOCK: the hour's reap never happens, the
        # lock ages out, a contender breaks it, and two passes credit each other's `df` deltas.
        # ⛔ AND QUOTE GIT'S OWN LINE, NEVER ASSERT A CAUSE — the SAME rule the installer applies in its
        # resolve_repos (scripts/install-disk-reaper-timer.sh), because the two are one concept and used
        # to differ (#2159 review: the installer was fixed, this hourly copy kept the old diagnostic).
        # `rev-parse --git-dir` fails for MANY reasons: a vanished checkout, `chmod 000`, and the fleet's
        # dominant shape, `fatal: detected dubious ownership in repository at …` (a checkout owned by a
        # different uid). Stamping all of them "not a git checkout" sends the operator after the one
        # cause that cannot explain the fault — and suppresses the datum that would. This is the line the
        # 2026-10-30 incident's hourly log carried, so the fix belongs here too, not only in the installer.
        # `2>&1 >/dev/null`: stderr duplicates onto the capture pipe BEFORE stdout is discarded, so git's
        # ERROR is captured and its stdout (the `--git-dir` answer, which this function never reads) is not.
        _rc=0
        _g="$(tb_timeout "${GIT_TIMEOUT:-$DU_TIMEOUT}" git -C "$r" rev-parse --git-dir 2>&1 >/dev/null)" || _rc=$?
        if [ "$_rc" -ne 0 ]; then
            # An explicit --repo is the operator's assertion, so a rejected one must be named (the
            # same rule find_delegate applies to a set-but-missing delegate override).
            if [ "$_rc" = "124" ]; then
                # 124 is the BOUND firing, not git's answer: a dead or hung mount times out with an
                # EMPTY stderr, and rendering that as "git gave no message" would hide the one fact
                # this pass does know about it. Named as itself, like every other bounded probe here.
                log_line "disk-reaper: WARNING: ignoring '$r' — the git probe did not finish within ${GIT_TIMEOUT:-$DU_TIMEOUT}s (a dead or hung mount), so a class cannot scan it"
            else
                # `${_g:-…}` guards the empty-stderr shape (a silent git exits non-zero and says
                # nothing): an empty "(...)" would name no datum at all, so say so explicitly.
                log_line "disk-reaper: WARNING: ignoring '$r' — git cannot use it here ($(printf '%s' "${_g:-<git gave no message>}" | head -1)), so a class cannot scan it"
            fi
            continue
        fi
        REPOS="${REPOS}${REPOS:+
}$r"
    done <<<"$list"
    [ -n "$REPOS" ]
}

# ── class: venv (per-worktree .venv of a lane that is GONE) ──────────────────────────────────────
# Byte counts: the owner prints a size on every row it classifies; the entry point lifts those and
# labels them as the owner does, and states WHEN it over-counts: only where blocks are shared with
# the cache — a PER-MACHINE property (#1851 falsified the universal hardlink claim; measure it with
# scripts/worktree-disk-probe.sh rather than inferring it).
reap_venv() {
    local before after delta repo out rc count all_c=0 cands="" rows="" freed=0 raw=0 b a d MEASURED=1
    # ⛔ SUMMED PER REPO, like the worktree arm. The owner prints ONE `venvs_found= …` line per repo it
    # is handed, so reading the first match after the loop reported the FIRST repo's numbers as the
    # class's — on a two-repo cell with `found=1` and `found=5` the record said `classified_venv=1`
    # beside five more venvs, and `candidates_venv=0` stayed reachable whenever the first repo was
    # clean (the structural zero this lift exists to remove, one configuration away).
    local sum_v_classified=0 sum_v_cand=0 sum_v_pres=0 have_venv_tally=0 _vsum="" _vn2="" _vf="" _vr=""
    local venv_repos=0 venv_tally_repos=0
    if [ -z "$VENV_REAPER_PATH" ]; then
        log_line "disk-reaper: ⛔ class=venv FAIL-CLOSED — reap-lane-venvs.sh not found (agent-infra PR #1949 owns this policy)"
        NOTE_VENV="reap-lane-venvs.sh not found"; RC_VENV=3; MISCONFIG="${MISCONFIG}${MISCONFIG:+, }venv-delegate-missing"
        WANT_VENV=0; VERDICT_VENV="misconfigured"; DF_VENV_OK=1; return 3
    fi
    if ! resolve_repos; then
        log_line "disk-reaper: ⛔ class=venv FAIL-CLOSED — no repo to scan (pass --repo PATH, or set DISK_REAPER_REPOS); a class that scans nothing is NOT a pass"
        NOTE_VENV="no repo to scan"; RC_VENV=3; MISCONFIG="${MISCONFIG}${MISCONFIG:+, }venv-no-repo"
        WANT_VENV=0; VERDICT_VENV="misconfigured"; DF_VENV_OK=1; return 3
    fi
    # df is measured PER REPO: --repo may name paths on different filesystems, and the first repo's
    # delta would then report 0MB for gigabytes removed from another mount.
    while IFS= read -r repo; do
        [ -n "$repo" ] || continue
        b="$(free_kb_for_path "$repo")"
        venv_repos=$((venv_repos + 1))
        run_class bash "$VENV_REAPER_PATH" --gc --repo "$repo" --min-age "$VENV_MIN_AGE" "$(mode_flag)"
        out="$CLASS_OUT"; rc="$CLASS_RC"
        a="$(free_kb_for_path "$repo")"
        if [ -n "$b" ] && [ -n "$a" ]; then
            d=$(( (a - b) / 1024 )); raw=$((raw + d)); [ "$d" -lt 0 ] && d=0; freed=$((freed + d))
        else
            MEASURED=0
        fi
        log_line "$out"
        rows="${rows}${rows:+$'\n'}$out"
        # This repo's own tally. A non-numeric or absent field is "no answer", never 0: the caller
        # keeps the fallback and `detail=` still says the class did not finish.
        _vsum="$(printf '%s\n' "$out" | grep -m1 'venvs_found=' || true)"
        if [ -n "$_vsum" ]; then
            # ⛔ THE TALLY IS ANSWERED ONLY IF ITS CORE COUNT PARSES. `venvs_found=` was set as
            # "answered" before any field was read, so a TRUNCATED delegate stdout (a process dying
            # mid-line) left every sum at 0 while coverage claimed the repo had answered — an invented
            # `classified=0` presented as full coverage, which is the class this PR exists to remove.
            _vf="$(kv_field "$_vsum" venvs_found)"
            _vr="$(kv_field "$_vsum" reapable)"
            # ⛔ ANSWERED ONLY IF **BOTH** CORE COUNTERS PARSE — `venvs_found` AND `reapable`. The flag
            # was set on `venvs_found=` alone and `reapable` (the field the CANDIDATE count comes from)
            # was parsed opportunistically, so a line truncated after `venvs_found=`, or one with
            # `reapable=` absent/malformed, claimed an answer while `sum_v_cand` stayed 0. That ALSO
            # suppressed the row-count fallback below (`[ "$have_venv_tally" = 1 ] || CAND_VENV="$all_c"`),
            # so the REAP rows the pass had just scanned were discarded and the record read
            # `classified=3 candidates=0 tally=1/1` — "three classified, nothing to do, fully covered".
            # Same predicate, same reason, as the worktree arm's `case "${f_classified:-x}…"`.
            # ⛔ `${_vf:-x}` per field, not a bare concatenation: an EMPTY field concatenates away, so
            # `venvs_found=3` with `reapable` ABSENT would read as "all digits".
            case "${_vf:-x}${_vr:-x}" in
                ''|*[!0-9]*) : ;;
                *) have_venv_tally=1
                   venv_tally_repos=$((venv_tally_repos + 1))
                   sum_v_classified=$((sum_v_classified + _vf))
                   sum_v_cand=$((sum_v_cand + _vr)) ;;
            esac
            _vn2="$(kv_field "$_vsum" kept)";          case "$_vn2" in ''|*[!0-9]*) : ;; *) sum_v_pres=$((sum_v_pres + _vn2)) ;; esac
            _vn2="$(kv_field "$_vsum" recheck_kept)";  case "$_vn2" in ''|*[!0-9]*) : ;; *) sum_v_pres=$((sum_v_pres + _vn2)) ;; esac
        fi
        RC_VENV="$(worst_rc "$RC_VENV" "$(delegate_rc venv "$rc")")"
        # ⛔ APPEND, DO NOT FIRST-WIN. With two repos, a deferral in one and a removal failure in the
        # other must BOTH be named or `detail=` contradicts `rc=` (it named one code on a pass that
        # exited for another). One entry per DISTINCT code — the match is DELIMITED, so `exited 12`
        # cannot swallow `exited 1` — and the entry leads with the DELEGATE's own code (note_for).
        if [ "$rc" -gt 0 ]; then
            _vn="$(note_for reap-lane-venvs.sh "$rc" venv)"
            case "; $NOTE_VENV;" in *"; $_vn;"*) : ;; *) NOTE_VENV="${NOTE_VENV}${NOTE_VENV:+; }$_vn" ;; esac
        fi
    done <<<"$REPOS"
    VERDICT_VENV="$(class_verdict "$RC_VENV")"
    DF_VENV_OK="$MEASURED"; RAW_VENV="$raw"
    if is_dry; then FREED_VENV=0; else FREED_VENV="$freed"; fi
    # ── The owner's OWN tally answers "how many, and why kept" in BOTH modes ────────────────────────
    # `reap-lane-venvs.sh` already prints `venvs_found= reapable= reaped= kept= recheck_kept= failed=`
    # on one line PER REPO. Reading it is what makes an ARMED pass report a real candidate count: the
    # `REAP`-row scan below can only run in a dry pass (an armed pass's rows already happened), so
    # `candidates_venv` used to be a structural 0 on every armed pass — the same defect the worktree
    # arm's SUMMARY lift fixes, in the sibling class (#4529).
    if [ "$have_venv_tally" = 1 ] && { [ "$venv_repos" -gt 0 ] && [ "$venv_tally_repos" = "$venv_repos" ]; }; then
        CLASSIFIED_VENV="$sum_v_classified"
        CAND_VENV="$sum_v_cand"
        PRESERVED_VENV="$sum_v_pres"
        VENV_FULL_COVER=1
    fi
    # Published for the pass record, which cannot see this function is locals — the record used to
    # print these three raw, so `--only uv` wrote `verdict_venv=not-run` beside `classified_venv=0`
    # (a self-contradicting record) and a delegate that answered nothing wrote three measured zeros.
    HAVE_VENV_TALLY="$VENV_FULL_COVER"
    # ⛔ A HALF-ANSWERED CLASS IS NOT AN ANSWERED ONE: with N repos, `have_*_tally` is set by ANY repo,
    # so one delegate dying after printing made the class total an undercount that looked complete.
    # The coverage is published so the record can say `tally_venv=<answered>/<scanned>`.
    # ⛔ AND A PARTIAL SUM IS A LOWER BOUND, NOT A MEASUREMENT OF THE CLASS — `have_venv_tally` is a
    # CLASS-level "SOME repo answered" flag while the three counts above are class TOTALS. Measured on a
    # two-repo dry pass where repo A answered `reapable=0` and repo B's line was truncated after one
    # `REAP` row: the class line printed `candidates=0` beside `would_free_du=12MB` and the named
    # candidate, and the record said `candidates_venv=0 tally_venv=1/2` — a candidate the pass SCANNED,
    # reported as a measured zero. (The previous round fixed this per REPO and left it broken per
    # CLASS.) FULL coverage — every scanned repo answered — is what makes the sum an answer.
    VENV_TALLY_COVER="${venv_tally_repos}/${venv_repos}"
    # Same rule as the worktree arm: in a DRY pass the candidate count is OUR scan of the delegate
    # REAP rows, so classification output makes it answerable even without a tally; a refusal does not.
    HAVE_VENV_CAND="$VENV_FULL_COVER"
    if is_dry && grep -qE '^(REAP|KEEP|SUMMARY) ' <<<"$rows"; then HAVE_VENV_CAND=1; fi
    # Candidate rows are the owner's `REAP <reason> <N>MB <path>` lines; they carry the SIZE, which the
    # tally does not, so the row scan still runs in a dry pass for the byte estimate and the detail list.
    if is_dry; then
        while IFS= read -r line; do
            case "$line" in
                "REAP "*)
                    count="$(printf '%s' "$line" | awk '{for(i=1;i<=NF;i++) if ($i ~ /^[0-9]+MB$/) {print $i; exit}}')"
                    # The owner's row is `REAP <reason> <size>  <path>` with PADDING, so `$NF` truncated a
                    # path containing a space and the report then named a directory that does not exist
                    # (the worktree arm had the same defect). The path is the REMAINDER of the line after
                    # the verb, the reason and the size.
                    path="$(printf '%s' "$line" | sed -E 's/^ *REAP +[^ ]+ +[^ ]+ +//')"
                    count="${count%MB}"
                    # ⛔ A CANDIDATE IS A CANDIDATE EVEN WHEN ITS BYTES COULD NOT BE MEASURED. The owner
                    # prints `REAP dead-lane  ?  <path>` whenever its own `du` fails; `continue`-ing on a
                    # non-numeric size dropped the row entirely, so a class with a reapable env reported
                    # `candidates=0 ok=1 detail=ok` — the unmeasured-reads-as-nothing false PASS the
                    # worktree arm below already avoids. Count it and say the bytes are unknown.
                    all_c=$((all_c + 1))
                    case "$count" in
                        ''|*[!0-9]*)
                            cands="${cands}${cands:+
}disk-reaper: WOULD-REMOVE class=venv (? bytes unmeasured — the owner could not size it) ${path}/.venv" ;;
                        *)
                            WOULD_VENV=$((WOULD_VENV + count))
                            cands="${cands}${cands:+
}disk-reaper: WOULD-REMOVE class=venv ${count}MB ${path}/.venv (du estimate — over-counts blocks shared with the cache ONLY where this box shares them; measure with ${SELF_DIR:+$SELF_DIR/}worktree-disk-probe.sh)" ;;
                    esac
                    ;;
            esac
        done <<<"$rows"
        # The owner's `reapable=` wins when it ANSWERED EVERY REPO; the row count is the fallback for an
        # owner too old to print a tally, for a PARTIAL answer, and for a row the owner sized as `?`
        # (which the scan handles). Never the partial sum: it is a lower bound, and printing it here
        # suppressed this fallback and reported a scanned candidate as `0`.
        [ "$VENV_FULL_COVER" = 1 ] || CAND_VENV="$all_c"
        [ -n "$cands" ] && log_line "$cands"
        log_line "disk-reaper: class=venv rc=$RC_VENV verdict=$(class_verdict "$RC_VENV") mode=dry-run candidates=$(_tally_num "$HAVE_VENV_CAND" "$CAND_VENV") would_free_du=${WOULD_VENV}MB (du estimate) freed_df=0MB"
    else
        # ⛔ `candidates=` IS NOT OURS TO ASSUME IN AN ARMED PASS. It is the delegate's own `reapable=`
        # (the armed pass already performed its `REAP` rows, so no row scan exists to fall back on),
        # and a delegate that printed nothing left the initialised 0 to print as a MEASURED zero —
        # beside a record that correctly said `?` (a review cycle caught the two surfaces disagreeing).
        if [ "${DF_VENV_OK:-0}" = 1 ]; then
            log_line "disk-reaper: class=venv rc=$RC_VENV verdict=$(class_verdict "$RC_VENV") mode=apply candidates=$(_tally_num "$HAVE_VENV_CAND" "$CAND_VENV") freed_df=${FREED_VENV}MB df_raw=${RAW_VENV}MB (df delta)"
        else
            log_line "disk-reaper: class=venv rc=$RC_VENV verdict=$(class_verdict "$RC_VENV") mode=apply candidates=$(_tally_num "$HAVE_VENV_CAND" "$CAND_VENV") freed_df=unmeasured df_raw=? (df could not answer — this is NOT a measured zero)"
        fi
    fi
    return 0
}

# ── class: worktree, SECOND arm — abandoned scratch worktrees (#2542) ───────────────────────────
# WHY THE CLASS HAS TWO OWNERS. `pi-reap-worktrees.sh` answers "is this REGISTERED checkout finished?"
# — clean, reachable, no open PR, aged by its HEAD commit. On 2026-10-24 that policy reclaimed nothing
# while ~120 directories under `/tmp` held 12.3 GB across three cells: they are linked worktrees of
# lanes that DIED, so their HEAD is young, their tree is dirty, and the 7-day floor never lets go.
# The owner's measured predicate for that population is different, and it is not a weakening of #1095:
#   age > 180 min AND no live process's cwd/exe resolves inside it (plus the pin / argv / live arms).
# `scripts/reap-abandoned-worktrees.sh` owns that rule. This arm only runs it, per scratch root, and
# folds its `df` delta into the worktree class — the entry point still owns no delete rule of its own.
#
# ⛔ IT IS A SEPARATE OWNER, NOT A RULE IN HERE. Adding the predicate to this file would make the
# entry point a fourth copy of a deletion policy, which is precisely what the #2032 consolidation
# exists to prevent (see the header). It also means the arm's fail-closed behaviour (an unreadable
# process list -> exit 3, nothing reaped, `SKIP reason=census-unreadable`) is owned and tested where
# the deletion is, not re-derived here.
#
# ⛔ THE PIN AND THE LIVE-CONTROLLER ARMS ARE THE OWNER'S (its `--print-config` says where it will
# sweep; `pinned()` / `lp_path_named()` inside it say what it will not touch). This function only
# accounts: per root, a `df` reading before and after, never a `du` sum.
reap_abandoned_arm() {
    local roots root b a d out rc _r _root_rem
    AW_FREED=0; AW_RAW=0; AW_MEASURED=1; AW_OUT=""; AW_NOTE=""; AW_REAPED=0; AW_SETUP_FAIL=0
    if [ -z "$ABANDONED_WT_REAPER_PATH" ]; then
        log_line "disk-reaper: ⛔ class=worktree arm=abandoned FAIL-CLOSED — reap-abandoned-worktrees.sh not found (looked at \$ABANDONED_WT_REAPER, \$HOME/.pi/agent/scripts, and beside this script)"
        AW_NOTE="abandoned-worktree owner missing"
        # ⛔ SET, or the `misconfigured` verdict this arm exists for never happens (the guard read a
        # variable nothing assigned and the record still said `fail-closed` — "the delegate RAN").
        AW_SETUP_FAIL=1
        RC_WT="$(worst_rc "$RC_WT" 3)"
        MISCONFIG="${MISCONFIG}${MISCONFIG:+, }abandoned-worktree-delegate-missing"
        return 0
    fi
    # WHERE it will sweep comes from the owner, never from a second copy of the default here.
    roots="$(tb_timeout 60 bash "$ABANDONED_WT_REAPER_PATH" --print-config 2>/dev/null | sed -n 's/^roots=//p' | head -1)"
    [ -n "$roots" ] || roots="${REAP_AW_ROOTS:-/tmp}"
    while IFS= read -r root; do
        [ -n "$root" ] || continue
        b="$(free_kb_for_path "$root")"
        # `--aged-minutes` is the owner's dial; DISK_REAPER_ABANDONED_MINUTES is the operator's seam.
        # ⛔ `--include-gitless` IS THE SCOPE FIX (#3278), not a new arm: without it this delegate
        # enumerates ONLY dirs whose `.git` is a FILE, and a `/tmp/<name>` scratch tree with no `.git`
        # is invisible to every class the hourly pass runs. Measured on cell-3: 453 such trees /
        # 4,594 MB, while the box reached 0 bytes free. DISK_REAPER_GITLESS=0 is the off-switch.
        local _gitless_flag="--include-gitless"
        [ "${DISK_REAPER_GITLESS:-1}" = 0 ] && _gitless_flag=""
        run_class bash "$ABANDONED_WT_REAPER_PATH" "$(mode_flag)" --root "$root" \
                  --aged-minutes "${DISK_REAPER_ABANDONED_MINUTES:-180}" $_gitless_flag
        out="$CLASS_OUT"; rc="$CLASS_RC"
        a="$(free_kb_for_path "$root")"
        # ⛔ PER ROOT. The "removed nothing ⇒ not our delta" rule used to be applied to the SUM across
        # roots, so a root whose delegate reaped nothing had its foreign delta credited as long as any
        # OTHER root reaped something (measured: a stub reporting reaped=1 for r1 and 0 for r2 gave
        # `freed_df=63MB detail=ok` for a pass that removed nothing in r2). A delta belongs to the root
        # that produced it, and only when THAT root's own ledger says it removed something.
        _root_rem="$(sed -n 's/.* reaped=\([0-9][0-9]*\) .*/\1/p' <<<"$out" | head -1)"
        case "${_root_rem:-}" in ''|*[!0-9]*) _root_rem=0 ;; esac
        if [ -n "$b" ] && [ -n "$a" ]; then
            d=$(( (a - b) / 1024 )); AW_RAW=$((AW_RAW + d))
            if [ "$_root_rem" -gt 0 ]; then
                [ "$d" -lt 0 ] && d=0; AW_FREED=$((AW_FREED + d))
            fi
        else
            AW_MEASURED=0
        fi
        _r="$(sed -n 's/.* reaped=\([0-9][0-9]*\) .*/\1/p' <<<"$out" | head -1)"
        case "${_r:-}" in ''|*[!0-9]*) _r=0 ;; esac
        AW_REAPED=$((AW_REAPED + _r))
        log_line "$out"
        AW_OUT="${AW_OUT}${AW_OUT:+$'\n'}$out"
        RC_WT="$(worst_rc "$RC_WT" "$(delegate_rc worktree "$rc")")"
        if [ "$rc" -gt 0 ]; then
            # APPENDED, like the venv and registered arms: with two scratch roots an assignment left
            # only the LAST root's failure in `detail=`, so the first failure vanished from the record.
            _an="$(note_for reap-abandoned-worktrees.sh "$rc" worktree)"
            case "; ${AW_NOTE:-};" in *"; $_an;"*) : ;; *) AW_NOTE="${AW_NOTE}${AW_NOTE:+; }$_an" ;; esac
        fi
    done <<<"$(printf '%s\n' "$roots" | tr ':' '\n')"
    # ⛔ NOTHING REMOVED MEANS THE DELTA IS NOT OURS. Measured on cell-3: a pass that removed no
    # candidate still printed `freed_df=44MB`, because another lane happened to free 44 MB inside the
    # window — credit taken for someone else's work. That is the same false credit `df`-instead-of-`du`
    # was adopted to stop, arriving through the other door. The observation is still reported, AS an
    # observation (df_raw), and named in the note.
    if [ "$AW_REAPED" = 0 ] && ! is_dry; then
        if [ "$AW_RAW" != 0 ]; then
            AW_NOTE="${AW_NOTE}${AW_NOTE:+; }nothing removed: the ${AW_RAW}MB df change belongs to another process (not attributed)"
        fi
        AW_FREED=0
    fi
    if [ -n "$AW_NOTE" ]; then
        case "; $NOTE_WT;" in *"; $AW_NOTE;"*) : ;; *) NOTE_WT="${NOTE_WT}${NOTE_WT:+; }$AW_NOTE" ;; esac
    fi
    return 0
}

# ── class: worktree, THIRD arm — LANDED trees inside a repo's own `.worktrees` (#4194) ─────────────
# WHY THE CLASS NEEDS A THIRD OWNER. `pi-reap-worktrees.sh` decides a registered checkout by asking the
# PR surface (`gh pr list`), and `reap-abandoned-worktrees.sh` decides a scratch tree by asking whether
# anything is live in it — neither can decide a row whose safety needs no PR surface at all. #4194
# measured the cost on cmux: `--repo /home/cmux/agent-infra` aborted the WHOLE repo on
# `reason=gh-timeout(rc=124)` (correctly, #2443: an unknown PR state is never read as "no open PR")
# while three trees in that repo had a HEAD already on `origin/main` — provably safe, left in place, and
# 48.3 GB / 78 trees measured on pi-cell-4.
#
# ⛔ A THIRD OWNER, NOT A RULE IN HERE. `scripts/reap-landed-worktrees.sh` owns the predicate (clean +
# 0-ahead-and-ancestor of main + holder-free + not detached, each as a separately addressable
# `# >>> GUARD:` block its own suite deletes one at a time), the fail-closed arms (unreadable census /
# unresolvable main → exit 3, nothing reaped), and the "never `--force`, never `git worktree prune`,
# never delete a ref" guarantees. This function only RUNS it per repo and folds its `df` delta in, so
# the entry point still owns no delete rule of its own — the same separation #2032 and the abandoned arm
# above exist for. ⛔ AN ARM NOTHING INVOKES RECLAIMS NOTHING: the owner was merged without a caller,
# which would have reported `ok` forever while the trees stayed — the inert-enforcer false PASS.
#
# ⛔ IT IS REPO-SCOPED AND THEREFORE SURVIVES THE REGISTERED ARM'S FAILURE DIFFERENTLY. `REPOS` is what
# the registered arm resolved; when it could not run it CLEARS `REPOS` (its own fail-closed), so this
# arm has nothing in scope and says so in `detail=` rather than claiming a removal it did not make.
reap_landed_arm() {
    local repo b a d out rc _r _ln
    LW_FREED=0; LW_RAW=0; LW_MEASURED=1; LW_OUT=""; LW_NOTE=""; LW_REAPED=0; LW_SETUP_FAIL=0
    if [ -z "$LANDED_WT_REAPER_PATH" ]; then
        log_line "disk-reaper: ⛔ class=worktree arm=landed FAIL-CLOSED — reap-landed-worktrees.sh not found (looked at \$LANDED_WT_REAPER, \$HOME/.pi/agent/scripts, and beside this script)"
        LW_NOTE="landed-worktree owner missing"
        LW_SETUP_FAIL=1
        RC_WT="$(worst_rc "$RC_WT" 3)"
        MISCONFIG="${MISCONFIG}${MISCONFIG:+, }landed-worktree-delegate-missing"
        return 0
    fi
    if [ -z "$REPOS" ]; then
        # Not a failure of THIS arm (the registered arm records the missing repo as its own) — but it is
        # not an answer either, so it is named instead of being read as "nothing to do".
        LW_NOTE="landed-worktree arm: no repo in scope (the registered arm resolved none)"
        return 0
    fi
    while IFS= read -r repo; do
        [ -n "$repo" ] || continue
        b="$(free_kb_for_path "$repo")"
        run_class bash "$LANDED_WT_REAPER_PATH" "$(mode_flag)" --repo "$repo"
        out="$CLASS_OUT"; rc="$CLASS_RC"
        a="$(free_kb_for_path "$repo")"
        # ⛔ ATTRIBUTION COMES FROM THE OWNER'S OWN LEDGER (`REMOVED=<n>` on its pass-complete line),
        # never from the window's df change — the same rule both sibling arms carry (see the class-level
        # "nothing removed ⇒ not ours" below).
        _r="$(sed -n 's/.* REMOVED=\([0-9][0-9]*\) .*/\1/p' <<<"$out" | tail -1)"
        case "${_r:-}" in ''|*[!0-9]*) _r=0 ;; esac
        LW_REAPED=$((LW_REAPED + _r))
        if [ -n "$b" ] && [ -n "$a" ]; then
            d=$(( (a - b) / 1024 )); LW_RAW=$((LW_RAW + d))
            if [ "$_r" -gt 0 ]; then [ "$d" -lt 0 ] && d=0; LW_FREED=$((LW_FREED + d)); fi
        else
            LW_MEASURED=0
        fi
        log_line "$out"
        LW_OUT="${LW_OUT}${LW_OUT:+$'\n'}$out"
        RC_WT="$(worst_rc "$RC_WT" "$(delegate_rc worktree "$rc")")"
        if [ "$rc" -gt 0 ]; then
            _ln="$(note_for reap-landed-worktrees.sh "$rc" worktree)"
            case "; ${LW_NOTE:-};" in *"; $_ln;"*) : ;; *) LW_NOTE="${LW_NOTE}${LW_NOTE:+; }$_ln" ;; esac
        fi
    done <<<"$(printf '%s\n' "$REPOS" | tr ':' '\n')"
    if [ "$LW_REAPED" = 0 ] && ! is_dry; then
        if [ "$LW_RAW" != 0 ]; then
            LW_NOTE="${LW_NOTE}${LW_NOTE:+; }nothing removed by the landed arm: the ${LW_RAW}MB df change belongs to another process (not attributed)"
        fi
        LW_FREED=0
    fi
    if [ -n "$LW_NOTE" ]; then
        case "; $NOTE_WT;" in *"; $LW_NOTE;"*) : ;; *) NOTE_WT="${NOTE_WT}${NOTE_WT:+; }$LW_NOTE" ;; esac
    fi
    return 0
}

# ── class: worktree (clean + reachable + holder-free checkouts) ─────────────────────────────────
reap_worktree() {
    local before after delta repo out rc count all_c=0 cands="" rows="" path size freed=0 raw=0 b a d sweep_end swept why="" MEASURED=1 _skip="" SKIP_NOTE="" REPO_ARM_OK=1 _rem WT_REMOVED=0 delegate_rows=""
    # ⛔ NEITHER OF THESE IS A `return` ANY MORE (#2542). The class has TWO arms, and the abandoned
    # arm needs no repo and no registered-checkout policy: returning here made the class's ONLY working
    # arm skip itself on exactly the cell #2443 measured — the one with no `--repo`, where the disk
    # keeps filling and every repo-scoped class fails closed. The failure is still recorded (rc 3,
    # `cannot run: …`, verdict misconfigured); it just no longer takes the arm that CAN run with it.
    # The delegate's own tally, summed across repos. `reasons` is joined; a proof value that DIFFERS
    # between repos is reported as `mixed` rather than letting the last repo answer for all of them.
    local sum_classified=0 sum_preserved=0 sum_remove=0 sum_reasons="" sum_removed=0 sum_failed=0
    local sum_deferred=0 sum_late=0 proof="" prm="" dverdict="" f_classified f_preserved f_remove f_reasons _sum _n _v
    # have_tally separates the two UNANSWERABLE cases from a measured zero: the class never ran
    # (`not-run`), or it ran and its delegate printed no SUMMARY (`?`). Both are recorded, neither is
    # reported as 0 — a `classified=0` beside `verdict=not-run` is a self-contradicting record, and it
    # is exactly the shape that reads as "healthy, nothing to do" on a pass that produced no answer.
    local have_tally=0 REASON_ROWS="" wt_repos=0 wt_tally_repos=0 wt_reasons_repos=0 reasons_none_repos=0 sum_deferred_remove=0
    if [ -z "$WORKTREE_REAPER_PATH" ]; then
        log_line "disk-reaper: ⛔ class=worktree arm=registered FAIL-CLOSED — pi-reap-worktrees.sh not found (the abandoned arm still runs: it needs no repo)"
        NOTE_WT="pi-reap-worktrees.sh not found"; RC_WT=3; MISCONFIG="${MISCONFIG}${MISCONFIG:+, }worktree-delegate-missing"
        REPO_ARM_OK=0; REPOS=""
    elif ! resolve_repos; then
        log_line "disk-reaper: ⛔ class=worktree arm=registered FAIL-CLOSED — no repo to scan (pass --repo PATH, or set DISK_REAPER_REPOS); the abandoned arm still runs: it needs no repo"
        NOTE_WT="no repo to scan"; RC_WT=3; MISCONFIG="${MISCONFIG}${MISCONFIG:+, }worktree-no-repo"
        REPO_ARM_OK=0; REPOS=""
    fi
    # df is measured PER REPO: --repo may span filesystems.
    while IFS= read -r repo; do
        [ -n "$repo" ] || continue
        b="$(free_kb_for_path "$repo")"
        wt_repos=$((wt_repos + 1))
        run_class bash "$WORKTREE_REAPER_PATH" "$(mode_flag)" --repo "$repo" --aged-days "$WT_AGED_DAYS"
        out="$CLASS_OUT"; rc="$CLASS_RC"
        a="$(free_kb_for_path "$repo")"
        # ⛔ THE OWNER'S OWN LEDGER DECIDES ATTRIBUTION — `armed pass complete: REMOVED=<n>` is the datum
        # it already publishes. Crediting the window's `df` change unconditionally let a pass with ZERO
        # removals in BOTH arms report `freed_df=32MB verdict=ok` because another lane freed 32 MB
        # (measured) — a false PASS, and the reason the identical rule the two new arms carry belongs
        # here as well.
        _rem="$(sed -n 's/.* REMOVED=\([0-9][0-9]*\) .*/\1/p' <<<"$out" | tail -1)"
        case "${_rem:-}" in ''|*[!0-9]*) _rem=0 ;; esac
        WT_REMOVED=$((WT_REMOVED + _rem))
        if [ -n "$b" ] && [ -n "$a" ]; then
            d=$(( (a - b) / 1024 )); raw=$((raw + d))
            if [ "$_rem" -gt 0 ]; then [ "$d" -lt 0 ] && d=0; freed=$((freed + d)); fi
        else
            MEASURED=0
        fi
        # Lift the delegate's tally (one SUMMARY line per repo). Absent => the delegate is an older
        # copy; the class line then says `?` for the counts instead of inventing a number.
        _sum="$(printf '%s\n' "$out" | sed -n 's/^SUMMARY //p' | tail -1)"
        if [ -n "$_sum" ]; then
            f_classified="$(kv_field "$_sum" classified)"
            f_preserved="$(kv_field "$_sum" preserved)"
            f_remove="$(kv_field "$_sum" remove)"
            f_reasons="$(kv_field "$_sum" reasons)"
            # ⛔ DID THIS SUMMARY ACTUALLY CARRY `reasons=`? Counted separately from the histogram
            # below, because an ABSENT field and a real `reasons=none` both leave the histogram empty —
            # and only the latter is an answer. See the `none` normalisation at the end of this arm.
            [ -n "$f_reasons" ] && wt_reasons_repos=$((wt_reasons_repos + 1))
            # ⛔ AND DID IT SAY `none`, OR DID WE MERELY SEE A FIELD? `wt_reasons_repos` above counts a
            # PRESENT field; only `reasons=none` is an ANSWER. The two differ on a malformed histogram
            # (`reasons=too-recent:x`, or a future reason spelling whose count is not a number): the
            # merge loop drops every row, so the histogram is EMPTY, and normalising that empty to
            # `none` published `preserved=4 reasons=none` — "four kept, and none of them for any
            # reason" — the exact self-contradiction the `none` rule below exists to forbid. Counted
            # here, required below, so an unparseable histogram ends as `?`, never as `none`.
            [ "$f_reasons" = "none" ] && reasons_none_repos=$((reasons_none_repos + 1))
            # ⛔ ANSWERED ONLY IF THE CORE COUNTERS ALL PARSE. `have_tally=1` was set on the mere
            # PRESENCE of a SUMMARY, so a truncated line (a delegate dying mid-write) left the sums at 0
            # and the coverage at `1/1` — `classified=0` reported as a measured zero under full coverage.
            # The tally is the delegate's ANSWER; an unparseable one is no answer (same fix in
            # `reap_venv`). ⛔ `${f:-x}` per field, not a concatenation of the three: an EMPTY field
            # concatenates away, so `classified=3` with `preserved`/`remove` ABSENT read as "all digits".
            case "${f_classified:-x}${f_preserved:-x}${f_remove:-x}" in
                ''|*[!0-9]*) : ;;
                *) have_tally=1
                   wt_tally_repos=$((wt_tally_repos + 1))
                   sum_classified=$((sum_classified + f_classified))
                   sum_preserved=$((sum_preserved + f_preserved))
                   sum_remove=$((sum_remove + f_remove)) ;;
            esac
            # ⛔ MERGE the per-repo histograms, do not concatenate them: `too-recent:1` from repo A and
            # `too-recent:5` from repo B joined as text reads `too-recent:1,too-recent:5` — not a
            # histogram, and it does not sum to `preserved=`. ACCUMULATE `reason count` rows, then emit
            # one entry per reason, descending (the delegate's own shape).
            if [ -n "$f_reasons" ] && [ "$f_reasons" != "none" ]; then
                local _pair _rk _rv
                # ⛔ QUOTED, UNEXPANDED WORD SPLIT ONLY. The unquoted `$(…)` form also pathname-expands
                # against the pass CWD, so a reason token containing `*` would become the names of
                # files in the working directory (`reasons=*:4` -> `c:4,b:4,a:4`) and the histogram
                # stopped reconciling with `preserved=`. `set -f` around the loop is the cheap half.
                local _noglob_was_set=0
                case "$-" in *f*) _noglob_was_set=1 ;; *) set -f ;; esac
                for _pair in $(printf '%s' "$f_reasons" | tr ',' ' '); do
                    _rk="${_pair%%:*}"; _rv="${_pair##*:}"
                    # ⛔ ONLY the COUNT is a number. A reason NAME is a word (`too-recent`,
                    # `live-process`), so a digit test on it drops every real row — measured as
                    # `reasons=?` on a pass whose delegate reported `too-recent:1`.
                    [ -n "$_rk" ] || continue
                    case "$_rv" in ''|*[!0-9]*) continue ;; esac
                    REASON_ROWS="${REASON_ROWS}${REASON_ROWS:+
}${_rk} ${_rv}"
                done
                [ "$_noglob_was_set" = 1 ] || set +f
            fi
            _n="$(kv_field "$_sum" removed)";  case "$_n" in ''|*[!0-9]*) : ;; *) sum_removed=$((sum_removed + _n)) ;; esac
            _n="$(kv_field "$_sum" failed)";   case "$_n" in ''|*[!0-9]*) : ;; *) sum_failed=$((sum_failed + _n)) ;; esac
            _n="$(kv_field "$_sum" deferred)"; case "$_n" in ''|*[!0-9]*) : ;; *) sum_deferred=$((sum_deferred + _n)) ;; esac
            # ⛔ A DEFERRED REMOVAL IS NOT A DEFERRED CLASSIFICATION. The record let one vanish: an
            # armed pass whose budget ran out mid-removal printed `removed=0 failed=0 late_preserved=0`
            # — indistinguishable from "the removals silently did nothing" — with only the echoed
            # delegate text explaining it. Lift it so the alarm channel names it.
            _n="$(kv_field "$_sum" deferred_remove)"; case "$_n" in ''|*[!0-9]*) : ;; *) sum_deferred_remove=$((sum_deferred_remove + _n)) ;; esac
            _n="$(kv_field "$_sum" late_preserved)"; case "$_n" in ''|*[!0-9]*) : ;; *) sum_late=$((sum_late + _n)) ;; esac
            _v="$(kv_field "$_sum" main_proof)"
            if [ -n "$_v" ]; then if [ -z "$proof" ]; then proof="$_v"; elif [ "$proof" != "$_v" ]; then proof="mixed"; fi; fi
            _v="$(kv_field "$_sum" pr_merged)"
            if [ -n "$_v" ]; then if [ -z "$prm" ]; then prm="$_v"; elif [ "$prm" != "$_v" ]; then prm="mixed"; fi; fi
            # ⛔ THE DELEGATE'S OWN VERDICT (#3041). `verdict_worktree=` above is derived from the
            # delegate's EXIT CODE, and an ineffective reap exits 0 BY DESIGN (it is a diagnosis, not a
            # failure), so the fleet's status file said `verdict_worktree=ok` for a pass that reclaimed
            # nothing on a box at 0 bytes free. This field carries the delegate's ANSWER alongside it;
            # it does not change the class verdict or any exit code, so nothing that reads those moves.
            # ⛔ BUT NOT `main_proof=`'s POLARITY (#3058 review, P1). That one is read by nothing; THIS
            # one feeds an ⛔ alarm line, and a plain "any disagreement => mixed" rule makes `mixed`
            # mean BOTH "repo A was ineffective, repo B was idle" (the alarm) and "repo A reclaimed,
            # repo B was idle" (two ordinary readings). On the multi-repo shape a HEALTHY cell would
            # then print `⛔ worktree-delegate=mixed`, and `⛔ worktree-delegate=reap-ineffective` would
            # never be reachable at all — one repo `reap-ineffective` + one `idle` is exactly the pair
            # that collapses. The alarm class therefore WINS, and the two kinds of disagreement get
            # DIFFERENT spellings:
            #   · an alarm-class answer (reap-ineffective/unmeasured, or a spelling this reader has
            #     never seen — fail-loud) is carried as ITSELF; `mixed` is reserved for the one case
            #     where the cell genuinely cannot say, i.e. TWO DIFFERENT alarm answers;
            #   · benign answers that disagree (`reclaimed` + `idle`) read `mixed-benign`, which the
            #     reader keeps SILENT: two ordinary readings of two healthy passes are not an
            #     abstention, and a ⛔ there is the alarm-fatigue defect this field exists to avoid.
            _v="$(kv_field "$_sum" verdict)"
            if [ -n "$_v" ]; then
                if [ -z "$dverdict" ]; then dverdict="$_v"
                elif [ "$dverdict" != "$_v" ]; then
                    if [ "$(_dclass "$dverdict")" = "B" ]; then
                        if [ "$(_dclass "$_v")" = "B" ]; then dverdict="mixed-benign"; else dverdict="$_v"; fi
                    else
                        if [ "$(_dclass "$_v")" = "B" ]; then :; else dverdict="mixed"; fi
                    fi
                fi
            fi
        fi
        log_line "$out"
        rows="${rows}${rows:+$'\n'}$out"
        # ⛔ A REPO THE OPEN-PR GATE CANNOT VERIFY IS SKIPPED BY NAME — never the whole class, and never
        # a silent absence. The delegate fails closed for ONE repo (its checkouts untouched, which is
        # the safety property and it is NOT weakened here); this ledger says WHICH repo and WHY, so the
        # operator can fix the cause instead of reading `verdict=fail-closed` with no subject. Measured
        # 2026-10-23 on a cell at 95% used: gh present and working but not authenticated under the
        # pass's HOME -> both repos aborted -> `freed_df=0MB`, reported as "gh unavailable" (#2443).
        # ⛔ THE REASON IS EVERYTHING AFTER `reason=`, not the token after `skipped=`: a repo path may
        # contain a space (a checkout under `~/My Projects/…`), and anchoring on the path would then
        # match nothing — silently turning a named skip back into an anonymous fail-closed class.
        # `tr -d '[:space:]'` keeps a malformed/split token from becoming half a reason; the delegate
        # emits space-free tokens, so this only ever removes trailing whitespace in practice (#2443 P1).
        _skip="$(printf '%s\n' "$out" | sed -n 's/^SKIPPED-REPO: .*reason=//p' | head -1 | tr -d '[:space:]')"
        if [ -n "$_skip" ]; then
            SKIPPED_WT_N=$((SKIPPED_WT_N + 1))
            SKIPPED_WT="${SKIPPED_WT}${SKIPPED_WT:+, }${repo}[${_skip}]"
            log_line "disk-reaper: class=worktree skipped=$repo reason=$_skip — this repo's checkouts are UNTOUCHED (fail closed); the class kept going for the other repos"
        fi
        RC_WT="$(worst_rc "$RC_WT" "$(delegate_rc worktree "$rc")")"
        # Same rule as the venv class: one entry per DISTINCT code, appended, delegate code first.
        if [ "$rc" -gt 0 ]; then
            _wn="$(note_for pi-reap-worktrees.sh "$rc" worktree)"
            case "; $NOTE_WT;" in *"; $_wn;"*) : ;; *) NOTE_WT="${NOTE_WT}${NOTE_WT:+; }$_wn" ;; esac
        fi
    done <<<"$REPOS"
    # ⛔ THE REGISTERED DELEGATE'S OWN ROWS, KEPT APART FROM THE SECOND ARM'S (#2542 merge). The
    # abandoned arm prints an UNCONDITIONAL `SUMMARY` even when it found nothing, so the
    # refusal-vs-measurement gate below — which greps for a classification row — read a refusing
    # registered delegate as ANSWERED and recorded a measured `candidates_worktree=0` beside
    # `classified_worktree=?` (T59 b5). `$delegate_rows` is the registered arm's output alone; the
    # `remove` rows of BOTH arms are still real work this pass scanned.
    delegate_rows="$rows"
    # ── the class's SECOND arm: abandoned scratch worktrees (#2542) ───────────────────────────────
    # Folded into THIS class's accounting on purpose: it is the same sink (worktree debris), it needs
    # no `--repo` (so it still runs on a cell whose repo list is empty — the #2443 failure), and a
    # separate class name would have made an operator read two verdicts for one sink.
    reap_abandoned_arm
    rows="${rows}${rows:+$'\n'}${AW_OUT}"
    freed=$((freed + AW_FREED)); raw=$((raw + AW_RAW))
    [ "$AW_MEASURED" = 1 ] || MEASURED=0
    # ── the class's THIRD arm: LANDED trees inside a repo's own `.worktrees` (#4194) ──────────────
    # Folded into THIS class for the same reasons as the second: same sink, same keys, one verdict.
    reap_landed_arm
    rows="${rows}${rows:+$'\n'}${LW_OUT}"
    freed=$((freed + LW_FREED)); raw=$((raw + LW_RAW))
    [ "$LW_MEASURED" = 1 ] || MEASURED=0
    # A class whose REGISTERED arm could not be set up stays `misconfigured` even though its abandoned
    # arm ran: `cannot run: worktree-no-repo` in `detail=` is the truth about the half that did not
    # run, and the rc (3) already carries the red. The alternative — `fail-closed`, which means "the
    # delegate RAN and could not do the work" — would misdescribe it.
    # `misconfigured` is "a class that could not be SET UP at all" — so a missing ABANDONED delegate
    # belongs here too, not under `fail-closed` ("the delegate ran and could not do the work"), which
    # is what the record said beside `detail=cannot run: abandoned-worktree-delegate-missing`.
    if [ "$REPO_ARM_OK" = 1 ] && [ "${AW_SETUP_FAIL:-0}" = 0 ] && [ "${LW_SETUP_FAIL:-0}" = 0 ]; then
        VERDICT_WT="$(class_verdict "$RC_WT")"
    else
        VERDICT_WT="misconfigured"
    fi
    # ⛔ THE CLASS LINES AND THE RECORD PRINT *THIS* VARIABLE, never `class_verdict "$RC_WT"`
    # (a merge resolution briefly re-derived it at the `say`, which put `verdict=fail-closed` on the
    # class line beside `verdict_worktree=misconfigured` in the record of the SAME pass — the
    # two-surfaces-disagree defect, and #2036's "could not be SET UP at all" distinction erased from
    # the operator-facing line). `misconfigured` is not derivable from the rc alone; it is state.
    # ⛔ CLASS LEVEL, OVER BOTH ARMS: a class that removed NOTHING in either arm does not get to claim
    # the window's `df` change (measured: `freed_df=110MB` on a pass whose registered arm failed closed
    # and whose abandoned arm found nothing, because two other lanes were writing).
    if [ "$REPO_ARM_OK" = 1 ] && [ "$WT_REMOVED" = 0 ] && [ "$AW_REAPED" = 0 ] && [ "${LW_REAPED:-0}" = 0 ] && ! is_dry; then
        if [ "$raw" != 0 ]; then
            _wn="nothing removed: the ${raw}MB df change belongs to another process (not attributed)"
            case "; $NOTE_WT;" in *"; $_wn;"*) : ;; *) NOTE_WT="${NOTE_WT}${NOTE_WT:+; }$_wn" ;; esac
        fi
        freed=0
    fi
    DF_WT_OK="$MEASURED"; RAW_WT="$raw"
    WT_TALLY_COVER="${wt_tally_repos}/${wt_repos}"
    # ⛔ A HALF-ANSWERED CLASS IS NOT AN ANSWERED ONE — AND THAT RULE IS ABOUT THE CLASS TOTALS, NOT
    # ONLY THE PER-REPO ROWS (#4529; the mirror of the venv arm's full-coverage gate). `have_tally` is
    # set by ANY repo that answered, while `sum_classified`/`sum_preserved`/`sum_remove`/`sum_deferred*
    # and the histogram below are class TOTALS accumulated over ONLY the repos that answered. Measured
    # on a two-repo pass where repo A answered `classified=5` and repo B's SUMMARY was truncated: the
    # record published `classified_worktree=5 preserved_worktree=4 preserved_reasons_worktree=too-recent:4`
    # as the class's measured counts, with the sole disclosure a `tally_worktree=1/2` field the design
    # doc never mentions — so a repo that produced NO ANSWER AT ALL was silently absent from the four
    # fields this arm exists to publish. FULL COVERAGE — every scanned repo answered — is what makes a
    # sum an answer; a partial class publishes `?` for every count instead, exactly as the venv arm
    # does. Demoting `have_tally` here also makes the `reasons=none` normalisation below coverage-aware,
    # and reaches `HAVE_WT_CAND` and `HAVE_WT_TALLY` because both are assigned FROM this variable.
    if [ "$have_tally" = 1 ] && ! { [ "$wt_repos" -gt 0 ] && [ "$wt_tally_repos" = "$wt_repos" ]; }; then
        have_tally=0
    fi
    # ⛔ THE PROOF MODES ARE CLASS TOTALS TOO, and they are accumulated exactly like the counters above
    # (`proof`/`prm` are `mixed` when the answering repos disagree). Printed from the RAW variables, the
    # class line published `main_proof=local pr_merged=na` for the partial pass above while the RECORD
    # — which routes them through `_tally_rec`/`HAVE_WT_TALLY` — printed `main_proof=?`: two surfaces of
    # ONE pass contradicting each other, which is the defect this arm exists to remove, on the fields
    # that answer "how was the merge proved". Decided ONCE here so both surfaces read the same value.
    [ "$have_tally" = 1 ] || { proof="?"; prm="?"; dverdict="?"; }
    # Fold `reason count` rows into one histogram, descending by count — the delegate's own shape.
    sum_reasons="$(printf '%s\n' "$REASON_ROWS" | awk 'NF==2 { c[$1] += $2 }
        END { for (k in c) printf "%d\t%s\n", c[k], k }' | sort -rn -k1,1 \
        | awk -F'\t' 'BEGIN{ORS=""} {printf "%s%s:%s", (n++ ? "," : ""), $2, $1}')"
    # An ANSWERED `reasons=none` (a clean, fully-measured pass) must not degrade to `?`: no reasons is
    # a result, not a missing one. ⛔ NORMALISED HERE, BEFORE the class line prints `${sum_reasons:-?}`:
    # done after the `say`, it repaired the RECORD only, so every clean armed pass still printed
    # `reasons=?` on its class line — the sentinel losing its meaning on the one pass it must not
    # (a review cycle found the two surfaces disagreeing).
    # ⛔ AND ONLY WHEN `reasons=` WAS REALLY READ FROM EVERY SUMMARY WE ACCEPTED: an empty histogram is
    # `none` when the delegate SAID `none`, and `?` when the field was never reached — the likeliest truncation, since `reasons=`/`main_proof=`/`pr_merged=`
    # are the TAIL fields. Without this a line cut after `failed=0` printed `preserved_worktree=2`
    # beside `preserved_reasons_worktree=none`: "two checkouts kept, and none of them for any reason".
    [ "$have_tally" = 1 ] && [ "$wt_reasons_repos" = "$wt_tally_repos" ] && [ "$reasons_none_repos" = "$wt_tally_repos" ] && [ -z "$sum_reasons" ] && sum_reasons="none"
    # ⛔ The histogram is a class TOTAL like the counters above, so a PARTIAL class must not publish it
    # either: `reasons=too-recent:4` beside `classified=?` reads as a reason breakdown for a count that
    # was never measured. Placed AFTER the `none` normalisation (which already requires `have_tally=1`)
    # so the two rules cannot disagree about what a partial class says.
    [ "$have_tally" = 1 ] || sum_reasons="?"

    # The skip ledger rides on the class line AND the pass record: a class that skipped a repo did LESS
    # than a clean class, so its verdict stays fail-closed (3) — skipping is not a pass — but the line
    # names how much of the class DID run, which is what makes the difference actionable.
    SKIP_NOTE=""
    [ "$SKIPPED_WT_N" -gt 0 ] && SKIP_NOTE=" skipped=$SKIPPED_WT_N ($SKIPPED_WT)"
    # ⛔ NOT MISCONFIG. That field is "a class that could not be SET UP at all" and is rendered as
    # `cannot run: …` — the opposite of what happened here: the class RAN and reclaimed the repos it
    # could verify. Adding it made `detail=` carry two contradictory causes, one of them false, on a
    # record an operator reads to decide what to fix. `NOTE_WT` names the cause; the exit code and
    # `verdict_worktree=fail-closed` already carry the red (#2443 review P2).
    if [ "$SKIPPED_WT_N" -gt 0 ]; then
        case "; $NOTE_WT;" in
            *"; PR-state gate unverifiable;"*) : ;;
            *) NOTE_WT="${NOTE_WT}${NOTE_WT:+; }PR-state gate unverifiable" ;;
        esac
    fi
    if is_dry; then FREED_WT=0; else FREED_WT="$freed"; fi
    # (the delegate's tally is lifted out of $out inside the repo loop above)
    # The owner deliberately reports NO byte figure: whether its `.venv`s share cache blocks is a
    # PER-MACHINE property (#1851 — the old universal "84 GB du delta vs 22 GB freed" mechanism was
    # falsified; measured regimes are APFS clonefile, hardlink, and neither, ratio 1.004). A `du`
    # figure here would therefore be an upper bound dressed as a saving. The consolidation
    # requirement is "byte counts in dry-run", so the ENTRY POINT measures each selected checkout
    # with a bounded `du` and labels it for what it is. The owner's contract is untouched: it still
    # never claims a saving.
    # ⛔ WHETHER THIS CLASS ANSWERED IS DECIDED HERE, BEFORE THE CLASS LINE IS PRINTED. The record's
    # `candidates_worktree` already distinguishes a measured count from a REFUSAL (`?`), but the class
    # line printed the raw counter — so a delegate that exited 3 and printed only
    # `FAIL-CLOSED gh unavailable` reported `candidates=0` on the line while the record written in the
    # same pass said `candidates_worktree=?`. Two surfaces of one pass disagreeing about the very field
    # this tool exists to report is the false PASS one layer up — T59's shape, worktree arm.
    #
    # ⛔ `candidates` is OUR measurement only where we measured it. In a DRY run it is the count of
    # `remove` rows this class scanned with `du`, so any delegate output makes it real (0 rows = 0
    # candidates). In an APPLY pass it is the delegate's own `remove=` from the SUMMARY, so it is
    # answerable ONLY with a tally — hardcoding `have_tally=1` recorded a measured `0` beside
    # `classified_worktree=?` on a selected class whose delegate printed nothing.
    HAVE_WT_CAND="$have_tally"
    # ⛔ A REFUSAL IS NOT A MEASUREMENT EITHER. `[ -n "$rows" ]` was true for a delegate that printed
    # only `class=worktree FAIL-CLOSED gh unavailable` and exited 3, so the record claimed
    # `candidates_worktree=0` (a measured zero) beside `classified_worktree=?`. Count it only when the
    # output actually contains CLASSIFICATION rows — that is what the `du` sweep measured.
    # ⛔ AND ONLY THE REGISTERED DELEGATE'S `SUMMARY` PROVES IT ANSWERED: the abandoned arm emits one
    # unconditionally, so grepping `$rows` let a refusal inherit the other arm's tally. A `remove` row
    # from either arm is a candidate this pass really scanned, so that alone also answers the count.
    if is_dry && { grep -qE '^(remove|preserve|SUMMARY) ' <<<"$delegate_rows" || grep -qE '^remove[[:space:]]' <<<"$rows"; }; then
        HAVE_WT_CAND=1
    fi
    if is_dry; then
        # CLASS_TIMEOUT bounds the DELEGATE, not this sweep: N candidates x DU_TIMEOUT each would let a
        # single pass hold the lock for hours. The sweep gets ONE budget for the whole class.
        sweep_end=$(( $(now) + DU_BUDGET )); swept=0
        # ⛔ ONE DIRECTORY, ONE CANDIDATE. `rows` concatenates BOTH arms' output, and a checkout can be
        # selected by both (the registered arm removes its record, the abandoned arm matches the path),
        # so the same `remove` row arrived twice: `candidates` was reported as 2 for one directory and
        # its `du` was added twice. Dedupe on the PATH before counting or sizing anything.
        seen_paths=" "
        while IFS= read -r line; do
            if [[ "$line" == remove* ]]; then
                # The owner's row is `remove   <path>` (ragged columns): drop the verb, then LEADING
                # whitespace, then take the first remaining token. Trimming in the other order made
                # the path empty and silently produced candidates=0 for every real row.
                path="${line#remove}"
                path="${path#"${path%%[![:space:]]*}"}"
                # Keep the REMAINDER of the line: a checkout under a directory with a space in its
                # name was truncated at the space, then `du` measured a path that does not exist and the
                # row asserted the wrong cause. The path is the rest of the line, verbatim.
                path="${path%"${path##*[![:space:]]}"}"
                [[ "$path" == /* ]] || continue
                case "$seen_paths" in *" $path "*) continue ;; esac
                seen_paths="$seen_paths$path "
                why="du could not read it (already gone, or unreadable)"
                if [ "$(now)" -ge "$sweep_end" ]; then size="?"; why="du budget exhausted"
                else size="$(du_mb "$path")" || size="?"; fi
                swept=$((swept + 1)); [ $((swept % 25)) -eq 0 ] && heartbeat_lock
                all_c=$((all_c + 1))
                case "$size" in
                    ''|*[!0-9]*) cands="${cands}${cands:+
}disk-reaper: WOULD-REMOVE class=worktree (? bytes unmeasured — ${why}) ${path}" ;;
                    *) WOULD_WT=$((WOULD_WT + size))
                       cands="${cands}${cands:+
}disk-reaper: WOULD-REMOVE class=worktree ${size}MB ${path} (du estimate — over-counts blocks shared with the cache ONLY where this box shares them; measure with ${SELF_DIR:+$SELF_DIR/}worktree-disk-probe.sh)" ;;
                esac
            fi
        done <<<"$rows"
        CAND_WT="$all_c"
        [ -n "$cands" ] && log_line "$cands"
        log_line "disk-reaper: class=worktree rc=$RC_WT verdict=$VERDICT_WT mode=dry-run candidates=$(_tally_num "$HAVE_WT_CAND" "$CAND_WT") would_free_du=${WOULD_WT}MB (du estimate) freed_df=0MB classified=$(_tally_num "$have_tally" "$sum_classified") preserved=$(_tally_num "$have_tally" "$sum_preserved") deferred=$(_tally_num "$have_tally" "$sum_deferred") failed=$(_tally_num "$have_tally" "$sum_failed") reasons=${sum_reasons:-?} main_proof=${proof:-?} pr_merged=${prm:-?} tally=${WT_TALLY_COVER:-0/0}${SKIP_NOTE}"
    else
        # `candidates_worktree` used to be structurally 0 on an ARMED pass (it was only accumulated in
        # the dry-run branch), so the record answered "no candidates" for a pass that classified fifty.
        # Lift the delegate's `remove=` instead of re-deriving it.
        CAND_WT="$sum_remove"
        if [ "${DF_WT_OK:-0}" = 1 ]; then
            log_line "disk-reaper: class=worktree rc=$RC_WT verdict=$VERDICT_WT mode=apply freed_df=${FREED_WT}MB df_raw=${RAW_WT}MB (df delta) classified=$(_tally_num "$have_tally" "$sum_classified") removed=$(_tally_num "$have_tally" "$sum_removed") preserved=$(_tally_num "$have_tally" "$sum_preserved") deferred=$(_tally_num "$have_tally" "$sum_deferred") deferred_remove=$(_tally_num "$have_tally" "$sum_deferred_remove") failed=$(_tally_num "$have_tally" "$sum_failed") late_preserved=$(_tally_num "$have_tally" "$sum_late") reasons=${sum_reasons:-?} main_proof=${proof:-?} pr_merged=${prm:-?} tally=${WT_TALLY_COVER:-0/0}${SKIP_NOTE}"
        else
            log_line "disk-reaper: class=worktree rc=$RC_WT verdict=$VERDICT_WT mode=apply freed_df=unmeasured df_raw=? (df could not answer — this is NOT a measured zero) classified=$(_tally_num "$have_tally" "$sum_classified") removed=$(_tally_num "$have_tally" "$sum_removed") preserved=$(_tally_num "$have_tally" "$sum_preserved") deferred=$(_tally_num "$have_tally" "$sum_deferred") deferred_remove=$(_tally_num "$have_tally" "$sum_deferred_remove") failed=$(_tally_num "$have_tally" "$sum_failed") late_preserved=$(_tally_num "$have_tally" "$sum_late") reasons=${sum_reasons:-?} main_proof=${proof:-?} pr_merged=${prm:-?} tally=${WT_TALLY_COVER:-0/0}${SKIP_NOTE}"
        fi
    fi
    # An ANSWERED `reasons=none` is normalised ABOVE, before the class line prints it (a fix applied
    # only here repaired the record while the class line still said `?`).
    CLASSIFIED_WT="$sum_classified"; PRESERVED_WT="$sum_preserved"; REASONS_WT="$sum_reasons"
    PROOF_WT="$proof"; PRM_WT="$prm"; HAVE_WT_TALLY="$have_tally"
    DELEGATE_VERDICT_WT="$dverdict"
    DEFERRED_REMOVE_WT="$sum_deferred_remove"
    return 0
}

# ── class: duplicate-install (surplus copies of the same tool install, #2542) ───────────────────
# MEASURED (2026-10-24, cell-1): 3.1 GB free, and **11.3 GB of `/tmp/actions-runner` was EIGHT
# identical runner installs** (`ps … | grep -c '[R]unner.Listener'` -> 8) on an 8-core box. Duplicate
# installs are not caches, not lane venvs and not checkouts, so every existing class matched nothing
# and the box filled with copies of a tool that had one job to do.
#
# ⛔ THE ASYMMETRY IS THE POLICY, and it points the opposite way from the other classes: a duplicate
# left on disk costs disk, while a duplicate reaped while live costs WORK (a runner killed mid-job is
# a lost job, and the run goes unserved). So the owner removes only copies it can PROVE idle, always
# keeps the newest, never empties a family, and keeps-and-names every copy it cannot prove. This
# entry point adds nothing to that: it accounts, per root, with a `df` delta.
reap_dup() {
    local roots root b a d out rc freed=0 raw=0 MEASURED=1 rows="" cands="" all_c=0 line path size why _dn reaped=0 _r _root_rem
    local _dup_cand=0 _dup_ans=0 _dup_roots=0 _dup_sum_line="" _dup_c="" _dup_census=""
    local sweep_end swept
    if [ -z "$DUP_INSTALL_REAPER_PATH" ]; then
        log_line "disk-reaper: ⛔ class=duplicate-install FAIL-CLOSED — reap-duplicate-installs.sh not found (looked at \$DUP_INSTALL_REAPER, \$HOME/.pi/agent/scripts, and beside this script)"
        NOTE_DUP="reap-duplicate-installs.sh not found"; RC_DUP=3
        MISCONFIG="${MISCONFIG}${MISCONFIG:+, }duplicate-install-delegate-missing"
        WANT_DUP=0; VERDICT_DUP="misconfigured"; DF_DUP_OK=1; return 3
    fi
    roots="$(tb_timeout 60 bash "$DUP_INSTALL_REAPER_PATH" --print-config 2>/dev/null | sed -n 's/^roots=//p' | head -1)"
    [ -n "$roots" ] || roots="${REAP_DI_ROOTS:-/tmp}"
    # ⛔ HOW MANY ROOTS THIS PASS WILL ACTUALLY VISIT, so a partial answer is detectable. `_dup_ans`
    # counts the roots that answered; the published count is the SUM over them, so `_dup_ans > 0` is
    # "ANY root answered" — the same half-answered-class defect this PR removes from the worktree and
    # venv arms, left in the third class. With `roots=A:B`, A `census=ok candidates=3` and B unreadable,
    # the record published `candidates_duplicate_install=3` as the class's count with NO field anywhere
    # disclosing that B answered nothing. Counted with the loop's OWN filter (`[ -n "$root" ]` skips an
    # empty entry), so this is the number of visits, not the number of colon-separated tokens.
    _dup_roots="$(printf '%s\n' "$roots" | tr ':' '\n' | awk 'NF { n++ } END { print n + 0 }')"
    while IFS= read -r root; do
        [ -n "$root" ] || continue
        b="$(free_kb_for_path "$root")"
        run_class bash "$DUP_INSTALL_REAPER_PATH" "$(mode_flag)" --root "$root"
        out="$CLASS_OUT"; rc="$CLASS_RC"
        a="$(free_kb_for_path "$root")"
        _root_rem="$(sed -n 's/.* reaped=\([0-9][0-9]*\) .*/\1/p' <<<"$out" | head -1)"
        case "${_root_rem:-}" in ''|*[!0-9]*) _root_rem=0 ;; esac
        if [ -n "$b" ] && [ -n "$a" ]; then
            d=$(( (a - b) / 1024 )); raw=$((raw + d))
            if [ "$_root_rem" -gt 0 ]; then
                [ "$d" -lt 0 ] && d=0; freed=$((freed + d))
            fi
        else
            MEASURED=0
        fi
        _r="$(sed -n 's/.* reaped=\([0-9][0-9]*\) .*/\1/p' <<<"$out" | head -1)"
        case "${_r:-}" in ''|*[!0-9]*) _r=0 ;; esac
        reaped=$((reaped + _r))
        log_line "$out"
        rows="${rows}${rows:+$'\n'}$out"
        # ⛔ THE OWNER'S OWN COUNT, lifted per root and SUMMED (never the first root's, never
        # re-derived from row counts). `reap-duplicate-installs.sh` prints `SUMMARY … candidates=<n>` in
        # BOTH modes, so unlike uv this class CAN answer on an ARMED pass — which is what
        # `candidates_duplicate_install` silently reported as a structural 0 before (the counter was
        # only ever assigned in the dry branch).
        # ⛔ IT BELONGS HERE, IN `reap_dup`'s ROOT LOOP — the block was first pasted at the FIRST
        # `rows="${rows}…"` line in the file, which is `reap_venv`'s: there it incremented a pair of
        # GLOBALS nothing promoted, while `reap_dup` read its OWN `local …=0`, so the armed pass still
        # recorded `candidates_duplicate_install=0` and the test below caught it.
        _dup_sum_line="$(grep -F 'SUMMARY ' <<<"$out" | tail -1)"
        _dup_c="$(kv_field "$_dup_sum_line" candidates)"
        _dup_census="$(kv_field "$_dup_sum_line" census)"
        # ⛔ ONLY A `census=ok` SUMMARY IS A MEASUREMENT. A refused census still PRINTS the line —
        # `reap-duplicate-installs.sh` emits `SUMMARY … families=0 candidates=0 … census=unreadable` —
        # so lifting its `candidates=0` recorded an invented zero for a class that never scanned, which
        # is the same defect as uv one arm over (the previous reviewer's P1 shape, in the sibling).
        case "${_dup_census:-}" in
            ok)
                case "${_dup_c:-}" in
                    ''|*[!0-9]*) : ;;
                    *) _dup_cand=$((_dup_cand + _dup_c)); _dup_ans=$((_dup_ans + 1)) ;;
                esac ;;
            *) : ;;
        esac
        RC_DUP="$(worst_rc "$RC_DUP" "$(delegate_rc worktree "$rc")")"
        if [ "$rc" -gt 0 ]; then
            _dn="$(note_for reap-duplicate-installs.sh "$rc" worktree)"
            case "; $NOTE_DUP;" in *"; $_dn;"*) : ;; *) NOTE_DUP="${NOTE_DUP}${NOTE_DUP:+; }$_dn" ;; esac
        fi
    done <<<"$(printf '%s\n' "$roots" | tr ':' '\n')"
    # Same rule as the abandoned arm: a class that removed nothing does not get to claim the window's
    # `df` change (another lane's file writes move it by GB — measured -5432MB on one pass here).
    if [ "$reaped" = 0 ] && ! is_dry; then
        if [ "$raw" != 0 ]; then
            _dn="nothing removed: the ${raw}MB df change belongs to another process (not attributed)"
            case "; $NOTE_DUP;" in *"; $_dn;"*) : ;; *) NOTE_DUP="${NOTE_DUP}${NOTE_DUP:+; }$_dn" ;; esac
        fi
        freed=0
    fi
    VERDICT_DUP="$(class_verdict "$RC_DUP")"
    DF_DUP_OK="$MEASURED"; RAW_DUP="$raw"
    if is_dry; then FREED_DUP=0; else FREED_DUP="$freed"; fi
    # The DRY count comes from our own sweep below (every `remove` row is a candidate we scanned); an
    # ARMED pass has no rows, so it answers from the owner's SUMMARY tally lifted above.
    # A FULLY-ANSWERED CLASS IS WHAT MAKES THE SUM AN ANSWER: `_dup_ans = _dup_roots` is the same rule
    # the worktree arm applies with `wt_tally_repos = wt_repos`. Short of it the count is `?`, and the
    # class line carries `tally=` so the operator can see WHY (a bare `?` names no cause).
    DUP_TALLY_COVER="${_dup_ans}/${_dup_roots}"
    if ! is_dry && [ "$_dup_ans" -gt 0 ] && [ "$_dup_ans" = "$_dup_roots" ]; then CAND_DUP="$_dup_cand"; HAVE_DUP_CAND=1; fi
    if is_dry; then
        sweep_end=$(( $(now) + DU_BUDGET )); swept=0
        while IFS= read -r line; do
            [[ "$line" == remove* ]] || continue
            path="${line#remove}"
            path="${path#"${path%%[![:space:]]*}"}"
            path="${path%"${path##*[![:space:]]}"}"
            # ⛔ THE ROW IS `remove <path>` AND THE PATH IS THE REST OF THE LINE. Truncating at the first
            # space measured a DIFFERENT directory: a copy under `"/tmp/sp test/root/fam/b"` was sized as
            # `/tmp/sp`, and the class reported a byte figure that was not its work (measured: 200MB per
            # row for candidates holding 12MB).
            path="${path%"${path##*[![:space:]]}"}"
            [[ "$path" == /* ]] || continue
            why="du could not read it (already gone, or unreadable)"
            if [ "$(now)" -ge "$sweep_end" ]; then size="?"; why="du budget exhausted"
            else size="$(du_mb "$path")" || size="?"; fi
            swept=$((swept + 1)); [ $((swept % 25)) -eq 0 ] && heartbeat_lock
            all_c=$((all_c + 1))
            case "$size" in
                ''|*[!0-9]*) cands="${cands}${cands:+
}disk-reaper: WOULD-REMOVE class=duplicate-install (? bytes unmeasured — ${why}) ${path}" ;;
                *) WOULD_DUP=$((WOULD_DUP + size))
                   cands="${cands}${cands:+
}disk-reaper: WOULD-REMOVE class=duplicate-install ${size}MB ${path} (du estimate — never a saving)" ;;
            esac
        done <<<"$rows"
        # ⛔ `0` IS A MEASUREMENT ONLY IF THE DELEGATE ACTUALLY CLASSIFIED. Setting the sentinel
        # unconditionally made a REFUSED dry pass record `candidates_duplicate_install=0` beside
        # `verdict_duplicate_install=fail-closed` — while its two siblings recorded `?` for the same
        # shape. Evidence is a `remove` row we scanned, or the owner's own `census=ok` tally.
        CAND_DUP="$all_c"
        { [ "$all_c" -gt 0 ] || { [ "$_dup_ans" -gt 0 ] && [ "$_dup_ans" = "$_dup_roots" ]; }; } && HAVE_DUP_CAND=1
        [ -n "$cands" ] && log_line "$cands"
        log_line "disk-reaper: class=duplicate-install rc=$RC_DUP verdict=$(class_verdict "$RC_DUP") mode=dry-run candidates=$(_tally_num "$HAVE_DUP_CAND" "$CAND_DUP") would_free_du=${WOULD_DUP}MB (du estimate) freed_df=0MB tally=${DUP_TALLY_COVER}"
    else
        if [ "${DF_DUP_OK:-0}" = 1 ]; then
            log_line "disk-reaper: class=duplicate-install rc=$RC_DUP verdict=$(class_verdict "$RC_DUP") mode=apply freed_df=${FREED_DUP}MB df_raw=${RAW_DUP}MB (df delta) tally=${DUP_TALLY_COVER}"
        else
            log_line "disk-reaper: class=duplicate-install rc=$RC_DUP verdict=$(class_verdict "$RC_DUP") mode=apply freed_df=unmeasured df_raw=? (df could not answer — this is NOT a measured zero) tally=${DUP_TALLY_COVER}"
        fi
    fi
    return 0
}

# ── class: runner-work (the CI runners' `_work` checkout dirs) ────────────────────────────────
# MEASURED (2026-10-28, cell c1 `vm-efa6cc8fdb974e61b5c054acf41d8846`, 8 cores, 12 GitHub Actions
# runners): `/` at **98% used, 3.5 G free**, and **19 G** in `/opt/gh-runner-x64-{2,4,5,6,7,8}/_work`
# (2.6–4.7 G per runner) left by jobs that had finished or been killed. A runner cleans its own
# `_work/<entry>` only on a NORMAL job end. Sizes were measured; the hand reap of exactly this sink took
# the box 98% → 90% without disturbing a single running job, and `scripts/reap-runner-work.sh` owns that
# rule. This class discovers nothing and deletes nothing: it resolves the globs, runs the owner per
# pass, lifts the owner's own ledger and accounts per FILESYSTEM with a `df` delta — the same split
# every other class uses, and why this file still contains no `rm` on a filesystem path (its suite pins
# that with T6).
#
# ⛔ THE SAFETY GATE IS ONE SENTENCE: an entry is a candidate ONLY when its NEWEST CONTENT is older than
# the floor (`DISK_REAPER_RUNNER_MIN_AGE`, default 7200 s). The IN-ENTRY witness is the checkout's own
# writes; `_work/_temp` (step scripts, command logs) is a SIBLING OF THE CHECKOUT **INSIDE `_work`** — the
# vendor resolves it as `Combine(Work, "_temp")` (`actions/runner` `HostContext.GetDirectory`) — so it
# protects nothing here, and mtime is the proof for the entry being deleted. ⛔ THAT IS ALSO WHY THE
# OWNER MUST KNOW ITS NAME: being no part of the checkout does not put it outside the swept population,
# it makes it a CANDIDATE — `_temp` is a live job's `$RUNNER_TEMP` and the owner retains it by name
# (`WORK_LAYOUT` there), which is the class's answer to the bug a `REAP` row for `_work/_temp` exposed.
# There is no local busy-check on a
# runner to consult, and the owner's header forbids inventing a `pgrep`-shaped one (it would keep every
# dead entry while ANY runner is idle — always, on a 12-runner box — i.e. an inert class that reports
# healthy). The owner re-probes the same question immediately before each removal, so a job that starts
# mid-pass survives.
#
# ⛔ THE RUNNER'S WHOLE `_work` NAMESPACE IS DELIBERATELY RETAINED (`_temp`, `_actions`, `_tool`,
# `_update`, plus any name the table has not seen), derived from ONE table in the owner so a name is never
# a silent candidate. `_actions`/`_tool` are its cross-job caches, so removing them buys a re-download on
# the NEXT job rather than disk; `_temp` is the live job's temp directory. The owner excludes them BEFORE
# measuring and counts them (`retained=` on the class line), and its suite proves they survive even when
# they are the oldest thing in the tree — and that a live checkout's stale `_temp` survives.

# fs_dev <path> — the filesystem a path lives on (`df` field 1), for the per-filesystem dedupe.
fs_dev() { tb_timeout "$DU_TIMEOUT" "$DF_BIN" -Pk "$1" 2>/dev/null | awk 'NR==2 {print $1}'; }

# rw_df_targets — ONE existing directory per distinct filesystem the configured globs can land on.
# ⛔ PER FILESYSTEM. A runner farm can straddle two: `/tmp` is a tmpfs on some boxes and part of `/` on
# others, and a single delta taken on the first target would report 0MB for gigabytes reclaimed from the
# second — the defect the venv/worktree classes fixed when `--repo` spanned mounts.
# ⛔ NO GLOB EXPANSION HERE, ON PURPOSE: expanding could match twelve roots on one filesystem and
# re-measure it twelve times. The STATIC prefix (everything before the first metacharacter), walked up to
# something that exists, is the path whose filesystem the roots will live on.
# ⛔ AND THAT REQUIRES `set -f`: an UNQUOTED `for g in $RUNNER_GLOBS` performs pathname expansion as well
# as word splitting, so on a box where `…/gh-runner*/_work` matched twelve roots this loop received twelve
# WORDS — one `df` per matched root, exactly the twelve measurements the static-prefix walk exists to
# avoid — and `${g%%[*?]*}` never saw a metacharacter to strip. MEASURED before the fix: two matching
# roots produced two already-expanded words and two `dfs` on one filesystem. (The result stayed CORRECT,
# because the `fs_dev` seen-set dedupes it; the cost the comment promises not to pay was paid anyway.)
# `set -f` around the split gives one word per PATTERN; the previous state is restored, because a caller
# that ran `set -f` itself must not have globbing silently re-enabled under it.
rw_df_targets() {
    local g p dev seen=" " _had_f=0
    case $- in *f*) _had_f=1 ;; esac
    set -f
    for g in $RUNNER_GLOBS; do
        p="${g%%[*?]*}"
        [ -n "$p" ] || p="/"
        # A prefix that is not absolute (a literal `$HOME/...` in the seam, unexpanded) cannot be walked
        # up meaningfully: fall back to HOME, which is where such a glob would land.
        case "$p" in /*) ;; *) p="${HOME:-/}" ;; esac
        while [ -n "$p" ] && [ "$p" != "/" ] && [ ! -d "$p" ]; do p="$(dirname "$p")"; done
        [ -d "$p" ] || p="${HOME:-}"
        [ -d "$p" ] || p="/"
        dev="$(fs_dev "$p")"
        case "$seen" in *" ${dev:-?} "*) continue ;; esac
        seen="$seen${dev:-?} "
        printf '%s\n' "$p"
    done
    [ "$_had_f" = 1 ] || set +f
}

reap_runner_work() {
    local out rc line path size why cands="" rows="" all_c=0 freed=0 raw=0 MEASURED=1 rec="" _rw_dfdesc=""
    local tgt before after d _rw_line="" _rw_cand="" _rw_roots="" _rw_census="" _rw_reaped=""
    local _rw_retained="" _rw_failed="" _rw_kept="" _rw_why="" _rw_unmeasurable="" _rw_retained_names=""
    if [ -z "$RUNNER_WORK_REAPER_PATH" ]; then
        log_line "disk-reaper: ⛔ class=runner-work FAIL-CLOSED — reap-runner-work.sh not found (looked at \$RUNNER_WORK_REAPER, \$HOME/.pi/agent/scripts, and beside this script)"
        NOTE_RW="reap-runner-work.sh not found"; RC_RW=3
        MISCONFIG="${MISCONFIG}${MISCONFIG:+, }runner-work-delegate-missing"
        WANT_RW=0; VERDICT_RW="misconfigured"; DF_RW_OK=1; return 3
    fi
    # df BEFORE, per distinct filesystem. Recorded as `<path>\t<kb>` because bash 3.2 has no associative
    # array and the AFTER pass must be paired with the SAME path it measured.
    while IFS= read -r tgt; do
        [ -n "$tgt" ] || continue
        before="$(free_kb_for_path "$tgt")"
        if [ -n "$before" ]; then rec="${rec}${rec:+
}${tgt}	${before}"; else MEASURED=0; fi
    done <<<"$(rw_df_targets)"
    # The globs travel as the OWNER's seam (REAP_RW_GLOBS) and the explicit-vs-default fact as
    # REAP_RW_EXPLICIT, because that flag is what turns "this box has no runners" (a measured empty
    # population) into "the operator asserted a layout that is not there" (a refusal). `env` keeps both
    # per-invocation: the pass's own environment is never mutated by a class.
    run_class env REAP_RW_GLOBS="$RUNNER_GLOBS" REAP_RW_EXPLICIT="$RUNNER_GLOBS_EXPLICIT" \
              bash "$RUNNER_WORK_REAPER_PATH" "$(mode_flag)" --min-age "$RUNNER_MIN_AGE"
    out="$CLASS_OUT"; rc="$CLASS_RC"
    # df AFTER, paired with each BEFORE by path.
    while IFS="	" read -r tgt before; do
        [ -n "$tgt" ] || continue
        after="$(free_kb_for_path "$tgt")"
        if [ -n "$before" ] && [ -n "$after" ]; then
            d=$(( (after - before) / 1024 )); raw=$((raw + d))
            [ "$d" -lt 0 ] && d=0; freed=$((freed + d))
        else
            MEASURED=0
        fi
    done <<<"$rec"
    log_line "$out"
    rows="$out"
    # ── the owner's own ledger, lifted (never re-derived) ───────────────────────────────────────
    _rw_line="$(grep -F 'SUMMARY class=runner-work' <<<"$out" | tail -1)"
    _rw_census="$(kv_field "$_rw_line" census)"
    _rw_roots="$(kv_field "$_rw_line" roots)"
    _rw_cand="$(kv_field "$_rw_line" candidates)"
    _rw_reaped="$(kv_field "$_rw_line" reaped)"
    _rw_retained="$(kv_field "$_rw_line" retained)"
    # ⛔ THE RETAINED NAMES ARE LIFTED FROM THE OWNER, NEVER RESTATED HERE. The WOULD-REMOVE message below
    # used to name `_tool`/`_actions` literally, and by this revision the owner's `WORK_LAYOUT` retained
    # FOUR names (`_temp`, `_actions`, `_tool`, `_update`) — so the sentence had already drifted from the
    # table it describes, in the log of the DELETE direction itself: it told an operator that two
    # directories are kept whatever their age while four were. A literal list here is a SECOND declaration
    # of a decision the owner owns, so it drifts by construction; the owner prints the derived set on
    # every pass (`reap-runner-work: retained=…`, from `WORK_LAYOUT`), and that line is what this reads.
    # Empty when the delegate did not print it — the fallback names the source rather than inventing a set.
    _rw_retained_names="$(sed -n 's/^reap-runner-work: retained=\([^ ]*\) .*/\1/p' <<<"$out" | tail -1)"
    _rw_kept="$(kv_field "$_rw_line" kept)"
    _rw_failed="$(kv_field "$_rw_line" failed)"
    # The eighth field — the one the lift used to drop. Carried, never re-derived: the owner is the only
    # component that can say which entries its walk could not MEASURE.
    # ⛔ "COULD NOT READ" WAS THE OLD WORDING AND IT IS NOT WHAT THE TALLY COUNTS (#3057 review, P2). The
    # previous revision of this sentence, and of the two note arms above, said `unmeasurable=` was
    # "entries/roots it could not read" — but the tally has FOUR causes and only one of them is a read
    # failure: an unreadable entry, an UNLISTABLE root, a watchdog timeout (124), and a root REPLACED under
    # the pass. This is the third and last site; it is corrected with the other two rather than left to
    # re-teach the cause the fix removed.
    _rw_unmeasurable="$(kv_field "$_rw_line" unmeasurable)"
    # ⛔ THE COERCION STAYS (the arithmetic below needs a number) BUT IT IS NO LONGER A MEASUREMENT.
    # `HAVE_RW_REAPED` records whether the owner ANSWERED, and every surface that STATES what was removed
    # — the note arm and `reaped_runner_work=` — is gated on it. Without the sentinel a pass killed
    # mid-sweep (no SUMMARY ⇒ no `reaped=`) read as "removed nothing", which is the opposite of what a
    # killed deleter may have done (#3057 review, P1 — measured: a stub owner removed 40 MB and exited
    # 124; the record said `freed_mb_runner_work=0` and the note blamed "another process").
    case "${_rw_reaped:-}" in
        ''|*[!0-9]*) _rw_reaped=0 ;;
        *) HAVE_RW_REAPED=1; REAPED_RW="$_rw_reaped" ;;
    esac
    _rw_gone="$(kv_field "$_rw_line" gone)"
    case "${_rw_gone:-}" in
        ''|*[!0-9]*) : ;;                       # unanswered: `GONE_RW` stays `?`, never an invented 0
        *) HAVE_RW_GONE=1; GONE_RW="$_rw_gone" ;;
    esac
    case "${_rw_unmeasurable:-}" in
        ''|*[!0-9]*) : ;;                       # unanswered: `RW_UNMEAS` stays `?`, never an invented 0
        *) RW_UNMEAS="$_rw_unmeasurable"
           # A nonzero tally is NAMED in the note, because it is a decision an operator must be able to
           # find without knowing the field exists: these entries/roots were KEPT for want of an answer.
           # ⛔ "entries" ALONE IS INCOMPLETE AT THIS HEAD: the owner also counts a ROOT whose listing
           # could not be read (`reason=unlistable`) into the same field, because that is the same
           # abstention one level up — a root it could not look into was never measured either.
           [ "$RW_UNMEAS" -gt 0 ] && NOTE_RW="${NOTE_RW}${NOTE_RW:+; }${RW_UNMEAS} entr$( [ "$RW_UNMEAS" = 1 ] && printf 'y' || printf 'ies')/root$( [ "$RW_UNMEAS" = 1 ] && printf '' || printf 's') KEPT as UNMEASURED (the owner got no answer — an unreadable entry/root, a bounded walk that ran out of time, OR a root that CHANGED under the pass and was not followed; none of those is proof of death); see unmeasurable_runner_work" ;;
    esac
    # ⛔ AN EXPLICIT GLOB LIST THAT MATCHED NOTHING IS `misconfigured`, NEVER A MEASURED ZERO — the same
    # rule (and the same shape) as `venv-no-repo`: a class that scanned NOTHING is not a pass, and the
    # remedy is different from "the delegate ran and could not work". The owner only reports this for a
    # glob list an operator SET; the DEFAULT globs matching nothing is a box with no runners, which IS a
    # measurement (`roots=0`) and must not paint an hourly alarm on a healthy box.
    # ⛔ A REFUSED BY NAME ROOT IS NOT A MISSING ROOT. The owner refuses a matched root whose basename is
    # not `_work` (a seam one component short matches the runner INSTALL tree, which must never be swept)
    # and exits 3; it now also publishes `census=refused`, because the `no-roots` arm below used to claim
    # the glob "matched" nothing when it had matched and been refused. Same rc, same misconfigured
    # class, DIFFERENT note — the note is what an operator acts on, so naming the wrong cause aims them
    # at the wrong remedy (widening a glob that is already matching).
    if [ "$_rw_census" = "refused" ]; then
        log_line "disk-reaper: ⛔ class=runner-work FAIL-CLOSED — a matched root was REFUSED because its BASENAME is not '_work' (the seam is one component short, e.g. '/opt/gh-runner*/' instead of '/opt/gh-runner*/_work'; sweeping it would delete the runner INSTALL tree)"
        NOTE_RW="a matched root under DISK_REAPER_RUNNER_GLOBS was REFUSED because its basename is not '_work' — the seam is one component short (e.g. '/opt/gh-runner*/' for '/opt/gh-runner*/_work'), so nothing was swept; fix the glob, do not widen it"; RC_RW=3
        MISCONFIG="${MISCONFIG}${MISCONFIG:+, }runner-work-root-refused"
        WANT_RW=0; VERDICT_RW="misconfigured"; DF_RW_OK=1; return 3
    fi
    if [ "$_rw_census" = "no-roots" ]; then
        log_line "disk-reaper: ⛔ class=runner-work FAIL-CLOSED — no directory matched DISK_REAPER_RUNNER_GLOBS ('$RUNNER_GLOBS'), and it was set EXPLICITLY; a class that scans nothing is NOT a pass"
        NOTE_RW="no runner _work root matched DISK_REAPER_RUNNER_GLOBS"; RC_RW=3
        MISCONFIG="${MISCONFIG}${MISCONFIG:+, }runner-work-no-root"
        WANT_RW=0; VERDICT_RW="misconfigured"; DF_RW_OK=1; return 3
    fi
    # ⛔ THE COUNT IS A MEASUREMENT ONLY WHEN THE OWNER ANSWERED IT: `census=ok` AND a numeric
    # `candidates=`. Anything else is `?` (a refusal, a killed sweep, a truncated SUMMARY) — never the
    # initialised 0. The owner prints the SUMMARY in BOTH modes, so an ARMED pass answers a real count
    # instead of the structural 0 the worktree arm had to fix (#4529).
    # ⛔ A CENSUS THE OWNER COULD NOT TAKE IS `abstained`, AND IT MUST NOT LAND AS A MEASURED ZERO. The
    # owner's `unmeasurable=` says how many entries/roots it could not MEASURE (an unreadable entry, an
    # unlistable root, a bounded walk that ran out of time, a root REPLACED under the pass, a SYMLINKED root
    # this class will not follow, or a default seam the list format cannot EXPRESS — the tally has one field
    # and six causes, which is why the notes below name the tally and never pick one); when NOTHING
    # was reached the
    # owner publishes `census=abstained`, and NOTHING here may turn that into
    # `candidates_runner_work=0 verdict_runner_work=ok` — the false PASS a review measured at this head
    # (a mode-0111 `_work`: {ok=1, candidates=0, unmeasurable=1, verdict=ok}, dead entry survived).
    # The count stays UNKNOWN (`HAVE_RW_CAND=0` ⇒ `candidates_runner_work=?`) and the verdict is the
    # distinct token, so no reader keying on `ok` inherits a lie. rc stays 0: the owner abstained, it did
    # not fail, and turning a permission mismatch into an hourly red trains operators to ignore the unit.
    # ⛔ THE NOTE NAMES WHAT THE OWNER REPORTED, NEVER A CAUSE IT CANNOT KNOW. An abstention is reached by
    # TWO paths — an unlistable ROOT and an unreadable ENTRY — and the earlier wording asserted the first
    # ("a matched _work root could not be listed") for both: MEASURED on a fully listable root whose only
    # entry held a mode-0000 subtree (`roots=1 … census=abstained`), the record named a root permission
    # problem that did not exist and pointed the operator at the wrong remedy. The remedy differs per
    # path, so the note does not guess: it states the tally and says the count is unknown.
    if [ "$_rw_census" = "abstained" ]; then
        log_line "disk-reaper: ⚠️  class=runner-work ABSTAINED — nothing under a matched _work root could be CLASSIFIED (${RW_UNMEAS:-?} entr$( [ "${RW_UNMEAS:-0}" = 1 ] && printf 'y' || printf 'ies')/root$( [ "${RW_UNMEAS:-0}" = 1 ] && printf '' || printf 's') could not be MEASURED — a read failure, a watchdog, a root that changed under the pass, a symlinked root this class will not follow, or an inexpressible default seam), so the owner's candidates=0 is an ABSTENTION, not a measurement (the entries were KEPT)"
        NOTE_RW="${NOTE_RW}${NOTE_RW:+; }the runner-work census ABSTAINED: ${RW_UNMEAS:-?} entr$( [ "${RW_UNMEAS:-0}" = 1 ] && printf 'y' || printf 'ies')/root$( [ "${RW_UNMEAS:-0}" = 1 ] && printf '' || printf 's') could not be measured (a read failure, a watchdog, a root that changed under the pass, a symlinked root, or an inexpressible default seam) and nothing was classified, so the candidate count is UNKNOWN, not 0"
        RW_ABSTAINED=1
    fi
    # ⛔ A PARTLY-UNREADABLE POPULATION IS STILL AN ABSTENTION, ONE STATE OVER. `census=abstained` only
    # covers the case where NOTHING was reached (`kept`/`retained`/`reaped`/`failed`/`gone` all zero, so no
    # entry was classified), which is why a pass that read one root and could
    # not read another published `census=ok` and landed as `verdict_runner_work=ok` — MEASURED on two
    # roots (one readable with a dead entry, one mode 0111): `candidates=1 unmeasurable=1 census=ok`, so
    # the unread root's dead checkouts were invisible to the one field an operator reads. The count that
    # WAS measured is kept (it is a LOWER BOUND, and withdrawing it would hide real work), and the
    # verdict is the distinct token, so nothing keying on `ok` inherits the lie. rc stays 0.
    if [ "$_rw_census" = "partial" ]; then
        # ⛔ THE SAME "NAME WHAT YOU KNOW" RULE AS THE ABSTAINED ARM (#3057 review cycle 3, P2): the owner's
        # `unmeasurable=` has SIX causes now (an unreadable entry, an unlistable root, a root REPLACED under the
        # pass, a bounded walk out of time, a SYMLINKED root this class will not follow, and an inexpressible
        # default seam — #3057 added the last two), and this note said "could not be read" for all of them — MEASURED on a partly-swapped
        # population: `kept=1 unmeasurable=1 census=partial` rendered as "1 entry/root could not be read",
        # sending an operator to a permissions fault that did not exist while the real state (a `_work` moved
        # aside, so that half of the class is INERT) appeared nowhere. It states the tally and the possible
        # causes, and never picks one.
        log_line "disk-reaper: ⚠️  class=runner-work census PARTIAL — ${RW_UNMEAS:-?} entr$( [ "${RW_UNMEAS:-0}" = 1 ] && printf 'y' || printf 'ies')/root$( [ "${RW_UNMEAS:-0}" = 1 ] && printf '' || printf 's') could not be MEASURED (a read failure, a watchdog, a root that changed under the pass, a symlinked root this class will not follow, or an inexpressible default seam), so candidates=$_rw_cand is a LOWER BOUND, not the population (the unmeasured ones were KEPT)"
        NOTE_RW="${NOTE_RW}${NOTE_RW:+; }the runner-work census is PARTIAL: ${RW_UNMEAS:-?} entr$( [ "${RW_UNMEAS:-0}" = 1 ] && printf 'y' || printf 'ies')/root$( [ "${RW_UNMEAS:-0}" = 1 ] && printf '' || printf 's') could not be measured (a read failure, a watchdog, a root that changed under the pass, a symlinked root, or an inexpressible default seam), so the candidate count is a LOWER BOUND"
        RW_PARTIAL=1
    fi
    if [ "$_rw_census" = "ok" ] || [ "$_rw_census" = "partial" ]; then
        case "${_rw_cand:-}" in
            ''|*[!0-9]*) : ;;
            *) CAND_RW="$_rw_cand"; HAVE_RW_CAND=1 ;;
        esac
    fi
    # ⛔ A VANISHED POPULATION IS A FACT AND NEEDED ITS OWN CHANNEL (#3057 review, P2). The owner counts
    # `gone=` and feeds it into its census decision; cases (s)/(t) exist to keep "the entry/root no longer
    # exists" OUT of `unmeasurable=`, because a gone root is a fact about the box, not a doubt about
    # permissions. But the entry point never lifted the field, so a pass whose whole population vanished
    # recorded `candidates_runner_work=0 verdict_runner_work=ok` — byte-identical to a sink that was simply
    # empty. Carried in `gone_runner_work=` AND named here, because the field alone does not tell an
    # operator that the sink moved under the pass.
    case "${GONE_RW:-?}" in
        ''|*[!0-9]*) : ;;                       # unanswered: never invent a tally
        *) [ "$GONE_RW" -gt 0 ] && NOTE_RW="${NOTE_RW}${NOTE_RW:+; }${GONE_RW} entr$( [ "$GONE_RW" = 1 ] && printf 'y' || printf 'ies')/root$( [ "$GONE_RW" = 1 ] && printf '' || printf 's') VANISHED during the pass (a job finished and the runner cleaned its own checkout); nothing under them was measured or removed — a fact about the box, not an abstention; see gone_runner_work" ;;
    esac
    # ⛔ NOTHING REMOVED MEANS THE DELTA IS NOT OURS. Another lane (or a runner finishing a job, or the
    # runner's own cleanup) moves `df` inside the window; crediting it would report a reclaim this class
    # did not cause — the false credit `df`-instead-of-`du` was adopted to stop, arriving through the
    # other door. The observation is still reported, AS an observation (`df_raw`), and named in the note.
    # ⛔ AND IT IS ONLY TRUE WHEN THE OWNER ANSWERED (#3057 review, P1). "Removed nothing" is a claim
    # about the LEDGER, so it may only be made on the owner's own `reaped=0`. A sweep cut short by
    # `CLASS_TIMEOUT` prints no SUMMARY, so `_rw_reaped` is the COERCED 0 — and this arm then asserted the
    # class had removed NOTHING while attributing the delta it had just caused to "another process".
    # MEASURED with a stub owner that removes 40 MB and exits 124: the record read
    # `freed_mb_runner_work=0` beside `note_runner_work=nothing removed: the 40MB df change belongs to
    # another process`. On a deleter that sentence is the opposite of what happened, so an unanswered
    # ledger now reports the delta as UNMEASURED and names it as possibly this class's OWN.
    if [ "$_rw_reaped" = 0 ] && ! is_dry; then
        if [ "${HAVE_RW_REAPED:-0}" = 1 ]; then
            if [ "$raw" != 0 ]; then
                _rw_why="nothing removed: the ${raw}MB df change belongs to another process (not attributed)"
                NOTE_RW="${NOTE_RW}${NOTE_RW:+; }$_rw_why"
            fi
        else
            _rw_why="CUT SHORT (rc=$rc): reap-runner-work.sh never answered reaped=, so what it removed is UNMEASURED"
            [ "$raw" != 0 ] && _rw_why="$_rw_why — the ${raw}MB df change MAY BE ITS OWN (unattributed; this is NOT proof another process caused it)"
            NOTE_RW="${NOTE_RW}${NOTE_RW:+; }$_rw_why"
            # ⛔ AND THE BYTES ARE UNATTRIBUTABLE, NOT ZERO (#3057 review, P2). `reaped_runner_work=?` alone
            # was not enough: this arm still published `freed=0` under `DF_RW_OK=$MEASURED`, so the record read
            # `freed_mb_runner_work=0` — a MEASURED zero — for a sweep that really did delete an entry and
            # whose `df` delta may well be its own. The note was then the only place that admitted the figure
            # was unknown, and `freed_mb_unmeasured` (which the pass total and the under-reclaim sum read)
            # stayed empty. MEASURED before the flag: a stub owner removes 20 MB and exits 124 ⇒
            # `freed_mb=0  freed_mb_unmeasured=  freed_mb_runner_work=0  reaped_runner_work=?`.
            RW_FREED_UNATTRIB=1
        fi
        freed=0
    fi
    RC_RW="$(worst_rc "$RC_RW" "$(delegate_rc runner-work "$rc")")"
    if [ "$rc" -gt 0 ]; then
        _rw_why="$(note_for reap-runner-work.sh "$rc")"
        case "; ${NOTE_RW:-};" in *"; $_rw_why;"*) : ;; *) NOTE_RW="${NOTE_RW}${NOTE_RW:+; }$_rw_why" ;; esac
    fi
    VERDICT_RW="$(class_verdict "$RC_RW")"
    # ⛔ THE CENSUS TOKEN NEVER OUTRANKS A REAL FAILURE. `removal-failed` (rc 4) and `fail-closed` (rc 3)
    # CO-OCCUR with `census=partial` — one unreadable entry plus one removal that FAILED is exactly the
    # state that produces both — and the earlier unconditional override replaced the failure with
    # `partial`, which both readers then print under the benign ⚠️ symbol. MEASURED (one entry whose child
    # is mode 0000, one whose child is mode 0555): rc=4, `verdict=partial`, and `removal-failed` survived
    # only in `detail=`. `abstained` cannot collide (its owner exits 0), but the guard is written for the
    # whole class of census tokens so a third one cannot reintroduce it: a verdict is replaced ONLY when
    # the pass itself has nothing worse to say.
    case "$VERDICT_RW" in
        ok)
            [ "$RW_ABSTAINED" = 1 ] && VERDICT_RW="abstained"
            [ "$RW_PARTIAL" = 1 ] && VERDICT_RW="partial" ;;
    esac
    DF_RW_OK="$MEASURED"; RAW_RW="$raw"
    # ⛔ AN UNANSWERED LEDGER LEAVES THE CLASS'S FIGURE UNATTRIBUTABLE, so it is `unmeasured` and not a 0.
    # `_rc` renders `unmeasured`, and `freed_mb_unmeasured` then NAMES runner-work so no reader — and no
    # under-reclaim sum — inherits a fabricated zero from a pass that deleted something it could not count.
    [ "${RW_FREED_UNATTRIB:-0}" = 1 ] && DF_RW_OK=0
    if is_dry; then FREED_RW=0; else FREED_RW="$freed"; fi
    # The owner's `candidates=` is the count; the `REAP` rows carry the BYTES, so they are scanned for the
    # would-free figure and the named list. ⛔ A row whose size the owner could not measure (`?`) is still
    # a CANDIDATE — `continue`-ing on a non-numeric size is how a class with real work reports
    # `candidates=0 ok=1`, the unmeasured-reads-as-nothing false PASS the venv arm already removed.
    if is_dry; then
        while IFS= read -r line; do
            case "$line" in
                "REAP "*)
                    size="$(printf '%s' "$line" | awk '{for(i=1;i<=NF;i++) if ($i ~ /^[0-9]+MB$/) {print $i; exit}}')"
                    # The path is the REMAINDER of the line after the verb, the reason and the size —
                    # not `$NF`, which truncated a path containing a space (the worktree arm's defect).
                    path="$(printf '%s' "$line" | sed -E 's/^ *REAP +[^ ]+ +[^ ]+ +//')"
                    size="${size%MB}"
                    all_c=$((all_c + 1))
                    case "$size" in
                        ''|*[!0-9]*) cands="${cands}${cands:+
}disk-reaper: WOULD-REMOVE class=runner-work (? bytes unmeasured — the owner could not size it) ${path}" ;;
                        *) WOULD_RW=$((WOULD_RW + size))
                           cands="${cands}${cands:+
}disk-reaper: WOULD-REMOVE class=runner-work ${size}MB ${path} (du estimate; no content written for >= ${RUNNER_MIN_AGE}s — retained whatever their age: ${_rw_retained_names:-the WORK_LAYOUT retain set, see retained= on the owner line})" ;;
                    esac ;;
            esac
        done <<<"$rows"
        # The tally is authoritative when the owner answered it. The row count is the fallback ONLY for a
        # SUMMARY that EXISTED and did not answer (a `candidates=` token this lift cannot parse) — never
        # an invented 0.
        # ⛔ A MISSING SUMMARY IS A KILLED SWEEP, NOT A TRUNCATED LINE, AND ITS ROWS ARE A PARTIAL COUNT.
        # The owner prints its SUMMARY unconditionally on every path that reaches the end, so the only way
        # `$_rw_line` is empty is that the owner never got there — it is bounded by `CLASS_TIMEOUT`
        # (`run_class`), and a `--dry-run` is deliberately unbounded by its own `REAP_RW_BUDGET_SECONDS`,
        # with up to one `du` per candidate. Publishing the rows in hand as `candidates=` then states a
        # PARTIAL count as a total, which is the false-measurement shape the arm 40 lines above forbids by
        # name ("a killed sweep … is `?`"). `candidates_runner_work` records `?` instead, and the
        # partial rows are still NAMED above as WOULD-REMOVE lines, so nothing an operator needs is lost.
        if [ "$HAVE_RW_CAND" != 1 ] && [ -n "$_rw_line" ]; then
            CAND_RW="$all_c"; [ "$all_c" -gt 0 ] && HAVE_RW_CAND=1
        fi
        [ -n "$cands" ] && log_line "$cands"
        # ⛔ `kept=` IS NOT A DECISION AND `unmeasurable=` IS AN ABSTENTION — both are on the line, so an
        # operator reading the class line alone can tell "ten entries were written within the floor" from
        # "ten entries could not be measured at all" (the second is a broken probe or a root that moved, not a
        # healthy box — so the SERVER of that pair names the causes rather than guessing which).
        log_line "disk-reaper: class=runner-work rc=$RC_RW verdict=$VERDICT_RW mode=dry-run candidates=$(_tally_num "$HAVE_RW_CAND" "$CAND_RW") would_free_du=${WOULD_RW}MB (du estimate) freed_df=0MB min_age=${RUNNER_MIN_AGE}s retained=${_rw_retained:-?} kept=$(_tally_num "$HAVE_RW_CAND" "${_rw_kept:-?}") unmeasurable=$RW_UNMEAS roots=${_rw_roots:-?} gone=$(_tally_num "$HAVE_RW_GONE" "$GONE_RW")"
    else
        if [ "${DF_RW_OK:-0}" = 1 ]; then
            log_line "disk-reaper: class=runner-work rc=$RC_RW verdict=$VERDICT_RW mode=apply freed_df=${FREED_RW}MB df_raw=${RAW_RW}MB (df delta) candidates=$(_tally_num "$HAVE_RW_CAND" "$CAND_RW") reaped=$(_tally_num "$HAVE_RW_REAPED" "$REAPED_RW") gone=$(_tally_num "$HAVE_RW_GONE" "$GONE_RW") retained=${_rw_retained:-?} unmeasurable=$RW_UNMEAS min_age=${RUNNER_MIN_AGE}s roots=${_rw_roots:-?}"
        else
            # ⛔ TWO DIFFERENT REASONS, never one sentence for both: `df` COULD NOT ANSWER, versus `df`
            # answered and the ledger is what is missing. The second is the CUT-SHORT arm, where blaming
            # `df` would be a false cause with a wasted remedy (#3057 review, P2).
            if [ "${RW_FREED_UNATTRIB:-0}" = 1 ]; then
                _rw_dfdesc="df_raw=${RAW_RW}MB (df ANSWERED, but the owner never did — the delta is NOT ATTRIBUTABLE, so none of it is reported as a measured zero)"
            else
                _rw_dfdesc="df_raw=? (df could not answer — this is NOT a measured zero)"
            fi
            log_line "disk-reaper: class=runner-work rc=$RC_RW verdict=$VERDICT_RW mode=apply freed_df=unmeasured $_rw_dfdesc candidates=$(_tally_num "$HAVE_RW_CAND" "$CAND_RW") reaped=$(_tally_num "$HAVE_RW_REAPED" "$REAPED_RW") gone=$(_tally_num "$HAVE_RW_GONE" "$GONE_RW") retained=${_rw_retained:-?} unmeasurable=$RW_UNMEAS min_age=${RUNNER_MIN_AGE}s roots=${_rw_roots:-?}"
        fi
    fi
    return 0
}


# ── class: runner-cache (the CI runners' per-install PACKAGE CACHE; agent-infra#4168) ───────────
# MEASURED (2026-11-19, five cells): every runner install keeps its own unbounded `.cache` under the
# install root — `/opt/gh-runner-x64/.cache` **40.7 GB**, `/opt/gh-runner-cell4/.cache` 38.1 GB,
# `/opt/gh-runner-x64-4/.cache` **50.1 GB** on cell-2, five installs at 13–27 GB on cell-1. A one-pass
# RECURSIVE DELETE of the installs' `.cache` reclaimed **≈445 GB across those five boxes** (cell-4 went
# 2.3 GB → 116 GB free) and no work was lost. ⛔ THE COMMAND IS NOT SPELLED HERE ON PURPOSE: T6 of
# `disk-reaper.test.sh` pins that THIS entry point owns no delete rule (its only recursive delete is
# its own lock), so writing the operator's one-liner into this comment reddens a static pin that is
# correct — the fix is to keep the prose, not to relax the pin. Spelled in full in `docs/ops/disk-reaper.md`.
# ⛔ IT IS A PIPELINE DEFECT, NOT TIDINESS: the runner ceiling is
# DISK-BOUND (`per_runner_disk_mb ≈ 8409`, `DISK_RESERVE_MB = 20480` in `runner_autoscale.py`), so at
# 2–8 GB free `by_disk` pins the ceiling to **1** and the box cannot add capacity (#4004 is the same
# symptom from the other side). None of the five classes above matched this sink, so the hourly pass
# reported `ignored-artifact:89 … live-process:2` and reclaimed 187 MB while a 40 GB cache sat there.
#
# ⛔ THE SAFETY PROPERTY IS "NEVER DELETE A LIVE JOB'S WORK", and it lives in the OWNER
# (`scripts/reap-runner-cache.sh`), not here: an install with a job in flight has NOTHING removed from
# its work sinks — `_work/_temp`, `_diag` — and is counted `skipped_live` only when its `.cache` was NOT
# pruned (a pruned cache reads `skipped_live=0` on that install; the sinks are untouched either way), and
# an install whose liveness cannot be proved is KEPT (fail-closed). ⛔ THE CACHE IS THE ONE SINK THAT IS
# NOT SKIPPED BY LIVENESS (#4216): it is bounded by SIZE instead, because a package cache is
# content-addressed and regenerates while a work sink does not. This arm only measures the delta and
# reports the numbers — it contains no `rm`, as it does for every other class.
#
# ⛔ TWO CADENCES, ONE POLICY (§SCHEDULING above): the hourly pass runs this class with the others; the
# `--size-trigger` pass runs it ALONE, every 10 minutes, but only when free space is below
# `RUNNER_CACHE_TRIGGER_FREE_MB`, and always capped at `RUNNER_CACHE_PASS_CAP_MB`.
#
# glob_df_targets <glob-list>... — ONE existing directory per distinct filesystem the lists can reach.
# The same rule (and the same defect history) as `rw_df_targets` above, which is left exactly as it was
# — this class has TWO glob lists (installs and the shared root) and both can be on different mounts, so
# it needs the parameterised form. Same three decisions: per filesystem (a runner farm can straddle two
# mounts, and one delta taken on the first target reports 0MB for gigabytes reclaimed from the second),
# no glob EXPANSION (the static prefix before the first metacharacter is walked up to something that
# exists), and `set -f` around the split so a matched pattern cannot arrive as twelve words.
glob_df_targets() {
    local _list g p dev seen=" " _had_f=0
    case $- in *f*) _had_f=1 ;; esac
    set -f
    for _list in "$@"; do
        [ -n "$_list" ] || continue
        for g in $_list; do
            p="${g%%[*?]*}"
            [ -n "$p" ] || p="/"
            case "$p" in /*) ;; *) p="${HOME:-/}" ;; esac
            while [ -n "$p" ] && [ "$p" != "/" ] && [ ! -d "$p" ]; do p="$(dirname "$p")"; done
            [ -d "$p" ] || p="${HOME:-}"
            [ -d "$p" ] || p="/"
            dev="$(fs_dev "$p")"
            case "$seen" in *" ${dev:-?} "*) continue ;; esac
            seen="$seen${dev:-?} "
            printf '%s\n' "$p"
        done
    done
    [ "$_had_f" = 1 ] || set +f
}

# rc_df_targets — the filesystems this class's sinks live on (installs AND the shared root).
rc_df_targets() { glob_df_targets "$RUNNER_CACHE_GLOBS" "$RUNNER_CACHE_SHARED_GLOBS"; }

# min_resolve_trigger_mb <glob-list> — the STRICTEST derived trigger across the filesystems ONE sink
# kind's globs reach, or nothing when none can be measured. The class takes ONE number per gate, so a
# set that straddles two mounts must be reduced; the MINIMUM is the reduction that can never be larger
# than any member's own relative reserve, so it cannot reap a warm cache on a mount whose reserve is
# satisfied (see the derivation in `reap_runner_cache`).
min_resolve_trigger_mb() {
    local _tgt _thr _min=""
    while IFS= read -r _tgt; do
        [ -n "$_tgt" ] || continue
        _thr="$(resolve_trigger_mb "$_tgt")"
        case "$_thr" in ''|*[!0-9]*) continue ;; esac
        if [ -z "$_min" ] || [ "$_thr" -lt "$_min" ]; then _min="$_thr"; fi
    done <<<"$(glob_df_targets "$1")"
    printf '%s' "$_min"
}

# size_trigger_gate — decide whether a `--size-trigger` pass runs the class, and RECORD the reading.
# Sets TRIGGER_FIRES (1/0) and TRIGGER_READING (the numbers, printed and carried into `detail=`).
# ⛔ THE READING IS PRINTED WHETHER OR NOT IT FIRES (agent-infra#2344): "the pass did nothing" and
# "the pass could not see anything" are different states, and only the number tells them apart.
# ⛔ AN UNREADABLE `df` FIRES THE PASS. The gate exists to avoid LOAD, not to provide safety — the
# owner's idle proof is the safety — and a box whose `df` cannot answer is the box where the reserve is
# least knowable, so refusing to reap there would be the inert-enforcer shape this whole reaper exists
# to remove. It is reported as `df-unreadable` so nobody reads it as a measurement.
TRIGGER_FIRES=0
TRIGGER_READING=""
size_trigger_gate() {
    local tgt kb mb thr low=0 unread=0 parts="" first=""
    TRIGGER_FIRES=0
    while IFS= read -r tgt; do
        [ -n "$tgt" ] || continue
        kb="$(free_kb_for_path "$tgt")"
        if [ -z "$kb" ]; then
            unread=1; parts="${parts}${parts:+, }${tgt}=<unreadable>"; continue
        fi
        mb=$(( kb / 1024 ))
        [ -n "$first" ] || first="$mb"
        # ⛔ THE THRESHOLD IS PER TARGET, BECAUSE THE DEFAULT IS A FRACTION OF THAT FILESYSTEM'S
        # CAPACITY. One box-wide number is right for an explicit operator MB and wrong for a derived
        # one: a 2 TB mount and a 4 GB tmpfs demand very different reserves for the same percentage.
        thr="$(resolve_trigger_mb "$tgt")"
        case "$thr" in
            ''|*[!0-9]*)
                # No capacity readable for a target whose FREE was readable: cannot judge the reserve,
                # so fire — the same direction (and the same reasoning) as the `df-unreadable` arm.
                low=1; parts="${parts}${parts:+, }${tgt}=${mb}MB($(( mb / 1024 ))GB)/thr-unreadable"; continue ;;
        esac
        [ "$mb" -lt "$thr" ] && low=1
        # MB is the reading; GB is the same number in the unit an operator thinks in. Both are printed
        # because "40960 MB" and "40 GB" being the same value is exactly the thing a reader should not
        # have to do in their head at 2 GB free. The EFFECTIVE threshold is printed beside it, because
        # with a relative default the number a reader needs is not the one in the unit file.
        parts="${parts}${parts:+, }${tgt}=${mb}MB($(( mb / 1024 ))GB)"
    done <<<"$(rc_df_targets)"
    # The resolved trigger for the record: an explicit dial verbatim, else the derived value for the
    # first target (what an operator would read off the unit).
    local _thr_shown; _thr_shown="$(resolve_trigger_mb "$STATE_DIR")"
    case "$_thr_shown" in ''|*[!0-9]*) _thr_shown="${RUNNER_CACHE_TRIGGER_FREE_MB:-unreadable}" ;; esac
    if [ -z "$parts" ]; then parts="<no target>"; fi
    if [ "$unread" = 1 ]; then
        TRIGGER_FIRES=1
        TRIGGER_READING="reason=df-unreadable free=${parts} threshold_mb=${_thr_shown}"
        log_line "disk-reaper: ⛔ size-trigger: free space could not be measured (${parts}) — the trigger FIRES rather than skip, because the owner's idle proof (not this gate) is what makes the pass safe"
        return 0
    fi
    if [ "$low" = 1 ]; then
        TRIGGER_FIRES=1
        TRIGGER_READING="free=${parts} threshold_mb=${_thr_shown} fired=below-threshold"
        log_line "disk-reaper: size-trigger FIRED — ${TRIGGER_READING}"
    else
        TRIGGER_FIRES=0
        TRIGGER_READING="free=${parts} threshold_mb=${_thr_shown} fired=no"
        log_line "disk-reaper: size-trigger NOT fired — ${TRIGGER_READING} (no class runs; the hourly pass still covers every class)"
    fi
    return 0
}

reap_runner_cache() {
    local out rc line rec="" tgt before after d freed=0 raw=0 MEASURED=1 _rc_cand="" _rc_roots=""
    local _rc_line="" _rc_census="" _rc_installs="" _rc_cache_mb="" _rc_reaped="" _rc_skipped=""
    local _rc_kept="" _rc_unmeas="" _rc_failed="" _rc_gone="" _rc_freed="" _rc_capped="" _rc_remaining=""
    local rows="" path size cands="" all_c=0 _rc_before_reading=""
    if [ -z "$RUNNER_CACHE_REAPER_PATH" ]; then
        log_line "disk-reaper: ⛔ class=runner-cache FAIL-CLOSED — reap-runner-cache.sh not found (looked at \$RUNNER_CACHE_REAPER, \$HOME/.pi/agent/scripts, and beside this script)"
        NOTE_RC="reap-runner-cache.sh not found"; RC_RC=3
        MISCONFIG="${MISCONFIG}${MISCONFIG:+, }runner-cache-delegate-missing"
        WANT_RC=0; VERDICT_RC="misconfigured"; DF_RC_OK=1; return 3
    fi
    # ⛔ `0` ON THIS DIAL IS TWO DECISIONS, AND ONE OF THEM IS UNSAFE IF NOBODY SAYS SO (#4169 review,
    # P3). The dial is `--size-trigger`'s threshold AND the class's own pressure gate on both arms
    # (ONE DIAL, THREE CONSUMERS above), and `size_trigger_gate` fires only on `free < threshold` — so 0
    # means "never fire" for the fast clock while it FORWARDS 0 to both class gates, which the owner
    # documents as "the gate is disabled". An operator who sets 0 to stop the 10-minute pass therefore
    # also turns the HOURLY pass into an ungated cache flusher: every idle install's warm `.cache` and the
    # shared root are reaped every hour on a box with hundreds of GB free, which is the exact tax #4168
    # removed. It is a legitimate configuration (the suite pins it to keep fixtures host-independent), so
    # it is not refused — but it is NAMED here, in the pass journal, every time it is in force, because a
    # policy that reverses on one dial must never reverse silently. To stop ONLY the fast pass, disable
    # the timer unit (`systemctl disable --now eldato-disk-reaper-cache.timer`) or `--uninstall`.
    if [ "$RUNNER_CACHE_TRIGGER_FREE_MB" = 0 ]; then
        log_line "disk-reaper: ⚠ class=runner-cache pressure gates DISARMED — DISK_REAPER_RUNNER_CACHE_TRIGGER_FREE_MB=0 forwards install_trigger_free_mb=0 shared_trigger_free_mb=0 to the class (both free-space gates OFF) and can never fire this fast pass (free < 0 is impossible). The HOURLY pass will reap warm caches ungated. This is the documented way to disable the GATE; to disable only the 10-minute CLOCK, disable the cache timer unit instead"
        log "class=runner-cache pressure gates DISARMED — DISK_REAPER_RUNNER_CACHE_TRIGGER_FREE_MB=0 forwards 0 to install_trigger_free_mb and shared_trigger_free_mb, so BOTH free-space gates are off AND this fast pass can never fire; the hourly pass reaps warm caches ungated (disable the cache timer unit to stop only the clock)"
        NOTE_RC="${NOTE_RC:+$NOTE_RC; }class pressure gates disarmed by DISK_REAPER_RUNNER_CACHE_TRIGGER_FREE_MB=0"
    fi
    # ⛔ AN EMPTY DIAL IS DERIVED HERE, ONCE PER SINK KIND, FROM THIS BOX (#4460, and P2 on #4377).
    # The class needs a number before it starts — otherwise an empty dial would reach
    # `reap-runner-cache.sh` as an empty `REAP_RC_*_TRIGGER_FREE_MB`, which its fail-closed seam rejects
    # (rc 3) on every pass — and the FIRST version resolved it ONCE from `$STATE_DIR` and forwarded that
    # one number to BOTH gates.
    # ⛔ THAT WAS TWO DERIVATION BASES UNDER ONE DIAL. `size_trigger_gate` resolves the threshold PER
    # TARGET, so on a box whose cache sinks and `$STATE_DIR` are on different mounts the gate that decided
    # to RUN and the pressure gate the class applied were different numbers, while this comment still
    # claimed "ONE DIAL, THREE CONSUMERS". Each delegate number is now resolved from ITS OWN sinks:
    # the install gate from the install globs' filesystems, the shared gate from the shared root's.
    # ⛔ WHERE A SINK SET SPANS SEVERAL FILESYSTEMS THE MINIMUM WINS, because the class applies ONE number
    # to all of them and the alternative (the maximum) would reap a warm cache on a mount whose own
    # relative reserve is satisfied — the delete direction this class must never take by accident. One
    # number per sink KIND is the delegate's own interface (`REAP_RC_*_TRIGGER_FREE_MB`); making it
    # per-install is a change to that owner, not to this caller.
    if [ -z "$RUNNER_CACHE_TRIGGER_FREE_MB" ]; then
        RUNNER_CACHE_INSTALL_TRIGGER_FREE_MB="$(min_resolve_trigger_mb "$RUNNER_CACHE_GLOBS")"
        RUNNER_CACHE_SHARED_TRIGGER_FREE_MB="$(min_resolve_trigger_mb "$RUNNER_CACHE_SHARED_GLOBS")"
        case "$RUNNER_CACHE_INSTALL_TRIGGER_FREE_MB" in ''|*[!0-9]*) RUNNER_CACHE_INSTALL_TRIGGER_FREE_MB=4096 ;; esac
        case "$RUNNER_CACHE_SHARED_TRIGGER_FREE_MB" in ''|*[!0-9]*) RUNNER_CACHE_SHARED_TRIGGER_FREE_MB=4096 ;; esac
        log_line "disk-reaper: runner-cache trigger is RELATIVE (${RUNNER_CACHE_TRIGGER_FREE_PCT}% of each sink filesystem's capacity, floor ${RUNNER_CACHE_TRIGGER_FREE_FLOOR_MB}MB, clamped below capacity) — resolved PER SINK: install_trigger_free_mb=${RUNNER_CACHE_INSTALL_TRIGGER_FREE_MB} (from the install globs) shared_trigger_free_mb=${RUNNER_CACHE_SHARED_TRIGGER_FREE_MB} (from the shared root). Set DISK_REAPER_RUNNER_CACHE_TRIGGER_FREE_MB to override both with one operator number"
    fi
    # df BEFORE, per distinct filesystem (the installs and the shared root can be on different mounts).
    while IFS= read -r tgt; do
        [ -n "$tgt" ] || continue
        before="$(free_kb_for_path "$tgt")"
        if [ -n "$before" ]; then rec="${rec}${rec:+
}${tgt}	${before}"; else MEASURED=0; fi
    done <<<"$(rc_df_targets)"
    # The seams travel as the OWNER's operands (`env` keeps them per-invocation; a class never mutates
    # the pass's own environment), and the explicit-vs-default fact with them: an operator who ASSERTED
    # a layout that is not there must get a refusal, while a box with no runners gets a measurement.
    run_class env REAP_RC_GLOBS="$RUNNER_CACHE_GLOBS" REAP_RC_EXPLICIT="$RUNNER_CACHE_GLOBS_EXPLICIT" \
              REAP_RC_SHARED_GLOBS="$RUNNER_CACHE_SHARED_GLOBS" \
              REAP_RC_MIN_CACHE_MB="$RUNNER_CACHE_MIN_MB" \
              REAP_RC_SCRATCH_DAYS="$RUNNER_CACHE_SCRATCH_DAYS" \
              REAP_RC_LOG_DAYS="$RUNNER_CACHE_LOG_DAYS" \
              REAP_RC_JOB_WINDOW_S="$RUNNER_CACHE_JOB_WINDOW" \
              REAP_RC_INSTALL_TRIGGER_FREE_MB="$RUNNER_CACHE_INSTALL_TRIGGER_FREE_MB" \
              REAP_RC_SHARED_TRIGGER_FREE_MB="$RUNNER_CACHE_SHARED_TRIGGER_FREE_MB" \
              REAP_RC_STATE_DIR="$STATE_DIR" \
              bash "$RUNNER_CACHE_REAPER_PATH" "$(mode_flag)" --max-mb "$RUNNER_CACHE_PASS_CAP_MB"
    out="$CLASS_OUT"; rc="$CLASS_RC"
    # df AFTER, paired with each BEFORE by PATH (bash 3.2 has no associative array).
    while IFS="	" read -r tgt before; do
        [ -n "$tgt" ] || continue
        after="$(free_kb_for_path "$tgt")"
        if [ -n "$before" ] && [ -n "$after" ]; then
            d=$(( (after - before) / 1024 )); raw=$((raw + d))
            [ "$d" -lt 0 ] && d=0; freed=$((freed + d))
            # ⛔ THE READING, BOTH SIDES OF IT (agent-infra#2344). An operator's first question after a
            # reclaim is "how much free space did this actually buy", and the answer is the `df` pair,
            # never a `du` sum. Printed per filesystem because a farm can straddle two.
            log_line "disk-reaper: class=runner-cache disk=$tgt free_mb_before=$(( before / 1024 )) free_mb_after=$(( after / 1024 )) free_gb_before=$(( before / 1024 / 1024 )) free_gb_after=$(( after / 1024 / 1024 )) (df reading, not a du estimate)"
        else
            MEASURED=0
        fi
    done <<<"$rec"
    log_line "$out"
    rows="$out"
    # ── the owner's own ledger, lifted (never re-derived) ───────────────────────────────────────
    _rc_line="$(grep -F 'SUMMARY class=runner-cache' <<<"$out" | tail -1)"
    _rc_census="$(kv_field "$_rc_line" census)"
    _rc_installs="$(kv_field "$_rc_line" installs)"
    _rc_cache_mb="$(kv_field "$_rc_line" cache_mb)"
    _rc_cand="$(kv_field "$_rc_line" candidates)"
    _rc_reaped="$(kv_field "$_rc_line" reaped)"
    _rc_skipped="$(kv_field "$_rc_line" skipped_live)"
    _rc_kept="$(kv_field "$_rc_line" kept)"
    _rc_unmeas="$(kv_field "$_rc_line" unmeasurable)"
    _rc_failed="$(kv_field "$_rc_line" failed)"
    _rc_gone="$(kv_field "$_rc_line" gone)"
    _rc_capped="$(kv_field "$_rc_line" capped)"
    _rc_remaining="$(kv_field "$_rc_line" remaining)"
    # ⛔ `skipped_live` IS THE FIELD THAT MATTERS MOST ON THIS CLASS, and it is a DECISION, not a
    # failure: it is how many PATHS the class DECLINED to prune — an install's `.cache`, a
    # `_work/_temp`/`_diag` entry, or the shared per-box root. ⛔ It is NOT a liveness count —
    # since #4216 a live install whose cache WAS pruned counts 0 here, and its work sinks are untouched
    # regardless — and it is NOT every not-pruned path either: an unmeasurable one counts in
    # `unmeasurable=`, and an over-bound one with nothing removable in `kept=`. §record_body points at the
    # owner's arms rather than restating them (every restatement was a completeness claim, and the
    # `SKIPPED_LIVE` increments are the authority). Published so "the cache is still 40 GB" has an answer
    # other than "the reaper is broken".
    case "${_rc_skipped:-}" in
        ''|*[!0-9]*) : ;; *) HAVE_RC_SKIPPED=1; SKIPPED_LIVE_RC="$_rc_skipped" ;;
    esac
    case "${_rc_reaped:-}" in
        ''|*[!0-9]*) : ;; *) HAVE_RC_REAPED=1; REAPED_RC="$_rc_reaped" ;;
    esac
    case "${_rc_unmeas:-}" in
        ''|*[!0-9]*) : ;; *) RC_UNMEAS="$_rc_unmeas" ;;
    esac
    case "${_rc_cache_mb:-}" in
        ''|*[!0-9]*) : ;; *) RC_CACHE_MB="$_rc_cache_mb" ;;
    esac
    case "${_rc_capped:-}" in
        0|1) RC_CAPPED="$_rc_capped" ;;
    esac
    [ "$RC_CAPPED" = 1 ] && NOTE_RC="${NOTE_RC}${NOTE_RC:+; }the pass stopped at the per-pass cap (${RUNNER_CACHE_PASS_CAP_MB}MB); ${_rc_remaining:-?} candidate(s) remain for the next tick"
    [ -n "${_rc_unmeas:-}" ] && [ "${_rc_unmeas:-0}" -gt 0 ] 2>/dev/null && \
        NOTE_RC="${NOTE_RC}${NOTE_RC:+; }${_rc_unmeas} candidate(s) KEPT as UNMEASURED (the owner could not answer — an unreadable mtime, a symlinked cache, or no process census)"
    # ⛔ AN EXPLICIT GLOB LIST THAT MATCHED NOTHING IS `misconfigured`, NEVER A MEASURED ZERO — the same
    # rule (and the same shape) as `venv-no-repo` and `runner-work-no-root`: a class that scanned
    # NOTHING is not a pass, and the remedy is different from "the box has no runners".
    # ⛔ AND "MATCHED NOTHING" MEANS "MATCHED NO INSTALL", NOT "MATCHED NO DIRECTORY" (#4169 review,
    # BLOCKING). The owner now refuses BOTH shapes with `census=no-roots` — no directory at all, and
    # directories of which none carries `bin/Runner.Listener` — because the second one used to fall
    # through to the measured-empty line and exit 0 while the record read `verdict=ok`.
    # ⛔ A REFUSED ROOT IS NOT A MISSING ROOT, AND IT IS NOT `ok` EITHER (#4169 review, BLOCKING). The
    # owner refuses a matched SHARED root that is — or contains — a runner INSTALL (the seam is one
    # component short: `$RUNNER_ROOT` for `$RUNNER_ROOT/_cache`), removes nothing and exits 3. Without
    # this arm the record said `verdict_runner_cache=ok installs=0 candidates=0` — an inert class
    # reporting health over a cache root nobody covered — because the owner's documented refusal published
    # no state the entry point could read. `refused` is that state: same rc, same `misconfigured` class as
    # the sibling `runner-work-root-refused`, DIFFERENT note, because the remedy is a one-token glob fix
    # and never "widen it".
    if [ "$_rc_census" = "refused" ]; then
        log_line "disk-reaper: ⛔ class=runner-cache FAIL-CLOSED — a matched SHARED cache root was REFUSED because it IS (or CONTAINS) a runner INSTALL; sweeping it is the 'one component short' error (e.g. '$RUNNER_ROOT' for '$RUNNER_ROOT/_cache'), so nothing was removed"
        NOTE_RC="a matched root under DISK_REAPER_RUNNER_CACHE_SHARED_GLOBS was REFUSED because it is — or contains — a runner INSTALL (bin/Runner.Listener): the seam is one component short (e.g. '/opt' for '/opt/_cache'), nothing was swept; fix the glob, do not widen it"; RC_RC=3
        MISCONFIG="${MISCONFIG}${MISCONFIG:+, }runner-cache-root-refused"
        WANT_RC=0; VERDICT_RC="misconfigured"; DF_RC_OK=1; return 3
    fi
    if [ "$_rc_census" = "no-roots" ]; then
        log_line "disk-reaper: ⛔ class=runner-cache FAIL-CLOSED — no directory matched DISK_REAPER_RUNNER_CACHE_GLOBS ('$RUNNER_CACHE_GLOBS'), and it was set EXPLICITLY; a class that scans nothing is NOT a pass"
        NOTE_RC="no runner install matched DISK_REAPER_RUNNER_CACHE_GLOBS"; RC_RC=3
        MISCONFIG="${MISCONFIG}${MISCONFIG:+, }runner-cache-no-root"
        WANT_RC=0; VERDICT_RC="misconfigured"; DF_RC_OK=1; return 3
    fi
    if [ "$_rc_census" = "unreadable" ]; then
        NOTE_RC="${NOTE_RC}${NOTE_RC:+; }the process census could not be read, so NO install's liveness could be proved and nothing was removed (fail-closed)"
    fi
    # ⛔ THE COUNT IS A MEASUREMENT ONLY WHEN THE OWNER ANSWERED IT — `census=ok` AND a numeric
    # `candidates=`. Anything else is `?`, never the initialised 0 (the same rule the runner-work arm
    # records at length; a killed sweep must not read as "there was nothing to do").
    if [ "$_rc_census" = "ok" ]; then
        case "${_rc_cand:-}" in
            ''|*[!0-9]*) : ;;
            *) HAVE_RC_CAND=1; CAND_RC="$_rc_cand" ;;
        esac
    fi
    # The would-free figure and the named list come from the REAP rows (the owner's `candidates=` is
    # the COUNT; the rows are the BYTES). A row whose size the owner could not measure (`?`) is still a
    # CANDIDATE — `continue`-ing on a non-numeric size is how a class with real work reports
    # `candidates=0 ok=1`.
    if is_dry; then
        while IFS= read -r line; do
            case "$line" in
                "REAP "*)
                    size="$(printf '%s' "$line" | awk '{for(i=1;i<=NF;i++) if ($i ~ /^[0-9]+MB$/) {print $i; exit}}')"
                    # ⛔ `[^ ]*MB`, NOT `[0-9]+\??MB`. The owner emits `REAP ?MB <path> kind=…` when `du`
                    # could not size a candidate, and a digits-required pattern left the size token IN the
                    # path — the row was counted (the size branch below handles `?`) but the operator's only
                    # locator read `REAP ?MB /opt/…`, in the very branch whose comment says a `?` row "is
                    # still a CANDIDATE" (#4169 review, P3). The token never contains a space, and the
                    # pattern is anchored, so this cannot swallow any of the path.
                    path="$(printf '%s' "$line" | sed -E 's/^ *REAP +[^ ]*MB +//; s/ +kind=.*$//')"
                    size="${size%MB}"
                    all_c=$((all_c + 1))
                    case "$size" in
                        ''|*[!0-9]*) cands="${cands}${cands:+
}disk-reaper: WOULD-REMOVE class=runner-cache (? bytes unmeasured — the owner could not size it) ${path}" ;;
                        *) WOULD_RC=$((WOULD_RC + size))
                           cands="${cands}${cands:+
}disk-reaper: WOULD-REMOVE class=runner-cache ${size}MB ${path} (du estimate; the class's cache bound is a SIZE bound, so a live holder does not exempt a cache — the install with one has its WORK sinks skipped and its cache pruned down to the bound; this line is printed by a DRY RUN, and only a LIVE install's cache also gets its own WOULD-PRUNE line carrying would_prune_mb=, while under --apply the class SUMMARY carries pruned_mb=)" ;;
                    esac ;;
            esac
        done <<<"$rows"
        if [ "$HAVE_RC_CAND" != 1 ] && [ -n "$_rc_line" ]; then
            CAND_RC="$all_c"; [ "$all_c" -gt 0 ] && HAVE_RC_CAND=1
        fi
        [ -n "$cands" ] && log_line "$cands"
    fi
    VERDICT_RC="$(class_verdict "$(delegate_rc runner-cache "$rc")")"
    RC_RC="$(delegate_rc runner-cache "$rc")"
    if [ "$RC_RC" != 0 ] && [ -z "$NOTE_RC" ]; then
        NOTE_RC="$(note_for reap-runner-cache.sh "$rc")"
    elif [ "$RC_RC" != 0 ]; then
        NOTE_RC="${NOTE_RC}; $(note_for reap-runner-cache.sh "$rc")"
    fi
    DF_RC_OK="$MEASURED"; RAW_RC="$raw"
    [ "$MEASURED" = 1 ] || DF_RC_OK=0
    if is_dry; then FREED_RC=0; else
        FREED_RC="$freed"
    fi
    if is_dry; then
        log_line "disk-reaper: class=runner-cache rc=$RC_RC verdict=$VERDICT_RC mode=dry-run candidates=$(_tally_num "$HAVE_RC_CAND" "$CAND_RC") would_free_du=${WOULD_RC}MB (du estimate) freed_df=0MB installs=${_rc_installs:-?} cache_mb=${RC_CACHE_MB} skipped_live=$(_tally_num "$HAVE_RC_SKIPPED" "$SKIPPED_LIVE_RC") kept=${_rc_kept:-?} unmeasurable=${RC_UNMEAS} capped=${RC_CAPPED} scratch_days=${RUNNER_CACHE_SCRATCH_DAYS}d log_days=${RUNNER_CACHE_LOG_DAYS}d"
    elif [ "$DF_RC_OK" = 1 ]; then
        log_line "disk-reaper: class=runner-cache rc=$RC_RC verdict=$VERDICT_RC mode=apply freed_df=${FREED_RC}MB df_raw=${RAW_RC}MB (df delta) candidates=$(_tally_num "$HAVE_RC_CAND" "$CAND_RC") reaped=$(_tally_num "$HAVE_RC_REAPED" "$REAPED_RC") skipped_live=$(_tally_num "$HAVE_RC_SKIPPED" "$SKIPPED_LIVE_RC") kept=${_rc_kept:-?} unmeasurable=${RC_UNMEAS} gone=${_rc_gone:-?} capped=${RC_CAPPED} installs=${_rc_installs:-?} cache_mb=${RC_CACHE_MB} scratch_days=${RUNNER_CACHE_SCRATCH_DAYS}d log_days=${RUNNER_CACHE_LOG_DAYS}d"
    else
        log_line "disk-reaper: class=runner-cache rc=$RC_RC verdict=$VERDICT_RC mode=apply freed_df=unmeasured df_raw=? (df could not answer — this is NOT a measured zero) candidates=$(_tally_num "$HAVE_RC_CAND" "$CAND_RC") reaped=$(_tally_num "$HAVE_RC_REAPED" "$REAPED_RC") skipped_live=$(_tally_num "$HAVE_RC_SKIPPED" "$SKIPPED_LIVE_RC") kept=${_rc_kept:-?} unmeasurable=${RC_UNMEAS} capped=${RC_CAPPED} installs=${_rc_installs:-?} cache_mb=${RC_CACHE_MB}"
    fi
    return 0
}

# ── class: git-pack (the checkouts' `.git/objects/pack`; agent-infra#4451) ─────────────────────
# MEASURED (2026-11-25, five cells): `/home/cmux/tortoise/.git/objects/pack` held **58 GB / 22,147
# packs** on pi-cell-5 (22,145 of them `.promisor`), **37 GB** on pi-cell-3 and **34 GB** on pi-cell-1,
# against 1.7–1.8 GB on the two healthy cells — because those checkouts carry `gc.auto=0` and nothing
# scheduled ever consolidates the object store. `git gc` is not the remedy and is not available to this
# pass: on pi-cell-3 it fails `rc=128` on a stale 0-byte `refs/heads/p1-10360b.lock`, and it runs
# `git worktree prune` itself, which `AGENTS.md` forbids in an unattended pass.
#
# ⛔ THE SAFETY PROPERTY IS "NEVER REMOVE UNDER A LIVE GIT WRITER, AND NEVER REPACK INTO A FULL DISK",
# and it lives in the OWNER (`scripts/reap-git-packs.sh`), not here. This arm measures the `df` delta,
# lifts the owner's ledger, and reports; it contains no `rm`, exactly as it does for every other class.
#
# ⛔ AND ITS `df` DELTA IS ONLY ITS OWN WHEN IT ACTED (see the attribution gate below). Every no-work arm
# of this class exits 0 having done nothing at all — a healthy repo under both thresholds never even
# reads a process table — so crediting that arm's delta to this class would report another process's
# reclaim as this class's work, which is exactly the misreport `RW_FREED_UNATTRIB` was added for.

# gp_df_targets — ONE existing directory per distinct filesystem the named repos live on. The object
# store sits under `<repo>/.git`, so `<repo>` names the same filesystem in every layout this fleet has
# (a separate `.git` mount is possible, and harmless here: the delta is an ACCOUNTING figure, and the
# owner's own headroom gate — not this measurement — is what protects the repack).
gp_df_targets() {
    local r p dev seen=" "
    [ -n "${REPOS:-}" ] || return 0
    while IFS= read -r r; do
        [ -n "$r" ] || continue
        p="$r"
        [ -d "$p" ] || continue
        dev="$(fs_dev "$p")"
        case "$seen" in *" ${dev:-?} "*) continue ;; esac
        seen="$seen${dev:-?} "
        printf '%s\n' "$p"
    done <<<"$REPOS"
}

reap_git_pack() {
    local out rc line rec="" tgt before after d freed=0 raw=0 MEASURED=1
    local _gp_line="" _gp_cand="" _gp_tmp="" _gp_repacked="" _gp_kept="" _gp_deferred="" _gp_failed=""
    local _gp_census="" _gp_repos=""
    if [ -z "$GIT_PACK_REAPER_PATH" ]; then
        log_line "disk-reaper: ⛔ class=git-pack FAIL-CLOSED — reap-git-packs.sh not found (looked at \$GIT_PACK_REAPER, \$HOME/.pi/agent/scripts, and beside this script)"
        NOTE_GP="reap-git-packs.sh not found"; RC_GP=3
        MISCONFIG="${MISCONFIG}${MISCONFIG:+, }git-pack-delegate-missing"
        WANT_GP=0; VERDICT_GP="misconfigured"; DF_GP_OK=1; return 3
    fi
    if ! resolve_repos; then
        # The same rule the venv/worktree arms apply: a class with no repo to scan is NOT a measured
        # zero — nothing looked at the object store, so nothing may be claimed about it.
        log_line "disk-reaper: ⛔ class=git-pack FAIL-CLOSED — no repo to scan (pass --repo PATH, or set DISK_REAPER_REPOS); a class that scans nothing is NOT a pass"
        NOTE_GP="no repo to scan"; RC_GP=3
        MISCONFIG="${MISCONFIG}${MISCONFIG:+, }git-pack-no-repo"
        WANT_GP=0; VERDICT_GP="misconfigured"; DF_GP_OK=1; return 3
    fi
    # df BEFORE, per distinct filesystem.
    while IFS= read -r tgt; do
        [ -n "$tgt" ] || continue
        before="$(free_kb_for_path "$tgt")"
        if [ -n "$before" ]; then rec="${rec}${rec:+
}${tgt}	${before}"; else MEASURED=0; fi
    done <<<"$(gp_df_targets)"
    # One invocation, every repo: the owner dedupes by canonical <git-common-dir> and holds ONE lock
    # per object store, so passing the whole list keeps its accounting in one ledger instead of N.
    # ⛔ AN ARRAY, NOT A JOINED STRING: a checkout path may contain a space, and an unquoted
    # `$args` would split it into two operands — the owner would then refuse the half it could not use
    # while this class still reported the other half as covered.
    GP_REPO_ARGS=()
    while IFS= read -r line; do
        [ -n "$line" ] || continue
        GP_REPO_ARGS[${#GP_REPO_ARGS[@]}]="--repo"
        GP_REPO_ARGS[${#GP_REPO_ARGS[@]}]="$line"
    done <<<"$REPOS"
    # ⛔ NO `REAP_GP_*` TIME/AGE DIAL IS REDECLARED OR FORWARDED HERE. This class's bounds have exactly
    # ONE declaration site (`scripts/reap-git-packs.sh`), which is also the file
    # `extensions/shared/heartbeat-progress-edges.ts` registers them against; a pass-through copy in this
    # entry point would be a second declaration of one policy that the registry's forward check cannot
    # see, and the two could drift without either file changing its own default.
    run_class bash "$GIT_PACK_REAPER_PATH" $(mode_flag) ${GP_REPO_ARGS[@]+"${GP_REPO_ARGS[@]}"}
    out="$CLASS_OUT"; rc="$CLASS_RC"
    log_line "$out"
    # df AFTER, paired with each BEFORE by PATH (bash 3.2 has no associative array).
    while IFS="	" read -r tgt before; do
        [ -n "$tgt" ] || continue
        after="$(free_kb_for_path "$tgt")"
        if [ -n "$before" ] && [ -n "$after" ]; then
            d=$(( (after - before) / 1024 )); raw=$((raw + d))
            [ "$d" -lt 0 ] && d=0; freed=$((freed + d))
        else
            MEASURED=0
        fi
    done <<<"$rec"
    # ── the owner's own ledger, lifted (never re-derived) ───────────────────────────────────────
    _gp_line="$(grep -F 'SUMMARY class=git-pack' <<<"$out" | tail -1)"
    _gp_census="$(kv_field "$_gp_line" census)"
    _gp_repos="$(kv_field "$_gp_line" repos)"
    _gp_cand="$(kv_field "$_gp_line" candidates)"
    _gp_tmp="$(kv_field "$_gp_line" tmp_removed)"
    _gp_repacked="$(kv_field "$_gp_line" repacked)"
    _gp_kept="$(kv_field "$_gp_line" kept)"
    _gp_deferred="$(kv_field "$_gp_line" deferred)"
    _gp_failed="$(kv_field "$_gp_line" failed)"
    # ⛔ THE COUNT IS A MEASUREMENT ONLY WHEN THE OWNER ACTUALLY ENUMERATED A STORE, and the two
    # halves of that are SEPARATE facts — collapsing them into `census = ok` under-reported every
    # healthy cell as `candidates_git_pack=?`. `census=unread` is not a failure: the owner returns at
    # `KEEP reason=under-threshold` WITHOUT consulting the census, precisely so a busy box does not
    # switch the class off — so on the common healthy repo `unread` is the normal, measured spelling.
    # What licenses the count is `repos >= 1` (the owner increments it only after a repo's object store
    # resolved, so a skipped/ambiguous repo counts nothing) TOGETHER with a census state in the
    # measured allow-list. ⛔ AN ALLOW-LIST, NOT A DENY-LIST: `unreadable`/`library-missing`/
    # `watchdog-invalid`/`dial-invalid`/`no-repos` — and any state a future owner adds — fall through
    # to `?`, which under-reports rather than publishing the invented zero this pass has removed on
    # every other class.
    case "${_gp_census:-}" in
        ok|unread)
            # …and `repos` must be a whole number of at least one, `candidates` a whole number.
            case "${_gp_repos:-}" in
                ''|*[!0-9]*) : ;;
                0*) : ;;
                *) case "${_gp_cand:-}" in
                       ''|*[!0-9]*) : ;;
                       *) HAVE_GP_CAND=1; CAND_GP="$_gp_cand" ;;
                   esac ;;
            esac ;;
    esac
    case "${_gp_tmp:-}" in ''|*[!0-9]*) : ;; *) HAVE_GP_TMP=1; TMP_REMOVED_GP="$_gp_tmp" ;; esac
    case "${_gp_repacked:-}" in ''|*[!0-9]*) : ;; *) HAVE_GP_REPACKED=1; REPACKED_GP="$_gp_repacked" ;; esac
    case "${_gp_kept:-}" in ''|*[!0-9]*) : ;; *) GP_KEPT="$_gp_kept" ;; esac
    case "${_gp_deferred:-}" in ''|*[!0-9]*) : ;; *) GP_DEFERRED="$_gp_deferred" ;; esac
    case "${_gp_failed:-}" in ''|*[!0-9]*) : ;; *) GP_FAILED="$_gp_failed" ;; esac
    # The dry-run "would free" figure: the owner sizes nothing (`du` on a 58 GB pack directory per pass is
    # the load problem this class exists to remove) so the count is what a dry run publishes, and the
    # class line says so rather than inventing an MB figure.
    # The deferral is NAMEABLE, not implied: "a live git writer is active in a repo that has work" is a
    # different remedy from "another pass holds the lock", and both arrive as the owner's rc 7.
    case "${_gp_deferred:-}" in
        ''|*[!0-9]*|0) : ;;
        *) NOTE_GP="${NOTE_GP}${NOTE_GP:+; }${_gp_deferred} repo(s) DEFERRED — a live git writer was active (or another pass held the object store's lock), so nothing was removed or repacked there" ;;
    esac
    case "${_gp_census:-}" in
        unreadable) NOTE_GP="${NOTE_GP}${NOTE_GP:+; }the process census could not be read, so no git writer could be ruled out and NOTHING was removed or repacked (fail-closed)" ;;
        probe-unreadable|lock-uncreatable|interrupted) NOTE_GP="${NOTE_GP}${NOTE_GP:+; }the pack/lock probe could not complete (census=${_gp_census}), so candidates are UNMEASURED — nothing was removed or repacked" ;;
        library-missing|watchdog-invalid|dial-invalid|no-repos) NOTE_GP="${NOTE_GP}${NOTE_GP:+; }the owner refused at startup (census=${_gp_census}) — see its log" ;;
    esac
    case "${_gp_failed:-}" in
        ''|*[!0-9]*|0) : ;;
        *) NOTE_GP="${NOTE_GP}${NOTE_GP:+; }${_gp_failed} action(s) FAILED (a scratch removal or a repack) — see the owner's log for which" ;;
    esac
    VERDICT_GP="$(class_verdict "$(delegate_rc git-pack "$rc")")"
    RC_GP="$(delegate_rc git-pack "$rc")"
    if [ "$RC_GP" != 0 ] && [ -z "$NOTE_GP" ]; then
        NOTE_GP="$(note_for reap-git-packs.sh "$rc" git-pack)"
    elif [ "$RC_GP" != 0 ]; then
        NOTE_GP="${NOTE_GP}; $(note_for reap-git-packs.sh "$rc" git-pack)"
    fi
    DF_GP_OK="$MEASURED"; RAW_GP="$raw"
    if is_dry; then FREED_GP=0
    elif [ "${HAVE_GP_TMP:-0}" = 1 ] && [ "${HAVE_GP_REPACKED:-0}" = 1 ] \
         && [ "$(( ${TMP_REMOVED_GP:-0} + ${REPACKED_GP:-0} ))" -gt 0 ]; then
        FREED_GP="$freed"
    else
        # ⛔ DID NOTHING ⇒ THE DELTA IS NOT OURS. `DF_GP_OK=1` on purpose: the `df` DID answer, so the
        # pass must not blame it — `freed_mb_git_pack=0` is then a measurement of THIS class's effect.
        FREED_GP=0; RAW_GP=0
    fi
    if is_dry; then
        log_line "disk-reaper: class=git-pack rc=$RC_GP verdict=$VERDICT_GP mode=dry-run candidates=$(_tally_num "$HAVE_GP_CAND" "$CAND_GP") would_free_du=n/a (reclaimable delta is unknown until git repack consolidates packs) freed_df=0MB kept=${GP_KEPT} deferred=${GP_DEFERRED} failed=${GP_FAILED} census=${_gp_census:-?}"
    elif [ "$DF_GP_OK" = 1 ]; then
        log_line "disk-reaper: class=git-pack rc=$RC_GP verdict=$VERDICT_GP mode=apply freed_df=${FREED_GP}MB df_raw=${RAW_GP}MB (df delta, credited only when the class acted) candidates=$(_tally_num "$HAVE_GP_CAND" "$CAND_GP") tmp_removed=$(_tally_num "$HAVE_GP_TMP" "$TMP_REMOVED_GP") repacked=$(_tally_num "$HAVE_GP_REPACKED" "$REPACKED_GP") kept=${GP_KEPT} deferred=${GP_DEFERRED} failed=${GP_FAILED} census=${_gp_census:-?}"
    else
        log_line "disk-reaper: class=git-pack rc=$RC_GP verdict=$VERDICT_GP mode=apply freed_df=unmeasured df_raw=? (df could not answer — this is NOT a measured zero) candidates=$(_tally_num "$HAVE_GP_CAND" "$CAND_GP") tmp_removed=$(_tally_num "$HAVE_GP_TMP" "$TMP_REMOVED_GP") repacked=$(_tally_num "$HAVE_GP_REPACKED" "$REPACKED_GP") kept=${GP_KEPT} deferred=${GP_DEFERRED} failed=${GP_FAILED} census=${_gp_census:-?}"
    fi
    return 0
}

# ── class: docker (Docker's own disk: orphaned BuildKit builders, their state volumes, aged images
#    and build cache; agent-infra#4165) ──────────────────────────────────────────────────────────
# The delete policy lives in `scripts/reap-docker.sh` and NOWHERE else — this arm owns the census
# reading, the `df` attribution and the record. The two facts that make the attribution honest:
#
#   R1. THE `df` TARGET IS RESOLVED BEFORE `df_before`, from the daemon's OWN data root
#       (`REAP_DOCKER_ROOT_DIR`, else `"data-root"` in /etc/docker/daemon.json, else /var/lib/docker)
#       walked up to its nearest EXISTING ancestor — the same `free_kb_for_path` walk the other
#       classes use, because the data root may not exist yet on a fresh box and measuring its parent
#       is still the filesystem the reclaim lands on.
#   R2. THE DELTA IS CREDITED ONLY WHEN THE OWNER SAYS SOMETHING WAS RECLAIMED. `reaped > 0` or
#       `reclaimed_any = 1`; otherwise the `df` movement inside the window belongs to another process
#       (a lane finishing, a CI job pulling an image) and crediting it would report a reclaim this
#       class did not cause — the false credit `df`-instead-of-`du` was adopted to stop, arriving
#       through the other door. The raw delta is still reported, AS an observation.
#   R3. A DIFFERENT FILESYSTEM IS NOT A MEASUREMENT. The owner re-resolves the data root from the
#       DAEMON (`docker info --format '{{.DockerRootDir}}'`), which can disagree with this pass's
#       resolution — an unreadable daemon.json, a `--data-root` flag in the unit. Subtracting across
#       two filesystems reports gigabytes of another mount's traffic as this class's reclaim, so a
#       disagreement is `DF_DOCKER_OK=0` and the figure is `unmeasured`.
#
# ⛔ THE CENSUS TOKEN IS MAPPED, NOT PASSED THROUGH. `census=daemon-stopped` (the daemon is down and
# its data root is genuinely absent — the ordinary macOS-with-Desktop-closed box) is `abstained`;
# `census=partial` (something could not be measured — an unreadable volume census, an unresolvable
# server version, a sentinel creation time) is `partial`, so `cloud-cell-supervisor.sh` and
# `tools/fleet/fleet-health.py` surface `unmeasurable_docker=` instead of suppressing it;
# `census=absent` is a real measurement (no docker on this box) and stays `ok`. `unreadable` and
# `daemon-stopped-bytes-present` arrive with rc 3 and are already `fail-closed`.
#
# docker_root_dir — the daemon's data root as THIS pass can resolve it, or /var/lib/docker.
docker_root_dir() {
    local r dj
    r="${REAP_DOCKER_ROOT_DIR-}"
    if [ -n "$r" ]; then printf '%s\n' "$r"; return 0; fi
    dj="/etc/docker/daemon.json"
    if [ -r "$dj" ]; then
        r="$(tr ',' '\n' <"$dj" 2>/dev/null | sed -n 's/.*"data-root"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' | head -1)"
        [ -n "$r" ] && { printf '%s\n' "$r"; return 0; }
    fi
    printf '/var/lib/docker\n'
}
# docker_df_target <path> — the nearest EXISTING ancestor, i.e. the filesystem the reclaim lands on.
docker_df_target() {
    local p="$1" i
    for i in 1 2 3 4 5 6 7 8; do
        [ -d "$p" ] && { printf '%s\n' "$p"; return 0; }
        [ "$p" = "/" ] && break
        p="$(dirname "$p")"
    done
    printf '%s\n' "/"
}

reap_docker() {
    local out rc before after d freed=0 raw=0 MEASURED=1 _dk_tgt="" _dk_root="" _dk_reported=""
    local _dk_line="" _dk_census="" _dk_cand="" _dk_reaped="" _dk_unmeas="" _dk_kept="" _dk_failed=""
    local _dk_rec="" _dk_why=""
    if [ -z "$DOCKER_REAPER_PATH" ]; then
        log_line "disk-reaper: ⛔ class=docker FAIL-CLOSED — reap-docker.sh not found (looked at \$DOCKER_REAPER, \$HOME/.pi/agent/scripts, and beside this script)"
        NOTE_DOCKER="reap-docker.sh not found"; RC_DOCKER=3
        MISCONFIG="${MISCONFIG}${MISCONFIG:+, }docker-delegate-missing"
        WANT_DOCKER=0; VERDICT_DOCKER="misconfigured"; DF_DOCKER_OK=1; return 3
    fi
    # R1 — the target is decided BEFORE the first reading, and both readings use the SAME path.
    _dk_root="$(docker_root_dir)"
    _dk_tgt="$(docker_df_target "$_dk_root")"
    DOCKER_ROOT_MEASURED="$_dk_tgt"
    before="$(free_kb_for_path "$_dk_tgt")"
    [ -n "$before" ] || MEASURED=0
    # The delegate inherits this pass's environment, so the operator's REAP_DOCKER_* dials (and the
    # volume arming decision) reach the OWNER without a second declaration here.
    run_class bash "$DOCKER_REAPER_PATH" "$(mode_flag)"
    out="$CLASS_OUT"; rc="$CLASS_RC"
    log_line "$out"
    # ── the owner's own ledger, lifted (never re-derived) ───────────────────────────────────────
    _dk_line="$(grep -F 'SUMMARY class=docker' <<<"$out" | tail -1)"
    _dk_census="$(kv_field "$_dk_line" census)"
    _dk_cand="$(kv_field "$_dk_line" candidates)"
    _dk_reaped="$(kv_field "$_dk_line" reaped)"
    _dk_kept="$(kv_field "$_dk_line" kept)"
    _dk_unmeas="$(kv_field "$_dk_line" unmeasurable)"
    _dk_failed="$(kv_field "$_dk_line" failed)"
    DOCKER_CENSUS="$_dk_census"
    case "${_dk_reaped:-}" in
        ''|*[!0-9]*) : ;;                        # unanswered: `REAPED_DOCKER` stays `?`, never an invented 0
        *) HAVE_DOCKER_REAPED=1; REAPED_DOCKER="$_dk_reaped" ;;
    esac
    case "${_dk_unmeas:-}" in
        ''|*[!0-9]*) : ;; *) DOCKER_UNMEAS="$_dk_unmeas" ;;
    esac
    # R3 — the owner's data root must be the SAME filesystem this pass measured.
    _dk_reported="$(kv_field "$_dk_line" root_dir)"
    if [ -n "$_dk_reported" ]; then
        _dk_reported="$(docker_df_target "$_dk_reported")"
        if [ "$(fs_dev "$_dk_reported")" != "$(fs_dev "$_dk_tgt")" ]; then
            MEASURED=0
            NOTE_DOCKER="${NOTE_DOCKER}${NOTE_DOCKER:+; }the pass measured df on $_dk_tgt but reap-docker.sh reports its data root on $_dk_reported (a DIFFERENT filesystem) — the reclaim is NOT ATTRIBUTED rather than subtracted across mounts"
            log_line "disk-reaper: ⚠ class=docker df target MISMATCH — this pass measured $_dk_tgt ($(fs_dev "$_dk_tgt")), the owner reports $_dk_reported ($(fs_dev "$_dk_reported")); the reclaim is unmeasured"
        fi
    fi
    # A nonzero `unmeasurable=` is NAMED: it is a decision an operator must be able to find without
    # knowing the field exists — these candidates were KEPT for want of an answer.
    case "${DOCKER_UNMEAS:-?}" in
        ''|*[!0-9]*) : ;;
        *) [ "$DOCKER_UNMEAS" -gt 0 ] && NOTE_DOCKER="${NOTE_DOCKER}${NOTE_DOCKER:+; }${DOCKER_UNMEAS} candidate(s) KEPT as UNMEASURED (a sentinel/unparseable creation time, an unreadable volume census, or an unresolvable server version — none of those is proof of death)" ;;
    esac
    # R2 — the after-reading, then the attribution gate.
    after="$(free_kb_for_path "$_dk_tgt")"
    if [ -n "$before" ] && [ -n "$after" ]; then
        d=$(( (after - before) / 1024 )); raw=$d
        [ "$d" -lt 0 ] && d=0
        log_line "disk-reaper: class=docker disk=$_dk_tgt free_mb_before=$(( before / 1024 )) free_mb_after=$(( after / 1024 )) (df reading, not a du estimate)"
        if [ "$MEASURED" = 1 ] && { { [ "${HAVE_DOCKER_REAPED:-0}" = 1 ] && [ "${REAPED_DOCKER:-0}" -gt 0 ]; } || [ "$(kv_field "$_dk_line" reclaimed_any)" = 1 ]; }; then
            freed="$d"
        else
            # Nothing this class can claim. The delta is reported as an OBSERVATION and named.
            [ "$raw" -ne 0 ] && NOTE_DOCKER="${NOTE_DOCKER}${NOTE_DOCKER:+; }nothing removable was reclaimed, so the ${raw}MB df change belongs to another process (not attributed)"
        fi
    else
        MEASURED=0
    fi
    # ── the verdict ─────────────────────────────────────────────────────────────────────────────
    RC_DOCKER="$(delegate_rc docker "$rc")"
    VERDICT_DOCKER="$(class_verdict "$RC_DOCKER")"
    if [ "$RC_DOCKER" != 0 ]; then
        _dk_why="$(note_for reap-docker.sh "$rc")"
        case "; ${NOTE_DOCKER:-};" in *"; $_dk_why;"*) : ;; *) NOTE_DOCKER="${NOTE_DOCKER}${NOTE_DOCKER:+; }$_dk_why" ;; esac
    fi
    # The census token, mapped (see the block above the function) — and ONLY when the pass itself has
    # nothing worse to say, so a real failure is never relabelled `abstained`/`partial`.
    case "$VERDICT_DOCKER" in
        ok)
            case "$_dk_census" in
                daemon-stopped) VERDICT_DOCKER="abstained"
                                log_line "disk-reaper: class=docker ABSTAINED — the daemon is not running and its data root is absent on this box, so there is nothing to measure (a clean abstention, not a pass that found the sink empty)" ;;
                partial)        VERDICT_DOCKER="partial"
                                log_line "disk-reaper: ⚠️  class=docker census PARTIAL — ${DOCKER_UNMEAS:-?} candidate(s) could not be MEASURED (a sentinel creation time, an unreadable volume census, or an unresolvable server version), so candidates=$_dk_cand is a LOWER BOUND (the unmeasured ones were KEPT)" ;;
            esac ;;
    esac
    # A candidate count is a MEASUREMENT only when the owner answered it (census=ok|partial and a
    # numeric `candidates=`). Anything else is `?`, never the initialised 0.
    case "$_dk_census" in
        ok|partial|absent|daemon-stopped)
            case "${_dk_cand:-}" in
                ''|*[!0-9]*) : ;;
                *) CAND_DOCKER="$_dk_cand"; HAVE_DOCKER_CAND=1 ;;
            esac ;;
    esac
    DF_DOCKER_OK="$MEASURED"; RAW_DOCKER="$raw"
    if is_dry; then FREED_DOCKER=0; else FREED_DOCKER="$freed"; fi
    if is_dry; then
        log_line "disk-reaper: class=docker rc=$RC_DOCKER verdict=$VERDICT_DOCKER mode=dry-run candidates=$(_tally_num "$HAVE_DOCKER_CAND" "$CAND_DOCKER") would_free_du=not-sized (reap-docker.sh reports candidate COUNTS, not bytes; its WOULD-REMOVE/WOULD-PRUNE rows above name each one) freed_df=0MB census=${_dk_census:-?} reaped=$(_tally_num "$HAVE_DOCKER_REAPED" "$REAPED_DOCKER") kept=${_dk_kept:-?} unmeasurable=$DOCKER_UNMEAS root=$_dk_tgt"
    elif [ "$DF_DOCKER_OK" = 1 ]; then
        log_line "disk-reaper: class=docker rc=$RC_DOCKER verdict=$VERDICT_DOCKER mode=apply freed_df=${FREED_DOCKER}MB df_raw=${RAW_DOCKER}MB (df delta) candidates=$(_tally_num "$HAVE_DOCKER_CAND" "$CAND_DOCKER") reaped=$(_tally_num "$HAVE_DOCKER_REAPED" "$REAPED_DOCKER") kept=${_dk_kept:-?} unmeasurable=$DOCKER_UNMEAS failed=${_dk_failed:-?} census=${_dk_census:-?} root=$_dk_tgt"
    else
        log_line "disk-reaper: class=docker rc=$RC_DOCKER verdict=$VERDICT_DOCKER mode=apply freed_df=unmeasured df_raw=? (df could not answer, or it answered on a DIFFERENT filesystem than the owner's data root — this is NOT a measured zero) candidates=$(_tally_num "$HAVE_DOCKER_CAND" "$CAND_DOCKER") reaped=$(_tally_num "$HAVE_DOCKER_REAPED" "$REAPED_DOCKER") kept=${_dk_kept:-?} unmeasurable=$DOCKER_UNMEAS census=${_dk_census:-?} root=$_dk_tgt"
    fi
    return 0
}


# Require exactly one complete, internally consistent ledger before attributing
# any change in free space. A watchdog kill can follow partial removals.
scratch_tally() {
    local line pattern num='(0|[1-9][0-9]{0,14})'
    line="$(printf '%s\n' "$CLASS_OUT" | grep '^reap-tmp-scratch: SUMMARY ')" || return 1
    pattern="^reap-tmp-scratch: SUMMARY class=tmp-scratch mode=$MODE_TEXT census=ok candidates=$num reaped=$num kept=$num unmeasurable=0 failed=$num would_free_mb=$num$"
    [[ "$line" =~ $pattern ]] || return 1
    local candidates="${BASH_REMATCH[1]}" reaped="${BASH_REMATCH[2]}" kept="${BASH_REMATCH[3]}"
    local failed="${BASH_REMATCH[4]}" would="${BASH_REMATCH[5]}"
    if is_dry; then
        [ "$reaped" = 0 ] && [ "$failed" = 0 ] || return 1
        if [ "$candidates" = 0 ]; then [ "$CLASS_RC" = 0 ] && [ "$would" = 0 ] || return 1
        else [ "$CLASS_RC" = 5 ] || return 1; fi
    else
        [ "$candidates" = "$((reaped + failed))" ] && [ "$would" = 0 ] || return 1
        if [ "$failed" = 0 ]; then [ "$CLASS_RC" = 0 ] || return 1
        else [ "$CLASS_RC" = 4 ] || return 1; fi
    fi
    HAVE_TS_CAND=1; CAND_TS="$candidates"; REAPED_TS="$reaped"; KEPT_TS="$kept"
    WOULD_TS="$would"; FAILED_TS="$failed"; TS_UNMEAS=0
}

reap_tmp_scratch() {
    local root="${REAP_TMP_ROOT-/tmp}" before after delta freed=unmeasured
    local CLASS_TIMEOUT="$CLASS_TIMEOUT" budget="${REAP_TMP_TIMEOUT_SECONDS-1500}"
    if [ -z "$TMP_SCRATCH_REAPER_PATH" ]; then
        WANT_TS=0; RC_TS=3; VERDICT_TS=misconfigured; NOTE_TS="reap-tmp-scratch.sh not found"
        MISCONFIG="${MISCONFIG}${MISCONFIG:+, }tmp-scratch-delegate-missing"
        log_line "disk-reaper: class=tmp-scratch FAIL-CLOSED — $NOTE_TS"
        return 3
    fi
    before="$(free_kb "$root")" || before=""
    # Nested watchdogs create separate process groups. Keep the worker
    # in this class's group and bound the whole delegate by the shorter limit.
    case "$budget" in
        ''|0*|*[!0-9]*|??????????*) budget=1500 ;; # the delegate refuses invalid input
    esac
    if [ "$CLASS_TIMEOUT" -eq 0 ] || [ "$CLASS_TIMEOUT" -gt "$budget" ]; then CLASS_TIMEOUT="$budget"; fi
    run_class env REAP_TMP_WATCHDOG_SECONDS="$CLASS_TIMEOUT" bash "$TMP_SCRATCH_REAPER_PATH" "$(mode_flag)"
    after="$(free_kb "$root")" || after=""
    log_line "$CLASS_OUT"
    if ! scratch_tally; then
        RC_TS=3; DF_TS_OK=0
        NOTE_TS="tmp-scratch returned no valid complete summary (delegate rc=$CLASS_RC)"
    else
        RC_TS="$(delegate_rc tmp-scratch "$CLASS_RC")"
        [ "$RC_TS" != 4 ] || NOTE_TS="tmp-scratch failed to remove $FAILED_TS candidate(s)"
        if [ -z "$before" ] || [ -z "$after" ]; then
            DF_TS_OK=0
        else
            delta=$(( (after - before) / 1024 ))
            if [ "$REAPED_TS" -gt 0 ] && [ "$delta" -gt 0 ]; then FREED_TS="$delta"; fi
            freed="${FREED_TS}MB"
            log_line "disk-reaper: class=tmp-scratch disk=$root df_raw=${delta}MB"
        fi
    fi
    is_dry && freed=0MB
    VERDICT_TS="$(class_verdict "$RC_TS")"
    log_line "disk-reaper: class=tmp-scratch rc=$RC_TS verdict=$VERDICT_TS mode=$MODE_TEXT candidates=$(_tally_num "$HAVE_TS_CAND" "$CAND_TS") reaped=$REAPED_TS kept=$KEPT_TS failed=$FAILED_TS unmeasurable=$TS_UNMEAS freed_df=$freed would_free_mb=$(_tally_num "$HAVE_TS_CAND" "$WOULD_TS") $NOTE_TS"
}

reap_logs() {
    local out rc before after d freed=0 raw=0 MEASURED=1 _lg_tgt="" _lg_line="" _lg_census=""
    local _lg_cand="" _lg_reaped="" _lg_kept="" _lg_unmeas="" _lg_failed="" _lg_freed="" _lg_would="" _lg_why=""
    if [ -z "$SYSTEM_LOGS_REAPER_PATH" ]; then
        log_line "disk-reaper: ⛔ class=logs FAIL-CLOSED — reap-system-logs.sh not found (looked at \$SYSTEM_LOGS_REAPER, \$HOME/.pi/agent/scripts, and beside this script)"
        NOTE_LOGS="reap-system-logs.sh not found"; RC_LOGS=3
        MISCONFIG="${MISCONFIG}${MISCONFIG:+, }logs-delegate-missing"
        WANT_LOGS=0; VERDICT_LOGS="misconfigured"; DF_LOGS_OK=1; return 3
    fi
    _lg_tgt="/var/log"; [ -d "$_lg_tgt" ] || _lg_tgt="/"
    before="$(free_kb_for_path "$_lg_tgt")"
    [ -n "$before" ] || MEASURED=0
    run_class bash "$SYSTEM_LOGS_REAPER_PATH" "$(mode_flag)"
    out="$CLASS_OUT"; rc="$CLASS_RC"
    log_line "$out"
    _lg_line="$(grep -F 'SUMMARY class=logs' <<<"$out" | tail -1)"
    _lg_census="$(kv_field "$_lg_line" census)"
    _lg_cand="$(kv_field "$_lg_line" candidates)"
    _lg_reaped="$(kv_field "$_lg_line" reaped)"
    _lg_kept="$(kv_field "$_lg_line" kept)"
    _lg_unmeas="$(kv_field "$_lg_line" unmeasurable)"
    _lg_failed="$(kv_field "$_lg_line" failed)"
    _lg_freed="$(kv_field "$_lg_line" freed_mb)"
    _lg_would="$(kv_field "$_lg_line" would_free_mb)"
    LOGS_CENSUS="$_lg_census"
    case "${_lg_reaped:-}" in ''|*[!0-9]*) : ;; *) HAVE_LOGS_REAPED=1; REAPED_LOGS="$_lg_reaped" ;; esac
    case "${_lg_unmeas:-}" in ''|*[!0-9]*) : ;; *) LOGS_UNMEAS="$_lg_unmeas" ;; esac
    case "${LOGS_UNMEAS:-?}" in ''|*[!0-9]*) : ;; *) [ "$LOGS_UNMEAS" -gt 0 ] && NOTE_LOGS="${NOTE_LOGS}${NOTE_LOGS:+; }${LOGS_UNMEAS} log sink(s) KEPT as UNMEASURED (a log dir/file could not be sized)" ;; esac
    after="$(free_kb_for_path "$_lg_tgt")"
    if [ -n "$before" ] && [ -n "$after" ]; then
        d=$(( (after - before) / 1024 )); raw=$d
        [ "$d" -lt 0 ] && d=0
        log_line "disk-reaper: class=logs disk=$_lg_tgt free_mb_before=$(( before / 1024 )) free_mb_after=$(( after / 1024 )) (df reading, not a du estimate)"
        if [ "$MEASURED" = 1 ] && [ "${HAVE_LOGS_REAPED:-0}" = 1 ] && [ "${REAPED_LOGS:-0}" -gt 0 ]; then
            freed="$d"
        else
            [ "$raw" -ne 0 ] && NOTE_LOGS="${NOTE_LOGS}${NOTE_LOGS:+; }nothing reclaimed by class=logs, so the ${raw}MB df change belongs to another process (not attributed)"
        fi
    else
        MEASURED=0
    fi
    RC_LOGS="$(delegate_rc logs "$rc")"
    VERDICT_LOGS="$(class_verdict "$RC_LOGS")"
    if [ "$RC_LOGS" != 0 ]; then
        _lg_why="$(note_for reap-system-logs.sh "$rc")"
        case "; ${NOTE_LOGS:-};" in *"; $_lg_why;"*) : ;; *) NOTE_LOGS="${NOTE_LOGS}${NOTE_LOGS:+; }$_lg_why" ;; esac
    fi
    if [ "$VERDICT_LOGS" = ok ] && [ "$_lg_census" = partial ]; then
        VERDICT_LOGS="partial"
        log_line "disk-reaper: ⚠️  class=logs census PARTIAL — an unmeasurable sink makes candidates=$_lg_cand a LOWER BOUND"
    fi
    case "$_lg_census" in
        ok|partial)
            case "${_lg_cand:-}" in ''|*[!0-9]*) : ;; *) CAND_LOGS="$_lg_cand"; HAVE_LOGS_CAND=1 ;; esac ;;
    esac
    DF_LOGS_OK="$MEASURED"; RAW_LOGS="$raw"
    if is_dry; then
        FREED_LOGS=0
        case "${_lg_would:-}" in ''|*[!0-9]*) : ;; *) WOULD_LOGS="$_lg_would" ;; esac
    else
        FREED_LOGS="$freed"
    fi
    if is_dry; then
        log_line "disk-reaper: class=logs rc=$RC_LOGS verdict=$VERDICT_LOGS mode=dry-run candidates=$(_tally_num "$HAVE_LOGS_CAND" "$CAND_LOGS") would_free_du=$WOULD_LOGS freed_df=0MB census=${_lg_census:-?} reaped=$(_tally_num "$HAVE_LOGS_REAPED" "$REAPED_LOGS") kept=${_lg_kept:-?} unmeasurable=$LOGS_UNMEAS root=$_lg_tgt"
    elif [ "$DF_LOGS_OK" = 1 ]; then
        log_line "disk-reaper: class=logs rc=$RC_LOGS verdict=$VERDICT_LOGS mode=apply freed_df=${FREED_LOGS}MB df_raw=${RAW_LOGS}MB (df delta) candidates=$(_tally_num "$HAVE_LOGS_CAND" "$CAND_LOGS") reaped=$(_tally_num "$HAVE_LOGS_REAPED" "$REAPED_LOGS") kept=${_lg_kept:-?} unmeasurable=$LOGS_UNMEAS failed=${_lg_failed:-?} census=${_lg_census:-?} root=$_lg_tgt"
    else
        log_line "disk-reaper: class=logs rc=$RC_LOGS verdict=$VERDICT_LOGS mode=apply freed_df=unmeasured df_raw=? (df could not answer — this is NOT a measured zero) candidates=$(_tally_num "$HAVE_LOGS_CAND" "$CAND_LOGS") reaped=$(_tally_num "$HAVE_LOGS_REAPED" "$REAPED_LOGS") unmeasurable=$LOGS_UNMEAS census=${_lg_census:-?} root=$_lg_tgt"
    fi
    return 0
}

# ── the pass ────────────────────────────────────────────────────────────────────────────────────
MODE_TEXT=dry-run; is_dry || MODE_TEXT=apply
acquire_lock
: >"$LOG" 2>/dev/null || true
# ⛔ THE FALLBACK'S OWN LOCK IS NOT THE ONLY ONE THAT MATTERS (#2443 review): a pass that started
# while the configured dir was writable may still be running and holding THAT lock. Runs for EVERY pass
# (see check_peer_locks' own docblock — a healthy pass takes the configured lock and a fallback pass the
# canonical one, so the healthy side must check too); with one fixed canonical path that is a single
# stat, not an enumeration, so no hermeticity cost.
check_peer_locks
{
    log_line "disk-reaper: pass start mode=$MODE_TEXT only=$ONLY aged=${WT_AGED_DAYS}d venv_min_age=${VENV_MIN_AGE}s pid=$$"
    # The bounding MECHANISM is disclosed only when it is not GNU `timeout`: on a host that has it,
    # this pass's report is byte-for-byte what it was before #2046 (and the mechanism is in the pass
    # record either way). On macOS this is the line that says the bound is real rather than a
    # fail-closed no-op — the absence is visible WHERE IT MATTERS, without being fatal.
    if [ "${TB_TIMEOUT_KIND:-}" != "timeout" ]; then
        log_line "disk-reaper: watchdog=$TB_TIMEOUT_KIND — $(tb_watchdog_description); a timeout is still reported as rc=124 (fail-closed)"
    fi
    log "==== pass start mode=$MODE_TEXT only=$ONLY repos=${REPOS:-<resolved per class>} ===="
    log "watchdog: ${TB_TIMEOUT_KIND:-unknown} ($(tb_watchdog_description))"
    # The fallback is said in the PASS LOG too, not only on stderr before it: the log is the artifact an
    # operator reads after the fact, and "which filesystem held this pass's lock" decides whether its
    # `df` deltas can be credited to it (agent-infra#2443).
    [ -n "$STATE_DIR_PRIMARY_NOTE" ] && log_line "disk-reaper: ⚠ state dir fallback — configured $STATE_DIR_PRIMARY is unusable ($STATE_DIR_PRIMARY_NOTE); lock/log/scratch/record on $STATE_DIR, and the delegates were given it too"
    log "delegates: cache=${CACHE_REAPER_PATH:-MISSING} venv=${VENV_REAPER_PATH:-MISSING} worktree=${WORKTREE_REAPER_PATH:-MISSING} abandoned=${ABANDONED_WT_REAPER_PATH:-MISSING} dup-install=${DUP_INSTALL_REAPER_PATH:-MISSING} runner-work=${RUNNER_WORK_REAPER_PATH:-MISSING} runner-cache=${RUNNER_CACHE_REAPER_PATH:-MISSING} git-pack=${GIT_PACK_REAPER_PATH:-MISSING} docker=${DOCKER_REAPER_PATH:-MISSING} logs=${SYSTEM_LOGS_REAPER_PATH:-MISSING} tmp-scratch=${TMP_SCRATCH_REAPER_PATH:-MISSING}"
} | tee -a "$LOG"

# Heartbeat after each class: a pass that is making progress must never be aged out of its own lock.
# Recover scratch headroom before the classes that may need to allocate disk space.
want_class tmp-scratch && { WANT_TS=1; reap_tmp_scratch; heartbeat_lock; }
want_class uv       && { WANT_UV=1;   reap_uv;       heartbeat_lock; }
want_class venv     && { WANT_VENV=1; reap_venv;     heartbeat_lock; }
want_class worktree && { WANT_WT=1;   reap_worktree; heartbeat_lock; }
# ⛔ LAST, ON PURPOSE. It is the newest class and the least load-bearing on a full disk: uv and the two
# worktree arms free the most, and the duplicate-install owner is the one most likely to fail closed
# (it refuses to act without an idle proof), so it must not be the reason the bigger arms never ran.
want_class duplicate-install && { WANT_DUP=1; reap_dup; heartbeat_lock; }
# runner-work is last of all for the same reason: it is the only class whose candidates live OUTSIDE the
# fleet's own trees, and its mtime gate is the most conservative in the pass. It is in the DEFAULT list
# because the measured box GAINED five runners in a week and nothing measured the sink — a class an
# operator has to remember to enable is the hole this class closes.
want_class runner-work && { WANT_RW=1; reap_runner_work; heartbeat_lock; }
# ⛔ runner-cache LAST. It is the only class that can run on its OWN 10-minute clock (`--size-trigger`),
# so on the hourly pass it must never be the reason a bigger arm did not run. ⛔ AND WHEN IT IS THE
# TRIGGER PASS, THE GATE DECIDES BEFORE THE CLASS DOES ANYTHING: above the threshold no class runs at
# all (the record says so, with the number it read), and the `runner-work` arm above cannot be reached
# because `--size-trigger` forces `--only runner-cache`.
if [ "$SIZE_TRIGGER" = 1 ]; then size_trigger_gate; fi
if want_class runner-cache; then
    if [ "$SIZE_TRIGGER" = 1 ] && [ "$TRIGGER_FIRES" = 0 ]; then
        # NOT SELECTED IS THE BENIGN SPELLING (`verdict_runner_cache=not-run`), and the reading rides in
        # `note_runner_cache=`/`detail=` so the record still answers "what did it measure" — a
        # `not-triggered` verdict would be an unrecognised token in every reader's allow-list.
        NOTE_RC="size-trigger did not fire: $TRIGGER_READING"
        log_line "disk-reaper: class=runner-cache not-run reason=size-trigger-not-fired $TRIGGER_READING"
    else
        WANT_RC=1
        [ "$SIZE_TRIGGER" = 1 ] && NOTE_RC="size-trigger $TRIGGER_READING"
        reap_runner_cache
        heartbeat_lock
    fi
fi
# ⛔ `logs` is fast (a bounded du + optional vacuum); it runs before docker/git-pack. It is skipped on
# `--size-trigger` because that pass forces `--only runner-cache`.
want_class logs && { WANT_LOGS=1; reap_logs; heartbeat_lock; }
# ⛔ `docker` runs before `git-pack`, and BOTH are skipped on `--size-trigger` (which forces `--only
# runner-cache` above, so neither is reachable there by construction, not by a second condition that
# could drift). `reap-docker.sh` reports `census=absent` cleanly on boxes without Docker (#4165).
want_class docker && { WANT_DOCKER=1; reap_docker; heartbeat_lock; }
# ⛔ git-pack runs LAST OF ALL (#4451). It is the only class that executes a MULTI-MINUTE `git repack`
# (bounded by its own REAP_GP_REPACK_TIMEOUT_SECONDS, default 1200 — PER REPO, so a cell with several
# object stores over threshold can still reach CLASS_TIMEOUT; the owner traps TERM and prints its
# SUMMARY before exiting 3 there, which is what keeps a watchdog kill from arriving as an opaque rc 124
# with no ledger), and scheduling it last means a slow object store can never be the reason a bigger arm
# (including BuildKit volume cleanup) did not run.
want_class git-pack && { WANT_GP=1; reap_git_pack; heartbeat_lock; }

# Verdict. ⛔ ONE ordering, expressed ONCE: 3 fail-closed (a delegate's own 3, "could not run", or a
# class that could not be SET UP at all — MISCONFIG) > 4 removal-failed > 6 deferred > 5 over-bound > 0.
# A class that could not be set up is 3 regardless of what the others did: an absent delegate is not a
# busy box. Everything else folds through worst_rc, whose `_rc_rank` ranks an UNRECOGNISED code as the
# most severe rather than as ok (allow-list polarity).
verdict=0
if [ -n "$MISCONFIG" ]; then
    verdict=3
else
    for rc in "$RC_UV" "$RC_VENV" "$RC_WT" "$RC_DUP" "$RC_RW" "$RC_RC" "$RC_DOCKER" "$RC_GP" "$RC_LOGS" "$RC_TS"; do
        # ⛔ 5 IN AN APPLY PASS RANKS WITH A FAIL-CLOSED CLASS (3). In a dry run, "over bound" is the
        # dry run doing its job; in an ARMED pass the same 5 means a class ended BELOW its owner's
        # stated floor and nothing was reclaimed — the condition the floor exists to surface, so it must
        # not be ranked as merely informational (#2156's false PASS: `rc=0 verdict=ok` on a short box).
        [ "$rc" = 5 ] && ! is_dry && rc=3
        verdict="$(worst_rc "$verdict" "$rc")"
    done
    if [ "$verdict" = 0 ] && is_dry \
       && { [ "$CAND_UV" -gt 0 ] || [ "$CAND_VENV" -gt 0 ] || [ "$CAND_WT" -gt 0 ] || [ "$CAND_DUP" -gt 0 ] || [ "$CAND_RW" -gt 0 ] || [ "$CAND_RC" -gt 0 ] || [ "$CAND_DOCKER" -gt 0 ] || [ "$CAND_GP" -gt 0 ] || [ "$CAND_LOGS" -gt 0 ] || [ "$CAND_TS" -gt 0 ]; }; then
        verdict=5
    fi
fi

TOTAL=$(( FREED_UV + FREED_VENV + FREED_WT + FREED_DUP + FREED_RW + FREED_RC + FREED_DOCKER + FREED_GP + FREED_LOGS + FREED_TS ))
UNMEASURED=""; DF_UNM=""; LEDGER_UNM=""; SETUP_UNM=""
_um() { UNMEASURED="${UNMEASURED}${UNMEASURED:+, }$1"; }
_um_df() { _um "$1"; DF_UNM="${DF_UNM}${DF_UNM:+, }$1"; }
# Adds to the PUBLISHED list only when the class is not already named there. One class can be unmeasured
# for two reasons at once (a setup failure whose `df` ALSO could not answer), and a list that names it
# twice is a list an operator reads as two classes.
_um_uniq() { case ",$UNMEASURED," in *",$1,"*) : ;; *) _um "$1" ;; esac; }
# Membership, for the surfaces that must EXCLUDE a class this list names (the "measured" sum below).
_is_unm() { case ",$UNMEASURED," in *",$1,"*) return 0 ;; esac; return 1; }
[ "${DF_UV_OK:-0}"  = 1 ] || _um_df uv
[ "${DF_VENV_OK:-0}" = 1 ] || _um_df venv
[ "${DF_WT_OK:-0}" = 1 ] || _um_df worktree
[ "${DF_DUP_OK:-0}" = 1 ] || _um_df duplicate-install
[ "${DF_RC_OK:-0}" = 1 ] || _um_df runner-cache
[ "${DF_GP_OK:-0}" = 1 ] || _um_df git-pack
# ⛔ AND THE DOCKER CLASS, ON THE SAME RULE (#4165). Without this line a docker arm whose `df` could
# not answer contributed its initialised 0 to the pass total — the "measured zero that is not a
# measurement" this list exists to prevent, one class further on.
[ "${DF_DOCKER_OK:-0}" = 1 ] || _um_df docker
[ "${DF_LOGS_OK:-0}" = 1 ] || _um_df logs
# ⛔ `UNMEASURED` IS ONE LIST WITH TWO CAUSES, and the surfaces that EXPLAIN it must not collapse them
# (#3057 review, P2): `DF_UNM` = `df` could not answer; `LEDGER_UNM` = `df` ANSWERED and the OWNER never
# did (a sweep cut short at CLASS_TIMEOUT), so the delta exists and merely cannot be attributed. Blaming
# `df` for the second sends an operator to the mount for a cut-short ledger — the false cause the class
# line was already fixed to avoid, still asserted on the pass-end line and on `detail=`, which is the
# headline `cloud-cell-supervisor.sh` prints and the field `fleet-health.py` shows on an alarm.
# `UNMEASURED` stays the PUBLISHED list (`freed_mb_unmeasured=`): "whose reclaim was not measured" has
# one answer either way; only the REASON differs, and only the reason is what the operator acts on.
if [ "${DF_RW_OK:-0}" = 1 ]; then :; else
    _um runner-work
    if [ "${RW_FREED_UNATTRIB:-0}" = 1 ]; then LEDGER_UNM="runner-work"; else DF_UNM="${DF_UNM}${DF_UNM:+, }runner-work"; fi
fi
# ⛔ A CLASS THAT COULD NOT BE SET UP IS THE THIRD CAUSE, AND IT WAS THE ONE THIS LIST COULD NOT SEE
# (#3057 review, P2). Every setup-failure arm pins `DF_<C>_OK=1` — deliberately, so `detail=` does not
# blame `df` for a failure `df` did not cause — and that same pin is the ONLY input this list had, so a
# class that never ran contributed its initialised `0` to TOTAL while its own field said `not-run` and
# its candidate count said `?`. MEASURED (`--apply --only runner-work`, explicit seam matching nothing,
# `DISK_REAPER_LOW_FREE_MB=999999999`): `freed_mb=0` beside `freed_mb_runner_work=not-run` and
# `alert=under-reclaim` → "the pass RAN and did not keep up" about a pass whose only class never ran,
# contradicting the sentence this file's own doc writes about the total ("`df` silent, the owner silent,
# a class that could not be set up"). The predicate is the one `CAND_TOTAL` below already uses —
# `misconfigured` means SELECTED BUT UNMEASURED, which is why `WANT=0` alone cannot be read as "never
# selected" — so the pass's two totals cannot disagree again.
# ⛔ NOT EVERY `misconfigured` CLASS BELONGS HERE. The worktree class stays `misconfigured` when its
# REGISTERED arm could not be set up while its ABANDONED arm ran AND measured a reclaim; it then has a
# real measurement (`WANT_WT=1`, a numeric `freed_mb_worktree`), so tainting the total with it would
# report `unmeasured` on a pass whose every running class answered — the opposite misreport.
if [ "$DF_TS_OK" != 1 ]; then
    if [ "$HAVE_TS_CAND" = 1 ]; then _um_df tmp-scratch
    else _um tmp-scratch; LEDGER_UNM="${LEDGER_UNM}${LEDGER_UNM:+, }tmp-scratch"; fi
fi
for _cv in uv venv worktree duplicate-install runner-work runner-cache docker git-pack logs tmp-scratch; do
    case "$_cv" in
        uv) _ck=UV ;; venv) _ck=VENV ;; worktree) _ck=WT ;;
        duplicate-install) _ck=DUP ;; runner-work) _ck=RW ;; runner-cache) _ck=RC ;;
        docker) _ck=DOCKER ;; git-pack) _ck=GP ;; logs) _ck=LOGS ;; tmp-scratch) _ck=TS ;;
    esac
    eval "_cver=\${VERDICT_$_ck:-not-run}; _cw=\${WANT_$_ck:-0}"
    # ⛔ AND ITS OWN REASON CHANNEL. `DF_UNM`/`LEDGER_UNM` are the two causes the pass-end line already
    # explains; the third arrived here, so without this list the line said `freed_df=unmeasured` and named
    # NO cause for the class it had just excluded — measured on the arm this fix exists for.
    if [ "$_cver" = misconfigured ] && [ "$_cw" = 0 ]; then
        _um_uniq "$_cv"; SETUP_UNM="${SETUP_UNM}${SETUP_UNM:+, }$_cv"
    fi
done
# ⛔ AN UNANSWERABLE TOTAL IS `?`, NOT THE INITIALISED ZERO. `CAND_*` are initialised to 0 and are
# only lifted to a sentinel on the CLASS line, so a fail-closed class printed `candidates=?` on its own
# line and the pass-end line then summed the zeroes into a confident `candidates=0` — the last line of
# the pass, and the one an operator reads to decide whether the sweep had anything to do. That is
# verbatim the "reads as a passing pass" failure this report exists to remove, the same shape T59 pins
# for the class line. One vocabulary: a class that was NOT SELECTED contributes nothing; a class that
# ran with no tally makes the TOTAL unknown. Computed once, before either the line or the log uses it,
# so the two surfaces cannot disagree again.
CAND_TOTAL="$(( CAND_UV + CAND_VENV + CAND_WT + CAND_DUP + CAND_RW + CAND_RC + CAND_DOCKER + CAND_GP + CAND_LOGS + CAND_TS ))"
{ [ "${WANT_VENV:-0}" != 1 ] || [ "${HAVE_VENV_CAND:-0}" = 1 ]; } || CAND_TOTAL="?"
{ [ "${WANT_WT:-0}" != 1 ] || [ "${HAVE_WT_CAND:-0}" = 1 ]; } || CAND_TOTAL="?"
{ [ "${WANT_RW:-0}" != 1 ] || [ "${HAVE_RW_CAND:-0}" = 1 ]; } || CAND_TOTAL="?"
{ [ "${WANT_RC:-0}" != 1 ] || [ "${HAVE_RC_CAND:-0}" = 1 ]; } || CAND_TOTAL="?"
{ [ "${WANT_GP:-0}" != 1 ] || [ "${HAVE_GP_CAND:-0}" = 1 ]; } || CAND_TOTAL="?"
{ [ "${WANT_DOCKER:-0}" != 1 ] || [ "${HAVE_DOCKER_CAND:-0}" = 1 ]; } || CAND_TOTAL="?"
{ [ "${WANT_LOGS:-0}" != 1 ] || [ "${HAVE_LOGS_CAND:-0}" = 1 ]; } || CAND_TOTAL="?"
# ⛔ A CLASS THAT MEASURED NOTHING CANNOT CONTRIBUTE A CONFIDENT `0` TO THE TOTAL — for ANY reason:
# could not be SET UP (`misconfigured`), the delegate RAN and failed closed, or an armed pass with no
# tally to lift. One rule over all five classes, so a sixth cannot be added and then forgotten here.
# ⛔ TWO OPPOSITE WAYS FOR A CLASS TO LOOK "NOT SELECTED", and only ONE of them is harmless:
#   · `--only venv` leaves the others `WANT_*=0` because they never RAN — the `not-run` state, which is
#     not a hole in the total. Requiring `want && have` on every class made the total `?` on EVERY
#     single-class pass (`--only venv` printing `candidates=?` on a pass whose venv arm answered), so
#     the sentinel cried wolf on the one surface that must stay trustworthy.
#   · a SETUP-FAILURE arm ALSO resets `WANT_*=0` (`VERDICT_*=misconfigured`), and that class measured
#     nothing. Reading `WANT` alone therefore reports it as "never selected" and lets an invented `0`
#     back into the total — the very defect this loop exists to stop, one state over.
# So "was selected" is `WANT=1` **or** `VERDICT=misconfigured`, and a selected class with no measurement
# taints the sum. Polarity: deselected is silent, selected-but-unmeasured is `?`.
for _cv in VENV WT UV DUP RW RC DOCKER GP LOGS TS; do
    eval "_cw=\${WANT_$_cv:-0}; _ch=\${HAVE_${_cv}_CAND:-0}; _cv_verdict=\${VERDICT_$_cv:-not-run}"
    { [ "$_cw" = 1 ] || [ "$_cv_verdict" = misconfigured ]; } || continue
    [ "$_ch" = 1 ] || CAND_TOTAL="?"
done
# ⛔ ONE PREDICATE OVER ALL FIVE CLASSES, NOT A FLAG PER CLASS (#3057 review, P2). The rule stated below —
# "a sum with an unconfirmed term is not a measurement" — is about the SUM, so it cannot be implemented
# for `runner-work` alone: a class whose `df` never answered is `DF_*_OK=0` with its `FREED_*` left at the
# initialised `0`, and the total then publishes a confident number built on an unconfirmed zero. Measured
# on the arm this suite already drives (`DF_BIN=/nonexistent/df --apply --only venv`) before this fix:
# `freed_mb=0` beside `freed_mb_unmeasured=venv` and `freed_mb_venv=unmeasured` — the exact "measured zero
# that is not a measurement" this pass has now removed on five surfaces, one per round. `UNMEASURED` is
# the ONE list that answers "was anything in this total not measured", for EVERY cause (df silent, owner
# silent, setup failure), so the total asks THAT and not a per-class flag that a sixth class could miss.
# ⛔ A DRY RUN IS EXEMPT AND MUST STAY NUMERIC: it removed nothing, so `freed_mb=0` there is a
# MEASUREMENT (T11 pins it, `scripts/disk-reaper.test.sh`).
_total_unmeasured=0
if ! is_dry && [ -n "$UNMEASURED" ]; then _total_unmeasured=1; fi
# The sum of the classes that WERE measured — a coerced 0 is not a measurement, so it is not a term.
# ⛔ AND A CLASS THE LIST NAMES IS NOT A TERM, WHATEVER ITS `DF_*_OK` SAYS (#3057 review cycle 2, P2). Every
# setup-failure arm pins `DF_<C>_OK=1`, so keying this sum on that flag alone readded the initialised 0 this
# whole block exists to keep out — and printed it as `measured classes: 0MB` on a pass where NOTHING was
# measured, which an operator reads as "we measured, and it was zero". MEASURED before this fix
# (`--apply --only runner-work`, explicit seam matching nothing): `freed_df=unmeasured (measured classes:
# 0MB)` with no cause named. The sum now asks the SAME list as the total AND requires the class to have been
# SELECTED (a `--only`-deselected class leaves `DF_*_OK=1` with an initialised `0`, which is "contributes
# nothing", not "measured 0" — counting those printed `0MB` for a pass in which no class ran at all), and it
# says `none` when that set is empty.
_measured_total=0; _measured_n=0
for _mc in VENV UV WT DUP RW RC DOCKER GP LOGS TS; do
    eval "_mok=\${DF_${_mc}_OK:-0}; _mfreed=\${FREED_${_mc}:-0}; _mw=\${WANT_${_mc}:-0}"
    case "$_mc" in
        UV) _mname=uv ;; VENV) _mname=venv ;; WT) _mname=worktree ;;
        DUP) _mname=duplicate-install ;; RW) _mname=runner-work ;; RC) _mname=runner-cache ;;
        DOCKER) _mname=docker ;;
        GP) _mname=git-pack ;;
        LOGS) _mname=logs ;; TS) _mname=tmp-scratch ;;
    esac
    if [ "$_mok" = 1 ] && [ "$_mw" = 1 ] && ! _is_unm "$_mname"; then
        _measured_total=$(( _measured_total + _mfreed )); _measured_n=$(( _measured_n + 1 ))
    fi
done
[ "$_measured_n" -gt 0 ] || _measured_total=none
# ⛔ `_pc` IS DEFINED BEFORE THE BRANCH, NOT INSIDE IT: the pass-end `log` line below renders every class
# field with it, and that line runs on a DRY RUN too — defined in the `else`, it made the dry-run log line
# "command not found", i.e. the surface that is supposed to say what happened said nothing.
# third arg: was the class SELECTED at all? not-run is a third state, distinct from both
# "measured zero" and "unmeasured".
_pc() { [ "${3:-1}" = 1 ] || { printf 'not-run'; return 0; }
        [ "${1:-0}" = 1 ] && printf '%sMB' "$2" || printf 'unmeasured'; }
if is_dry; then
    _would_total="$(( WOULD_UV + WOULD_VENV + WOULD_WT + WOULD_DUP + WOULD_RW + WOULD_RC + WOULD_DOCKER + WOULD_LOGS + WOULD_TS ))MB"
    [ "$CAND_TOTAL" != '?' ] || _would_total=unmeasured
    log_line "disk-reaper: pass end mode=dry-run verdict=$verdict freed_df=0MB would_free_du=$_would_total (git-pack=n/a: a pack directory is never du'd per pass) candidates=$CAND_TOTAL — NOTHING was removed"
else
    _unmwhy=""
    [ -n "$DF_UNM" ] && _unmwhy="df could not measure: $DF_UNM"
    [ -n "$LEDGER_UNM" ] && _unmwhy="${_unmwhy}${_unmwhy:+ — }owner never answered its ledger: $LEDGER_UNM"
    [ -n "$SETUP_UNM" ] && _unmwhy="${_unmwhy}${_unmwhy:+ — }could not be set up: $SETUP_UNM"
    log_line "disk-reaper: pass end mode=apply verdict=$verdict $([ -n "$UNMEASURED" ] && printf 'freed_df=unmeasured (measured classes: %s)' "$( [ "$_measured_total" = none ] && printf 'none' || printf '%sMB' "$_measured_total" )" || printf 'freed_df=%sMB' "$TOTAL") (uv=$(_pc "${DF_UV_OK:-0}" "$FREED_UV" "$WANT_UV") venv=$(_pc "${DF_VENV_OK:-0}" "$FREED_VENV" "$WANT_VENV") worktree=$(_pc "${DF_WT_OK:-0}" "$FREED_WT" "$WANT_WT") duplicate-install=$(_pc "${DF_DUP_OK:-0}" "$FREED_DUP" "$WANT_DUP") runner-work=$(_pc "${DF_RW_OK:-0}" "$FREED_RW" "$WANT_RW") runner-cache=$(_pc "${DF_RC_OK:-0}" "$FREED_RC" "$WANT_RC") docker=$(_pc "${DF_DOCKER_OK:-0}" "$FREED_DOCKER" "$WANT_DOCKER") git-pack=$(_pc "${DF_GP_OK:-0}" "$FREED_GP" "$WANT_GP") logs=$(_pc "${DF_LOGS_OK:-0}" "$FREED_LOGS" "$WANT_LOGS") tmp-scratch=$(_pc "${DF_TS_OK:-0}" "$FREED_TS" "$WANT_TS")) candidates=$CAND_TOTAL${_unmwhy:+ — $_unmwhy (not a measured zero)}"
fi

# ── record it ───────────────────────────────────────────────────────────────────────────────────
# `ok` is the RECORD's verdict, and it is deliberately NOT "the unit is green". A dry run that found
# work did its job (ok=1). An APPLY pass that ended below a class's stated floor did NOT: it exits 3
# (see the verdict loop) and the record says `ok=0 rc=3 verdict_<class>=fail-closed` — the #2156 false
# PASS was `ok=1 rc=0 verdict_venv=ok detail="... exited 5"` on a cell that was short of disk. A
# DEFERRAL (6) is also ok=0: the unit stays green because the alarm channel is the record, not the
# unit's colour (#2036).
OK=0
{ [ "$verdict" = 0 ] || { [ "$verdict" = 5 ] && is_dry; }; } && OK=1
DETAIL=""
[ -n "$NOTE_UV" ] && DETAIL="$NOTE_UV"
[ -n "$NOTE_VENV" ] && DETAIL="${DETAIL}${DETAIL:+; }$NOTE_VENV"
[ -n "$NOTE_WT" ] && DETAIL="${DETAIL}${DETAIL:+; }$NOTE_WT"
[ -n "$NOTE_DUP" ] && DETAIL="${DETAIL}${DETAIL:+; }$NOTE_DUP"
[ -n "$NOTE_RW" ] && DETAIL="${DETAIL}${DETAIL:+; }$NOTE_RW"
[ -n "$NOTE_RC" ] && DETAIL="${DETAIL}${DETAIL:+; }$NOTE_RC"
[ -n "$NOTE_DOCKER" ] && DETAIL="${DETAIL}${DETAIL:+; }$NOTE_DOCKER"
[ -n "$NOTE_GP" ] && DETAIL="${DETAIL}${DETAIL:+; }$NOTE_GP"
[ -n "$NOTE_TS" ] && DETAIL="${DETAIL}${DETAIL:+; }$NOTE_TS"
[ -n "$NOTE_LOGS" ] && DETAIL="${DETAIL}${DETAIL:+; }$NOTE_LOGS"
[ -n "$MISCONFIG" ] && DETAIL="${DETAIL}${DETAIL:+; }cannot run: ${MISCONFIG}"
[ -n "$LEDGER_UNM" ] && DETAIL="${DETAIL}${DETAIL:+; }owner never answered its ledger for: ${LEDGER_UNM} (not a measured zero)"
[ -n "$DF_UNM" ] && DETAIL="${DETAIL}${DETAIL:+; }df could not measure the reclaim for: ${DF_UNM} (not a measured zero)"
# The fallback is part of the VERDICT, not a footnote beside it: a reader who sees a record must be
# able to tell that it came from a pass whose configured state dir was unusable (agent-infra#2443).
[ -n "$STATE_DIR_PRIMARY_NOTE" ] && DETAIL="${DETAIL}${DETAIL:+; }state dir $STATE_DIR_PRIMARY was unusable (${STATE_DIR_PRIMARY_NOTE}) — this pass ran on $STATE_DIR, and so did its delegates"
[ -n "$DETAIL" ] || DETAIL="ok"

# ⛔ THE RECORD GOES TO THE CONFIGURED PATH WHENEVER IT CAN (#2443). A fallback pass may have just FREED
# the space that made the configured dir unwritable, and the supervisor reads
# $DISK_REAPER_STATE_DIR/disk-reaper.status — a record only the fallback can see is a record the alarm
# channel cannot read. One record, one verdict (T45): the canonical dir is preferred, the dir this pass
# ran on is the fallback, and BOTH ARE NEVER WRITTEN.
record_body() {
    printf 'epoch=%s\n' "$(now)"
    printf 'iso=%s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
    printf 'mode=%s\n' "$MODE_TEXT"
    printf 'ok=%s\n' "$OK"
    printf 'rc=%s\n' "$verdict"
    printf 'classes=%s\n' "$ONLY"
    printf 'watchdog=%s\n' "${TB_TIMEOUT_KIND:-unknown}"
    # ⛔ AND THE HEADLINE TOTAL IS THE FIELD READERS USE (#3057 review, P2). `freed_mb_total` carries
    # this honesty but NOTHING reads it, while `freed_mb=` is what `--print-status`, `tools/fleet/fleet-health.py`
    # and the supervisor all name — so a 0 there is a confident zero on the surface that matters, for a
    # pass that deleted bytes nobody counted. A sum with an unconfirmed term is not a measurement, and
    # `_total_unmeasured` asks that of EVERY class's cause, not just the unattributable-owner one.
    if [ "${_total_unmeasured:-0}" = 1 ]; then printf 'freed_mb=unmeasured\n'; else printf 'freed_mb=%s\n' "$TOTAL"; fi
    printf 'freed_mb_unmeasured=%s\n' "$UNMEASURED"
    # In a dry run nothing was removed, so 0 is measured, not unmeasured.
    _rc() { [ "${3:-1}" = 1 ] || { printf 'not-run'; return 0; }
             { [ "${1:-0}" = 1 ] || is_dry; } && printf '%s' "$2" || printf 'unmeasured'; }
    # The same function under a name the newest class's fields read, so a reader can see AT THE FIELD
    # that `git-pack`'s `freed_mb` uses the pass's ONE polarity rather than a second definition of it.
    _rc_gp() { _rc "$@"; }
    printf 'freed_mb_uv=%s\n' "$(_rc "${DF_UV_OK:-0}" "$FREED_UV" "$WANT_UV")"
    printf 'freed_mb_venv=%s\n' "$(_rc "${DF_VENV_OK:-0}" "$FREED_VENV" "$WANT_VENV")"
    printf 'freed_mb_worktree=%s\n' "$(_rc "${DF_WT_OK:-0}" "$FREED_WT" "$WANT_WT")"
    printf 'freed_mb_duplicate_install=%s\n' "$(_rc "${DF_DUP_OK:-0}" "$FREED_DUP" "$WANT_DUP")"
    printf 'freed_mb_runner_work=%s\n' "$(_rc "${DF_RW_OK:-0}" "$FREED_RW" "$WANT_RW")"
    printf 'freed_mb_runner_cache=%s\n' "$(_rc "${DF_RC_OK:-0}" "$FREED_RC" "$WANT_RC")"
    printf 'freed_mb_docker=%s\n' "$(_rc "${DF_DOCKER_OK:-0}" "$FREED_DOCKER" "$WANT_DOCKER")"
    printf 'would_free_mb_uv=%s\n' "$WOULD_UV"
    printf 'would_free_mb_venv=%s\n' "$WOULD_VENV"
    printf 'would_free_mb_worktree=%s\n' "$WOULD_WT"
    printf 'would_free_mb_duplicate_install=%s\n' "$WOULD_DUP"
    printf 'would_free_mb_runner_work=%s\n' "$WOULD_RW"
    printf 'would_free_mb_runner_cache=%s\n' "$WOULD_RC"
    printf 'would_free_mb_docker=%s\n' "$WOULD_DOCKER"
    printf 'candidates_uv=%s\n' "$(_class_rec "${VERDICT_UV:-not-run}" "${WANT_UV:-0}" "${HAVE_UV_CAND:-0}" "$CAND_UV")"
    printf 'classified_venv=%s\n' "$(_tally_rec "${WANT_VENV:-0}" "${HAVE_VENV_TALLY:-0}" "${CLASSIFIED_VENV:-}")"
    printf 'preserved_venv=%s\n' "$(_tally_rec "${WANT_VENV:-0}" "${HAVE_VENV_TALLY:-0}" "${PRESERVED_VENV:-}")"
    printf 'candidates_venv=%s\n' "$(_tally_rec "${WANT_VENV:-0}" "${HAVE_VENV_CAND:-0}" "${CAND_VENV:-}")"
    printf 'tally_venv=%s\n' "$([ "${WANT_VENV:-0}" = 1 ] && printf '%s' "${VENV_TALLY_COVER:-0/0}" || printf 'not-run')"
    printf 'tally_worktree=%s\n' "$([ "${WANT_WT:-0}" = 1 ] && printf '%s' "${WT_TALLY_COVER:-0/0}" || printf 'not-run')"
    # ⛔ An UNANSWERABLE class is recorded as such, never as a measured 0: a record reading
    # `verdict_worktree=not-run` beside `classified_worktree=0 preserved_worktree=0
    # preserved_reasons_worktree=none` is self-contradicting, and on a fail-closed abort (gh down,
    # `ps` empty, lock held) it is the shape that reads "healthy, nothing to do" for a pass that
    # produced no answer at all.
    printf 'candidates_worktree=%s\n' "$(_tally_rec "${WANT_WT:-0}" "${HAVE_WT_CAND:-0}" "$CAND_WT")"
    printf 'classified_worktree=%s\n' "$(_tally_rec "${WANT_WT:-0}" "${HAVE_WT_TALLY:-0}" "${CLASSIFIED_WT:-}")"
    printf 'preserved_worktree=%s\n' "$(_tally_rec "${WANT_WT:-0}" "${HAVE_WT_TALLY:-0}" "${PRESERVED_WT:-}")"
    printf 'preserved_reasons_worktree=%s\n' "$(_tally_rec "${WANT_WT:-0}" "${HAVE_WT_TALLY:-0}" "${REASONS_WT:-}")"
    # The delegate's deferred REMOVALS, on their own field: an armed pass whose budget ran out mid
    # removal records `removed=0 failed=0 late_preserved=0`, which reads as "nothing to do" unless
    # this is visible. `?`/`not-run` polarity is the same as every other class field.
    printf 'deferred_remove_worktree=%s\n' "$(_tally_rec "${WANT_WT:-0}" "${HAVE_WT_TALLY:-0}" "${DEFERRED_REMOVE_WT:-}")"
    printf 'main_proof=%s\n' "$(_tally_rec "${WANT_WT:-0}" "${HAVE_WT_TALLY:-0}" "${PROOF_WT:-}")"
    printf 'pr_merged=%s\n' "$(_tally_rec "${WANT_WT:-0}" "${HAVE_WT_TALLY:-0}" "${PRM_WT:-}")"
    # The delegate's OWN answer (#3041): `verdict_worktree=` is the exit-code reading and stays what it
    # was; this is what the reaper said about ITSELF, so "reclaimed nothing on a full box" is visible in
    # the status file instead of only inside the echoed delegate text.
    printf 'delegate_verdict_worktree=%s\n' "$(_tally_rec "${WANT_WT:-0}" "${HAVE_WT_TALLY:-0}" "${DELEGATE_VERDICT_WT:-}")"
    printf 'candidates_duplicate_install=%s\n' "$(_class_rec "${VERDICT_DUP:-not-run}" "${WANT_DUP:-0}" "${HAVE_DUP_CAND:-0}" "$CAND_DUP")"
    # ⛔ THIS CLASS'S COUNTER HAS TWO SPELLINGS, AND THEY ARE THE SAME NUMBER. Every sibling publishes
    # `candidates_<key>`, and the brief that added this class names it `cand_runner_work`; both are written
    # here from the SAME expression on adjacent lines, so they cannot disagree (the defect two surfaces of
    # one pass can produce is a STALE or re-derived value, not an alias of one expression). Either name
    # answers "how many candidates did runner-work see", which is the only reason the field exists.
    printf 'candidates_runner_work=%s\n' "$(_class_rec "${VERDICT_RW:-not-run}" "${WANT_RW:-0}" "${HAVE_RW_CAND:-0}" "$CAND_RW")"
    # ⛔ THE EIGHTH SUMMARY FIELD (#3057 review): the owner answers `unmeasurable=<n>` — entries KEPT
    # because its bounded walk could not answer — and the entry point lifted the other seven and dropped
    # it, so the one "could not decide" outcome had no channel in the record at all. Same polarity as
    # `_class_rec`: a class that could not be SET UP answers `?` (it measured nothing), a class this pass
    # did not SELECT answers `not-run`, and otherwise the owner's own number (or `?` if it did not answer).
    _unmeas_rec() {
        case "${VERDICT_RW:-not-run}" in
            misconfigured) printf '?' ;;
            not-run)       printf 'not-run' ;;
            *) [ "${WANT_RW:-0}" = 1 ] && printf '%s' "$RW_UNMEAS" || printf 'not-run' ;;
        esac
    }
    printf 'unmeasurable_runner_work=%s\n' "$(_unmeas_rec)"
    # ⛔ THE OTHER TWO TALLIES THE RECORD USED TO DROP (#3057 review, P2s), on `_unmeas_rec`'s polarity
    # rather than `_tally_rec`'s: a class that could not be SET UP answers `?` (it measured nothing), a
    # class this pass did not SELECT answers `not-run`, and otherwise the owner's own answer — `?` when the
    # owner never answered, which is exactly the cut-short case. `reaped_runner_work=` is the machine
    # channel for "what did it delete" (so a `?` beside `freed_mb_runner_work=0` says the figure is not a
    # measurement), and `gone_runner_work=` is the channel that tells an empty sink from a vanished one.
    _rw_tally_rec() {
        case "${VERDICT_RW:-not-run}" in
            misconfigured) printf '?' ;;
            not-run)       printf 'not-run' ;;
            *) [ "${WANT_RW:-0}" = 1 ] && printf '%s' "$1" || printf 'not-run' ;;
        esac
    }
    printf 'reaped_runner_work=%s\n' "$(_rw_tally_rec "$REAPED_RW")"
    printf 'gone_runner_work=%s\n' "$(_rw_tally_rec "$GONE_RW")"
    printf 'cand_runner_work=%s\n' "$(_class_rec "${VERDICT_RW:-not-run}" "${WANT_RW:-0}" "${HAVE_RW_CAND:-0}" "$CAND_RW")"
    # The class's own cause channel. `detail=` still carries it joined with its siblings (the supervisor
    # prints one line); this field exists so a reader can ask "why is runner-work not ok" without
    # parsing a shared sentence — and `--print-status` prints it, because a field no reader prints does
    # not exist.
    printf 'note_runner_work=%s\n' "$NOTE_RW"
    # ── class=runner-cache (#4168). Its ledger is deliberately NOT a copy of runner-work's: this class
    # publishes what an operator needs to answer "why did my 40 GB cache survive" — `skipped_live` (a
    # PATH the class DECLINED to prune — an install's `.cache`, a `_work/_temp`/`_diag` entry, or the
    # shared per-box root; ⛔ NOT a liveness count — since #4216 a live install whose
    # cache WAS pruned counts 0 here, and its work sinks are untouched either way; ⛔ and not every
    # not-pruned path, because an unmeasurable one counts in `unmeasurable=` and an over-bound one
    # with nothing removable in `kept=`. The arms are the `SKIPPED_LIVE` increments in
    # `scripts/reap-runner-cache.sh`, each of which returns before any delete), `kept` (a keep this pass
    # COUNTED — the class's AGGREGATE keep counter; ⛔ NOT every row the journal prints as `KEPT`: an
    # unmeasurable keep counts in `unmeasurable=`, and a cap-deferred candidate sets `capped=1` with
    # `remaining=` counting them),
    # `pruned`/`pruned_mb` (bounded by SIZE, not by the absence of a holder), `cache_mb` (the reading it
    # took), and `capped` (the per-pass cap stopped a REMOVAL — a whole-cache candidate as well as the
    # prune — and the next tick continues; ⛔ including a prune CLAMPED to the budget it had left, which
    # used to publish `capped=0 remaining=0` about the pass the cap had cut short).
    printf 'candidates_runner_cache=%s\n' "$(_class_rec "${VERDICT_RC:-not-run}" "${WANT_RC:-0}" "${HAVE_RC_CAND:-0}" "$CAND_RC")"
    # ── class=docker (#4165). Its ledger is deliberately its own shape: `reaped` and `reclaimed_any`
    # are BOTH published because they answer different questions — `reaped=` is what this class
    # REMOVED, and `reclaimed_any=` is whether docker's own report carried a non-zero figure, which is
    # the ONLY thing that lets this pass attribute a `df` delta to itself. A class that measured
    # nothing answers `?` on the same polarity as every sibling.
    printf 'candidates_docker=%s\n' "$(_class_rec "${VERDICT_DOCKER:-not-run}" "${WANT_DOCKER:-0}" "${HAVE_DOCKER_CAND:-0}" "$CAND_DOCKER")"
    _dk_tally_rec() {
        case "${VERDICT_DOCKER:-not-run}" in
            misconfigured) printf '?' ;;
            not-run)       printf 'not-run' ;;
            *) [ "${WANT_DOCKER:-0}" = 1 ] && printf '%s' "$1" || printf 'not-run' ;;
        esac
    }
    printf 'reaped_docker=%s\n' "$(_dk_tally_rec "$REAPED_DOCKER")"
    printf 'unmeasurable_docker=%s\n' "$(_dk_tally_rec "$DOCKER_UNMEAS")"
    printf 'note_docker=%s\n' "$NOTE_DOCKER"
    # ── class=logs (#4361) — the OS journal/syslog bound ────────────────────────────────────────
    printf 'freed_mb_logs=%s\n' "$(_rc "${DF_LOGS_OK:-0}" "$FREED_LOGS" "$WANT_LOGS")"
    printf 'would_free_mb_logs=%s\n' "$WOULD_LOGS"
    printf 'candidates_logs=%s\n' "$(_class_rec "${VERDICT_LOGS:-not-run}" "${WANT_LOGS:-0}" "${HAVE_LOGS_CAND:-0}" "$CAND_LOGS")"
    _lg_tally_rec() {
        case "${VERDICT_LOGS:-not-run}" in
            misconfigured) printf '?' ;;
            not-run)       printf 'not-run' ;;
            *) [ "${WANT_LOGS:-0}" = 1 ] && printf '%s' "$1" || printf 'not-run' ;;
        esac
    }
    printf 'reaped_logs=%s\n' "$(_lg_tally_rec "$(_tally_num "$HAVE_LOGS_REAPED" "$REAPED_LOGS")")"
    printf 'unmeasurable_logs=%s\n' "$(_lg_tally_rec "$LOGS_UNMEAS")"
    printf 'note_logs=%s\n' "$NOTE_LOGS"
    _rc_tally_rec() {
        case "${VERDICT_RC:-not-run}" in
            misconfigured) printf '?' ;;
            not-run)       printf 'not-run' ;;
            *) [ "${WANT_RC:-0}" = 1 ] && printf '%s' "$1" || printf 'not-run' ;;
        esac
    }
    printf 'reaped_runner_cache=%s\n' "$(_rc_tally_rec "$REAPED_RC")"
    printf 'skipped_live_runner_cache=%s\n' "$(_rc_tally_rec "$SKIPPED_LIVE_RC")"
    printf 'unmeasurable_runner_cache=%s\n' "$(_rc_tally_rec "$RC_UNMEAS")"
    printf 'cache_mb_runner_cache=%s\n' "$(_rc_tally_rec "$RC_CACHE_MB")"
    printf 'capped_runner_cache=%s\n' "$(_rc_tally_rec "$RC_CAPPED")"
    printf 'note_runner_cache=%s\n' "$NOTE_RC"
    # ── class=git-pack (#4451). Its ledger publishes the TWO different actions it can take on one
    # object store (`tmp_removed` scratch files, `repacked` whole stores) plus the three dispositions a
    # pass can reach without acting (`kept` under threshold, `deferred` behind a live writer or another
    # pass's lock, `failed` an action that errored). Without those, "why is the object store still
    # 58 GB" has no answer on the record — the class would read `freed_mb_git_pack=0` and nothing more.
    printf 'freed_mb_git_pack=%s\n' "$(_rc_gp "${DF_GP_OK:-0}" "$FREED_GP" "$WANT_GP")"
    printf 'would_free_mb_git_pack=%s\n' "$WOULD_GP"
    printf 'candidates_git_pack=%s\n' "$(_class_rec "${VERDICT_GP:-not-run}" "${WANT_GP:-0}" "${HAVE_GP_CAND:-0}" "$CAND_GP")"
    _gp_tally_rec() {
        case "${VERDICT_GP:-not-run}" in
            misconfigured) printf '?' ;;
            not-run)       printf 'not-run' ;;
            *) [ "${WANT_GP:-0}" = 1 ] && printf '%s' "$1" || printf 'not-run' ;;
        esac
    }
    printf 'tmp_removed_git_pack=%s\n' "$(_gp_tally_rec "$(_tally_num "$HAVE_GP_TMP" "$TMP_REMOVED_GP")")"
    printf 'repacked_git_pack=%s\n' "$(_gp_tally_rec "$(_tally_num "$HAVE_GP_REPACKED" "$REPACKED_GP")")"
    printf 'kept_git_pack=%s\n' "$(_gp_tally_rec "$GP_KEPT")"
    printf 'deferred_git_pack=%s\n' "$(_gp_tally_rec "$GP_DEFERRED")"
    printf 'failed_git_pack=%s\n' "$(_gp_tally_rec "$GP_FAILED")"
    printf 'note_git_pack=%s\n' "$NOTE_GP"
    printf 'verdict_uv=%s\n' "$VERDICT_UV"
    printf 'verdict_venv=%s\n' "$VERDICT_VENV"
    printf 'verdict_worktree=%s\n' "$VERDICT_WT"
    printf 'verdict_duplicate_install=%s\n' "$VERDICT_DUP"
    printf 'verdict_runner_work=%s\n' "$VERDICT_RW"
    printf 'verdict_runner_cache=%s\n' "$VERDICT_RC"
    printf 'verdict_docker=%s\n' "$VERDICT_DOCKER"
    printf 'verdict_git_pack=%s\n' "$VERDICT_GP"
    printf 'verdict_tmp_scratch=%s\n' "$VERDICT_TS"
    printf 'freed_mb_tmp_scratch=%s\n' "$(_rc "$DF_TS_OK" "$FREED_TS" "$WANT_TS")"
    _ts_rec() { _class_rec "$VERDICT_TS" "$WANT_TS" "$HAVE_TS_CAND" "$1"; }
    printf 'would_free_mb_tmp_scratch=%s\n' "$(_ts_rec "$WOULD_TS")"
    printf 'candidates_tmp_scratch=%s\n' "$(_ts_rec "$CAND_TS")"
    printf 'reaped_tmp_scratch=%s\n' "$(_ts_rec "$REAPED_TS")"
    printf 'kept_tmp_scratch=%s\n' "$(_ts_rec "$KEPT_TS")"
    printf 'failed_tmp_scratch=%s\n' "$(_ts_rec "$FAILED_TS")"
    printf 'unmeasurable_tmp_scratch=%s\n' "$(_ts_rec "$TS_UNMEAS")"
    printf 'note_tmp_scratch=%s\n' "$NOTE_TS"
    printf 'verdict_logs=%s\n' "$VERDICT_LOGS"
    # empty=no repo was skipped; otherwise `<repo>[<reason>], ...` — the subject the class verdict
    # never had (#2443).
    printf 'skipped_worktree=%s\n' "$SKIPPED_WT"
    printf 'repos=%s\n' "$(printf '%s' "$REPOS" | tr '\n' ',')"
    # ⛔ THE NORMAL RECORD IS UNCHANGED (#2443): BOTH fields appear only when this pass actually fell
    # back, so a healthy box's artifact stays byte-for-byte what every existing reader already parses.
    # An UNCONDITIONAL `state_dir=` was the first draft and it is wrong: it adds a line to the record of
    # every healthy pass on every box, to say where a pass ran when the answer is the configured path
    # the reader already holds. `state_dir` is where THIS pass's lock/log/scratch/record lived;
    # `state_dir_primary` is the configured dir it could not use.
    if [ -n "$STATE_DIR_PRIMARY_NOTE" ]; then
        printf 'state_dir=%s\n' "$STATE_DIR"
        printf 'state_dir_primary=%s\n' "$STATE_DIR_PRIMARY"
    fi
    # ── UNDER-RECLAIM: the signal this box did not have (#3278) ───────────────────────────────
    # A pass that RUNS, exits 0 and frees 58 MB while the box grows 2,900 MB/h is the failure this
    # line exists to make visible: "the reaper is healthy" and "the disk still went to zero" were
    # both true on cell-3 at 07:05Z, and nothing alerted until a lane happened to measure. This is a
    # THRESHOLD inside the pass's own record — not a new subsystem, not a second timer, not a second
    # reaper. It fires only in an APPLY pass (a dry run is not expected to free anything) and never
    # changes the exit status: promotion to a non-zero exit is the #2156 defect this file already
    # carries enough of.
    _urb_min="${_urb_min:-512}"
    _low_free="${_low_free:-4096}"
    # ⛔ FIVE CLASSES, NOT FOUR — the sum is stated ONCE here and it must include every class the pass
    # can free from, or this alert LIES in the one direction it exists to catch. Written against the
    # four-class tree; merged with `runner-work`, whose whole justification is a box that reclaimed 19 G
    # in ONE class while reading healthy — so a four-class sum would have reported
    # `alert=under-reclaim` on the pass that just fixed the box. `FREED_RW` is the same unit (MB, a df
    # delta), and `TOTAL` above is the same sum, so the two surfaces cannot disagree.
    _freed_total=$(( ${FREED_UV:-0} + ${FREED_VENV:-0} + ${FREED_WT:-0} + ${FREED_DUP:-0} + ${FREED_RW:-0} + ${FREED_RC:-0} + ${FREED_DOCKER:-0} + ${FREED_GP:-0} + ${FREED_LOGS:-0} + ${FREED_TS:-0} ))
    # ⛔ THE SIXTH CLASS IS IN THE SUM (#4169 review, P3). `runner-cache` was missing here, so
    # `freed_mb_total=` — and the `alert=under-reclaim` derived from the same total — silently excluded
    # everything the newest class freed: a box whose ONLY reclamation was its runner caches read
    # `freed_mb_total=<small>` beside `freed_mb_runner_cache=<GB>`, and the under-reclaim alarm fired on a
    # pass that had in fact freed the space. The class's own field was already correct, which is exactly
    # how a missing term survives review: every number a reader checked was right.
    _free_mb=""
    # ⛔ `${REAP_AW_ROOTS%%:*:-/tmp}` IS NOT A DEFAULT — it is the pattern `*:-/tmp`, so with
    # REAP_AW_ROOTS unset the expansion aborted and `free_mb` was `unmeasured` on exactly the path the
    # shipped unit uses (the template sets no REAP_AW_ROOTS): the whole alert was inert (review of
    # #3278, measured). Default first, then strip the host list, then read the root the pass sweeps.
    _first_root="${REAP_AW_ROOTS:-/tmp}"; _first_root="${_first_root%%:*}"
    _kb="$(free_kb_for_path "$_first_root")"
    case "${_kb:-}" in ''|*[!0-9]*) : ;; *) _free_mb=$(( _kb / 1024 )) ;; esac
    # ⛔ A DRY RUN HAS NOT FREED ANYTHING: printing `freed_mb_total=0` there is a measured-looking
    # zero for a pass that never intended to reclaim (review of #3278).
    # ⛔ AND AN UNMEASURED CLASS MAKES THE SUM UNKNOWABLE — its `FREED_*` is a 0 nobody confirmed, so the
    # sum under-counts a class that may have freed gigabytes, which is exactly the premise
    # `alert=under-reclaim` asserts ("the pass RAN and did not keep up"). The class's own field is already
    # `unmeasured`; the total and the alert must not contradict it. ONE predicate, every cause.
    if [ "${_total_unmeasured:-0}" = 1 ]; then printf 'freed_mb_total=unmeasured\n'
    elif is_dry; then printf 'freed_mb_total=not-applicable\n'
    else printf 'freed_mb_total=%s\n' "$_freed_total"; fi
    printf 'free_mb_root=%s\n' "$_first_root"
    printf 'free_mb=%s\n' "${_free_mb:-unmeasured}"
    # ⛔ THE ALERT IS GATED ON THE **MEASURED SUBSET**, NOT ON THE WHOLE SUM (#3057 review, measured).
    # It used to require `_total_unmeasured = 0`, so ONE unmeasured class (a missing delegate, a df that
    # would not answer) silenced `alert=under-reclaim` on a box below the floor whose MEASURED classes
    # demonstrably did not keep up — the near-full-disk alarm switched off by an unrelated measurement
    # failure, and nothing else in the repo recomputes it. `_measured_total` is `none` only when NO class
    # measured anything (a pass whose only class never ran must not say `did not keep up`), which is the
    # recorded decision; any measured class is enough to assert about what it freed. Measured before the
    # fix: `--only venv` alone alerted, `--only venv,runner-work` with the owner missing alerted NOTHING.
    if [ "${_measured_total:-none}" != none ] && ! is_dry && [ -n "$_free_mb" ] && [ "$_free_mb" -lt "$_low_free" ] && [ "$_measured_total" -lt "$_urb_min" ]; then
        printf 'alert=under-reclaim\n'
        printf 'alert_detail=freed_mb=%s (< %s) while free_mb=%s (< %s) — the pass RAN and did not keep up%s\n' \
               "$_measured_total" "$_urb_min" "$_free_mb" "$_low_free" \
               "$([ "${_total_unmeasured:-0}" = 1 ] && printf ' (measured classes only: another class went unmeasured, so the pass total is a lower bound)' || printf '')"
        log "disk-reaper: ⚠️ UNDER-RECLAIM freed_mb=${_measured_total} < ${_urb_min}MB while free_mb=${_free_mb} < ${_low_free}MB — this pass ran and did not keep up; the box can still reach zero"
    fi
    printf 'detail=%s\n' "$DETAIL"
    return 0
}

# ⛔ THE RECORD'S NAME COMES FROM `$STATUS`, NOT FROM A LITERAL HERE (#4168). It was a hardcoded
# `disk-reaper.status`, so the SIZE-TRIGGERED pass — which must keep its own record so it cannot
# overwrite the hourly pass's — wrote the hourly name into whatever dir it was given and the two passes
# clobbered one record. One declaration (the `STATUS` the rest of this file already reads) means the
# writer and the reader cannot disagree about which file a pass's verdict lives in.
write_record() { # <dir> — 0 when the record was written and renamed into place
    local d="$1" tmp name
    name="$(basename "$STATUS")"
    tmp="$d/$name.tmp.$$"
    record_body >"$tmp" 2>/dev/null || { rm -f "$tmp" 2>/dev/null; return 1; }
    mv -f "$tmp" "$d/$name" 2>/dev/null || { rm -f "$tmp" 2>/dev/null; return 1; }
    return 0
}

RECORD_DIR=""
if [ "$STATE_DIR_PRIMARY" != "$STATE_DIR" ] && state_dir_writable "$STATE_DIR_PRIMARY"; then
    RECORD_DIR="$STATE_DIR_PRIMARY"
else
    RECORD_DIR="$STATE_DIR"
fi
write_record "$RECORD_DIR" 2>/dev/null \
    || { if [ "$RECORD_DIR" != "$STATE_DIR" ] && write_record "$STATE_DIR"; then
             log_line "disk-reaper: ⚠ cannot write the pass record to $RECORD_DIR — it is at $STATE_DIR/$(basename "$STATUS") instead"
         else
             RECORD_DIR=""
         fi; }
[ -z "$RECORD_DIR" ] && { log_line "disk-reaper: ⛔ cannot write the pass record $STATUS — the PREVIOUS record still stands (readers will keep seeing it until it goes stale); this pass's exit code is the only witness to this run"
             # ⛔ 5 AND 6 ARE GREEN BECAUSE THE RECORD CARRIES THE ALARM. With no record there is no alarm
             # channel left, so any non-3 verdict becomes 4 (a filesystem problem) instead of exiting green
             # over an un-writable state dir.
             [ "$verdict" = 3 ] || verdict=4; }
# ⛔ THE PASS-END LOG LINE IS THE THIRD WRITER OF THE SAME FIGURE, and it was still publishing the sum (#3057
# review, P2). `freed_mb=$TOTAL` computes straight from a sum that added an UNCONFIRMED `0` for an
# unmeasured class, so this line said `freed_mb=0` while the record written a few lines above it said
# `freed_mb=unmeasured` — two surfaces of ONE pass disagreeing about whether anybody measured it, and the log
# is what a postmortem reads. It follows the SAME predicate as the record, or the two disagree again.
# ⛔ AND THE PER-CLASS FIELDS USE `_pc`, because the raw counters made this line disagree with its own
# sibling on stdout: a `--only venv` pass printed `uv=0 venv=0 worktree=0 duplicate_install=0` here while
# the pass-end stdout line rendered `uv=not-run …`, and a df-failed class printed `venv=0` here while the
# record said `freed_mb_venv=unmeasured`. One pass, one vocabulary — `not-run`/`unmeasured`/`NMB`.
_freed_log="$TOTAL"
if [ "${_total_unmeasured:-0}" = 1 ]; then _freed_log="unmeasured"; fi
log "==== pass end mode=$MODE_TEXT verdict=$verdict freed_mb=$_freed_log uv=$(_pc "${DF_UV_OK:-0}" "$FREED_UV" "$WANT_UV") venv=$(_pc "${DF_VENV_OK:-0}" "$FREED_VENV" "$WANT_VENV") worktree=$(_pc "${DF_WT_OK:-0}" "$FREED_WT" "$WANT_WT") duplicate_install=$(_pc "${DF_DUP_OK:-0}" "$FREED_DUP" "$WANT_DUP") runner_work=$(_pc "${DF_RW_OK:-0}" "$FREED_RW" "$WANT_RW") runner_cache=$(_pc "${DF_RC_OK:-0}" "$FREED_RC" "$WANT_RC") docker=$(_pc "${DF_DOCKER_OK:-0}" "$FREED_DOCKER" "$WANT_DOCKER") git_pack=$(_pc "${DF_GP_OK:-0}" "$FREED_GP" "$WANT_GP") logs=$(_pc "${DF_LOGS_OK:-0}" "$FREED_LOGS" "$WANT_LOGS") tmp-scratch=$(_pc "${DF_TS_OK:-0}" "$FREED_TS" "$WANT_TS") candidates=$CAND_TOTAL ===="

exit "$verdict"
