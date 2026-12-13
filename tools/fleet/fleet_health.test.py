#!/usr/bin/env python3
"""tools/fleet/fleet_health.test.py — hermetic suite for the REAPER table in fleet-health.py (#1862).

`tools/fleet/fleet-health.py`'s `reaper_section()` is the repo's only instrument for the class
*"a scheduled reaper that fails SILENTLY"* — its own measured evidence is `com.eldato.pi-cache-reap`
at exit 5 for days, `com.tortoise.worktree-reaper` loaded-and-inert, and three cloud cells at a
disk-full. It reads a HARD-CODED tuple, so a newly scheduled reaper that is not in that tuple is
never read at all: the section prints its rows and exits 0 over a job that may be `NOT INSTALLED`,
loaded-and-inert, or aborting fail-closed on every pass. That is a false PASS from a liveness
instrument, which is why the panel is pinned here rather than left to a reader's memory.

Restored by #1862 and pinned by this suite:
  * `REAPERS` carries `("com.eldato.pi-reap-orphans", "orphan")`;
  * `REQUIRED_LABELS` carries the label (its plist has NO `{{TORTOISE_REPO}}` placeholder, so
    `install-launchd.sh` installs it unconditionally — absence is a missing clock, not a skip);
  * `REAPER_CODES["orphan"]` is the script's OWN vocabulary `{0, 2, 3, 4}`, and its `4` is
    "a kill FAILED", deliberately NOT `worktree`'s `4` ("a removal FAILED") — the conflation the
    table's own comment forbids. `3` is fail-closed (*nothing was signalled*) and therefore an
    ALARM, unlike `cache`'s benign `4` (another pass holds the lock).

    python3 tools/fleet/fleet_health.test.py
    python3 tools/fleet/fleet_health.test.py --red-control

RED CONTROL — the entries in `MUTATIONS` below, each written to a TEMP copy and re-imported (a mutation
the suite does not catch is reported as a suite FAILURE). ⛔ THE LIST IS THE SOURCE, NOT THIS MAP: the
count here had already drifted (it said "eight" plus "its two" while the ledger held more than the map
said), so nothing below carries a number any more. The first entry is the pre-fix state of the lane census, so that leg is
proved non-vacuous against it:

  * neuter the lane-census reconciliation      -> 5 paired CENSUS reds (the fifth is the
                                                 exit-code check), plus collateral reds in the
                                                 other census checks — **30 CENSUS reds**
                                                 (census-only; the same run prints 31 `❌`
                                                 lines because the ambient HARNESS failure is
                                                 included and is red on the UNMUTATED module too)
  * drop `attributed` from main()                -> 4 CENSUS reds (the healthy-box arms: the
                                                 3 must_red pairs plus the unreadable-table arm,
                                                 which reds as collateral) — the OPPOSITE
                                                 polarity to the mutation above: it makes the
                                                 census cry wolf on every live box
  * split the UNVERIFIED tails on `attributed`   -> 2 paired EXITLINE reds (the tail must follow
                                                 the note's words, not a count)
  * let the census speak about an unread roster   -> 1 paired CENSUS red (the store-read guard:
                                                 a failed STORE read must not be reported as a
                                                 stale ROSTER)
  * drop the orphan row from REAPERS            -> REGISTERED red  (the pre-#1862 module)
  * re-file "orphan" as "worktree"              -> REGISTERED red + DRIFT red + MEANING-IV red
  * drop the label from REQUIRED_LABELS         -> REQUIRED red + ABSENT red
  * flatten orphan exit 4 to benign ("ok")      -> DRIFT red + MEANING-IV red

#3372 added a leg of its own (`leg_lane_container_reap`), so the control carries its mutations:

  * count a LIVE worktree's container as orphaned -> 2 CONTAINER-REAP reds (the exclusion that keeps a
                                                 healthy box quiet)
  * report the over-age symptom but never alarm   -> 1 CONTAINER-REAP red (the symptom must reach the
                                                 exit status, or no scheduler can see it)

The container leg is driven by fake `docker`/`launchctl`/`git` probes (`_FakeContainerProbes`), never
by the host's daemon: a leg that shelled out would assert about the RUNNER — a CI box has no Docker
daemon, a dev Mac has one — and that ambient input is also why `_drive` stubs
`lane_container_reap_section`, so the census arms in `main()` never reach it.

⛔ A paired check counts as RED only when it printed the `❌` MARKER. `check()` prints the same
message text for pass and fail, so "the message appears in the mutant's output" is satisfied by a
GREEN leg as well — a text-presence control reports REDs that never happened (measured: the
`orphan`->`worktree` mutation left the whole MEANING-III (exit 3) leg green, because worktree's
exit-3 text also contains "fail-closed", yet the control printed it as red). Membership in
`MUTATIONS[i][2]` is therefore matched against `RED_MARK + msg`, never the bare message.

`leg_drift` carries its own non-vacuity probe: it scans the script through `scan_exits()` and that
scanner is checked against a synthetic snippet in the INDENTED standalone shape the script writes
its fail-closed aborts in (`        exit 3`), which a column-0-only `^` anchor does not match.

Zero-dep by construction: python3 only. The module is loaded by path (its filename has a hyphen),
`launchctl` is never executed (a fake `subprocess.run` returns a table), and `sys.platform` is
patched for the duration of a leg and restored in a `finally`, so nothing touches the real fleet
or the real launchd.

⛔ ONE EXCEPTION, STATED RATHER THAN HIDDEN: `leg_lane_census` is the first leg to call `main()`
(**ten** `_drive` arms), and `main()` reaches the REAL process table — read-only, never written —
once PER RECORDED LANE for three distinct reads: a lane-row `cputime_secs`, one `_observed` ->
`scripts/lib/pid-identity.sh probe`, and a `cputime_secs` from the STATE snapshot write the
enumeration runs for every recorded pid. Per recorded lane that is 3; what each arm actually
reaches:

  * the TWO ALL-DEAD arms (`rc_stale`, `rc_unv`) — seven records: 14 + 7 = **21 each**, because
    `_observed` runs through the REAL probe there;
  * the TWO HOLDER arms (`rc_live`, `rc_liveu`) — seven records: 2 × 7 = **14 each**, because
    `_observed` is stubbed to `holder`, so only the two `cputime_secs` reads per record remain;
  * the abstaining-record arm — one record reading `os.getpid()`, bound 3;
  * the FULLY-ABSTAINING arm (`observed="unreadable"`) — SEVEN records, every one reading
    `os.getpid()`: 2 × 7 = **14**, because `_observed` is stubbed so only the two `cputime_secs`
    reads per record remain;
  * the THREE default-store arms (`pi=9`, `pi=None`, `pi=0`) and the CORRUPT-STORE arm
    (`corrupt_store=True`) — no ROSTERED record (`_drive`'s default store holds two non-rostered
    sessions, and the corrupt store holds none at all), so they reach the table **zero** times.

Every one of the fixture-based reads targets the FIXTURE's pid (`99999999`), so they are not "about
THIS process". The abstaining-record and FULLY-ABSTAINING arms are the ones that read
`os.getpid()`, and they ARE independent of what those reads return — their lanes are
`pidStartSeconds`-absent, which abstains regardless (`_observed` is stubbed in the
FULLY-ABSTAINING arm only; the abstaining-record arm calls the REAL probe — hence its bound of 3).
The TWO ALL-DEAD `_drive` arms (`rc_stale`, `rc_unv`) are NOT independent:
each turns on `_observed(99999999, 1000000000)` returning `absent` through the REAL probe, i.e. on
a usable `ps` for a nonexistent pid. That dependency is named by the `CENSUS: PRECONDITION:`
check, so a host-level `ps` failure surfaces AS THAT CHECK rather than as a silent pass. (The
other all-dead coverage in this leg is PREDICATE-only — `lane_census()` called with literals — so
it never reaches `_observed` at all.) The earlier "touches no real process table" guarantee would
have hidden all of this.
"""

from __future__ import annotations

import importlib.util
import hashlib
import io
import json
import os
import re
import shutil
import subprocess
import sys
import tempfile

HERE = os.path.dirname(os.path.abspath(__file__))
MODULE_PATH = os.path.normpath(os.path.join(HERE, "fleet-health.py"))
REAPER_PATH = os.path.normpath(os.path.join(HERE, "..", "..", "scripts", "pi-reap-orphans.sh"))
LABEL = "com.eldato.pi-reap-orphans"

PASS = 0
FAIL = 0

# The two markers are the suite's ONLY machine-checkable polarity signal (see the module docstring):
# the message text is identical for pass and fail, so anything reading the output must key on these.
GREEN_MARK = "  ✅ "
RED_MARK = "  ❌ "


def ok(msg):
    global PASS
    PASS += 1
    print("%s%s" % (GREEN_MARK, msg))


def bad(msg):
    global FAIL
    FAIL += 1
    print("%s%s" % (RED_MARK, msg))


def check(cond, msg):
    ok(msg) if cond else bad(msg)
    return bool(cond)


class _FakeRun:
    """Stand-in for the `subprocess` module name inside fleet-health.py (never spawns anything)."""

    def __init__(self, table):
        self.table = table
        self.calls = 0

    def run(self, argv, **kwargs):  # noqa: D401 - the module's only call is `launchctl list`
        self.calls += 1
        return subprocess.CompletedProcess(argv, 0, stdout=self.table, stderr="")


def load_module(path=MODULE_PATH, name="fleet_health_under_test"):
    """Load `fleet-health.py` by path (the hyphen makes it un-importable by name)."""
    spec = importlib.util.spec_from_file_location(name, path)
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


def launchctl_table(rows, extra=""):
    """`launchctl list` output: a header line, then PID<TAB>Status<TAB>Label."""
    lines = ["PID\tStatus\tLabel"]
    if extra:
        lines.append(extra)
    for status, label in rows:
        lines.append("1234\t%s\t%s" % (status, label))
    return "\n".join(lines) + "\n"


def run_section(mod, table, launchctl_available=True, tortoise_repo_resolved=False):
    """Call reaper_section() as macOS, capturing (text, alarms). Returns (stdout_text, alarms, fake).

    `reaper_section()` PROBES FOR THE TOOL, NOT THE PLATFORM (main's `shutil.which("launchctl")`
    gate): a host whose launchd table cannot be read is an ABSTENTION and must never be reported as
    "every label NOT INSTALLED". A macOS host always answers the probe, so a leg that asserts the
    exit table must model that — with `launchctl` absent (as on a Linux runner) the section would
    otherwise return before exercising anything, and the leg would pass over an unread table.
    `launchctl_available=False` drives the abstention arm itself.

    ⛔ `_tortoise_repo_resolved` IS PINNED TOO (#1863 review, P1 — ISSUE 1). It was the last
    ambient input this harness left unpinned: it reads THIS BOX (TORTOISE_REPO and the four
    installer candidates), so on a box where a checkout resolves the NON-required arm ran instead
    of the required one, and `leg_absent`'s two plain-substring assertions were satisfied by the
    WRONG alarm — the `ABSENT` pin stayed green on the very mutant it exists to catch (a
    `REQUIRED_LABELS` entry dropped), while `--red-control` reported that mutation as NOT red. One
    suite, two opposite verdicts, decided by an environment variable. `tortoise_repo_resolved=False`
    is the "box with no checkout" arm (the required branch); `True` drives the non-required arm,
    which `leg_absent_checkout` pins separately so neither branch is untested.
    """
    fake = _FakeRun(table)
    real_platform, real_subprocess = mod.sys.platform, mod.subprocess
    real_which = mod.shutil.which
    real_resolved = mod._tortoise_repo_resolved
    import io
    from contextlib import redirect_stdout
    buf = io.StringIO()
    mod.sys.platform = "darwin"
    mod.subprocess = fake
    mod._tortoise_repo_resolved = (lambda: True) if tortoise_repo_resolved else (lambda: False)
    mod.shutil.which = (lambda name: "/usr/bin/launchctl" if name == "launchctl" else real_which(name)) \
        if launchctl_available else (lambda name: None)
    try:
        with redirect_stdout(buf):
            alarms = mod.reaper_section()
    finally:
        mod.sys.platform = real_platform
        mod.subprocess = real_subprocess
        mod.shutil.which = real_which
        mod._tortoise_repo_resolved = real_resolved
    return buf.getvalue(), alarms, fake


def leg_launchctl_abstention(mod):
    """Main's guard: an unreadable launchd table is an ABSTENTION, never "no reapers"."""
    text, alarms, fake = run_section(mod, launchctl_table([]), launchctl_available=False)
    check(fake.calls == 0, "ABSTAIN: no launchctl table is read when the tool is absent")
    check("not applicable on this host" in text,
          "ABSTAIN: the absent tool is reported as not applicable — text: %r" % text.strip())
    check(not [a for a in alarms if LABEL in a],
          "ABSTAIN: the required label is NOT reported NOT INSTALLED on a host without launchd — %r"
          % (alarms[:1],))
    check(not [a for a in alarms if "launchctl unreadable" in a],
          "ABSTAIN: a host that never had launchd is not an unreadable-table alarm — %r" % (alarms[:1],))


# ── legs ─────────────────────────────────────────────────────────────────
def leg_registered(mod):
    families = dict(mod.REAPERS)
    check(LABEL in families,
          "REGISTERED: %s is in REAPERS (a label absent from that tuple is never read at all)" % LABEL)
    check(families.get(LABEL) == "orphan",
          "REGISTERED: its family is 'orphan' (got %r)" % (families.get(LABEL),))
    check("orphan" in mod.REAPER_CODES,
          "REGISTERED: REAPER_CODES has an 'orphan' table")
    check(LABEL in mod.REQUIRED_LABELS,
          "REQUIRED: %s is in REQUIRED_LABELS (its plist has no {{TORTOISE_REPO}}, so it installs unconditionally)" % LABEL)
    # No duplicate label: two rows for one label would print the same job twice and index one family.
    labels = [lbl for lbl, _ in mod.REAPERS]
    check(len(labels) == len(set(labels)), "REGISTERED: no duplicate label in REAPERS")


def leg_meaning(mod, code, expect_substr, forbid=(), expect_alarm=True, tag=""):
    text, alarms, fake = run_section(mod, launchctl_table([(str(code), LABEL)]))
    check(fake.calls == 1, "  %s: read `launchctl list` exactly once" % tag)
    check(LABEL in text, "MEANING %s: exit %d is REPORTED (the label has a row)" % (tag, code))
    row = next((ln for ln in text.splitlines() if LABEL in ln), "")
    check(expect_substr.lower() in row.lower(),
          "MEANING %s: exit %d says %r — row: %s" % (tag, code, expect_substr, row.strip()))
    for f in forbid:
        check(f.lower() not in row.lower(),
              "MEANING %s: exit %d does NOT borrow %r — row: %s" % (tag, code, f, row.strip()))
    if expect_alarm:
        hit = [a for a in alarms if LABEL in a]
        check(bool(hit), "MEANING %s: exit %d raises an ALARM — %r" % (tag, code, hit[:1]))
    else:
        check(not [a for a in alarms if LABEL in a],
              "MEANING %s: exit %d raises NO alarm" % (tag, code))


# `^` MUST be free to be followed by indentation: this script writes its fail-closed aborts as an
# indented STANDALONE statement (`        exit 3`, 12 such lines at this head), which a column-0-only
# anchor never matches — the vocabulary then reads a smaller set than the file can produce, so a new
# `        exit 5` abort would leave DRIFT green. The `[;&{|]` arm covers the one-liner forms
# (`… || exit 2`, `x; exit 0`, `*) usage; exit 2 ;;`).
EXIT_RE = re.compile(r"(?:^|[;&{|])\s*exit\s+(\d+)\b")


def scan_exit_lines(src):
    """[(line number, code)] for every statement-position `exit N` in a script's SOURCE."""
    hits = []
    for lineno, line in enumerate(src.splitlines(), 1):
        if line.lstrip().startswith("#"):
            continue
        for m in EXIT_RE.finditer(line):
            hits.append((lineno, int(m.group(1))))
    return hits


def scan_exits(src):
    """Statement-position `exit N` codes in a shell script's SOURCE (comments excluded)."""
    return {code for _, code in scan_exit_lines(src)}


def leg_drift(mod):
    """The table must be the SCRIPT's vocabulary, not a plausible-looking guess.

    Every statement-position `exit N` in scripts/pi-reap-orphans.sh must be a registered key of
    the orphan family: an unregistered code prints `UNRECOGNISED exit N — treated as broken`,
    which is the safe direction but means the drift was never reviewed. Comments/echo strings
    (`… (exit 3)`) are not statement position, so they cannot make this leg misfire.
    """
    # Non-vacuity probe of the SCANNER (not of the table): the snippet carries the indented
    # standalone shape and the two one-liner shapes the script actually uses. Pre-fix the
    # column-0-only anchor measured {} here.
    probe = "if x; then\n        exit 5\nfi\ny || exit 7\nz; exit 8\n"
    check(scan_exits(probe) == {5, 7, 8},
          "DRIFT: the exit scanner sees an INDENTED standalone `exit N` as well as the one-liners "
          "(measured %s)" % sorted(scan_exits(probe)))
    if not os.path.exists(REAPER_PATH):
        bad("DRIFT: %s is missing — cannot check the exit vocabulary" % REAPER_PATH)
        return
    src = open(REAPER_PATH, encoding="utf-8").read()
    # …and the same property ON THE REAL FILE, which is where the blind spot bit: this script writes
    # its fail-closed aborts as an indented standalone statement, so a scanner that only sees the
    # one-liner forms reads 11 lines here and misses 12 (every `exit 3` abort + the `--list` exit 0).
    # A code-set equality cannot catch that (the missed 3/0 are already in the set), so the pin is
    # LINE IDENTITY: every standalone-abort line must be one the scanner actually visited.
    standalone = {i for i, ln in enumerate(src.splitlines(), 1)
                  if re.match(r"^\s+exit\s+\d+\s*$", ln)}
    seen = {i for i, _ in scan_exit_lines(src)}
    check(bool(standalone) and standalone <= seen,
          "DRIFT: every indented standalone abort in the script is counted (%d line(s); missed %s)"
          % (len(standalone), sorted(standalone - seen) or "none"))
    codes = scan_exits(src)
    check(codes == {0, 2, 3, 4},
          "DRIFT: the script's statement-position exits are {0,2,3,4} (measured %s)" % sorted(codes))
    table = mod.REAPER_CODES.get("orphan", {})
    missing = sorted(codes - set(table))
    check(not missing,
          "DRIFT: every exit the script can produce is registered in REAPER_CODES['orphan']"
          + ("" if not missing else " — unregistered: %s" % missing))
    extra = sorted(set(table) - codes)
    check(not extra,
          "DRIFT: no registered code is unreachable (dead arm the script never returns)"
          + ("" if not extra else " — unreachable: %s" % extra))
    # `orphan`'s 3 is fail-closed on its OWN probes; `worktree`'s 3 blends library/git/gh/log with a
    # held lock and says so. The rows a monitor reads for this label must not BE worktree's blended
    # sentence — that is the family discriminator exit 3 CAN carry, and it is resolved through the
    # label's own family mapping (so re-filing the label under another family reds it). Its TEXT,
    # not the phrase "fail-closed": both families carry that phrase, which is why the MEANING-III leg
    # stays green on a re-file and is NOT listed as a paired red.
    family = dict(mod.REAPERS).get(LABEL)
    fam3 = mod.REAPER_CODES.get(family, {}).get(3, ("", False))[0]
    worktree3 = mod.REAPER_CODES.get("worktree", {}).get(3, ("", False))[0]
    check(family is not None and bool(fam3) and fam3 != worktree3,
          "DRIFT: %s is filed under a family whose exit 3 is its own fact, not worktree's blended one"
          % LABEL)
    # The script reaches `exit 4` by TWO paths — `TERM-FAILED` (the SIGTERM was not delivered, and it
    # deliberately does not escalate) and `KILL-FAILED` (survived SIGKILL / death unprovable) — both
    # incrementing FAILED (:1315, :1357). A meaning that names only one of them is a half-truth about
    # the code, so it is derived from the script rather than pinned as prose.
    if "TERM-FAILED" in src and "KILL-FAILED" in src:
        meaning = table.get(4, ("", False))[0].lower()
        check("term" in meaning and "kill" in meaning,
              "DRIFT: exit 4's meaning names BOTH counted failure modes (TERM-FAILED + KILL-FAILED) — got %r"
              % table.get(4, ("", False))[0])


def leg_absent(mod):
    """A REQUIRED label that launchd does not list is an alarm, not silence."""
    text, alarms, _ = run_section(mod, launchctl_table([], extra="-\t0\tcom.apple.something"))
    check(LABEL + " " in text and "NOT INSTALLED" in text,
          "ABSENT: an uninstalled REQUIRED label prints NOT INSTALLED — row: %s"
          % next((ln.strip() for ln in text.splitlines() if LABEL in ln), "(missing)"))
    # The alarm must be the ORPHAN label's own AND the REQUIRED one. Two independent
    # discriminators, because the label check alone was satisfiable by the WRONG arm:
    # on a box where a tortoise checkout resolves, the non-required branch prints
    # "NOT INSTALLED although a tortoise checkout resolves" — which contains both the
    # label and "NOT INSTALLED", so an `any(LABEL in a and "NOT INSTALLED" in a …)`
    # assertion stayed green with the label dropped from REQUIRED_LABELS (#1863
    # review, P1). `run_section` now pins the resolver, and this check keys on the
    # required-ONLY sentence so it reds on the mutation in either environment.
    check(any(LABEL in a and "a box with no clock has no reaper" in a for a in alarms),
          "ABSENT: an uninstalled REQUIRED label raises the required-only alarm — %r"
          % (alarms[:1],))
    check(not [a for a in alarms if "tortoise checkout resolves" in a],
          "ABSENT: ... and NOT the non-required (checkout-resolvable) alarm — %r"
          % (alarms[:1],))


def leg_absent_checkout(mod):
    """The OTHER arm: with a checkout resolvable, an absent NON-required label IS an alarm.

    Pinned so neither branch of `reaper_section()`'s absent-label split is untested — the
    P1 in the #1863 review was exactly one branch silently replacing the other.
    """
    optional = [lbl for lbl, _fam in mod.REAPERS if lbl not in mod.REQUIRED_LABELS]
    if not optional:
        check(False, "ABSENT-CHECKOUT: REAPERS carries an optional label to exercise this arm")
        return
    label = optional[0]
    text, alarms, _ = run_section(mod, launchctl_table([], extra="-\t0\tcom.apple.something"),
                                  tortoise_repo_resolved=True)
    check(any(label in a and "tortoise checkout resolves" in a for a in alarms),
          "ABSENT-CHECKOUT: an absent optional label alarms when a checkout resolves — %r"
          % (alarms[:1],))
    check(any(label in ln and "IS resolvable" in ln for ln in text.splitlines()),
          "ABSENT-CHECKOUT: ... and its row names the resolved checkout, not a skip")
    text, alarms, _ = run_section(mod, launchctl_table([], extra="-\t0\tcom.apple.something"))
    check(not [a for a in alarms if label in a],
          "ABSENT-CHECKOUT: the same label is a legitimate SKIP with no checkout — %r"
          % (alarms[:1],))


def leg_no_verdict(mod):
    """`-` is 'no exit since load' — an abstention, never an alarm (a fresh login must not red)."""
    text, alarms, _ = run_section(mod, launchctl_table([("-", LABEL)]))
    check("no exit since load" in text,
          "NO-VERDICT: a `-` status prints as an abstention")
    check(not [a for a in alarms if LABEL in a],
          "NO-VERDICT: a `-` status raises no alarm")


def leg_unrecognised(mod):
    text, alarms, _ = run_section(mod, launchctl_table([("9", LABEL)]))
    check("UNRECOGNISED exit 9" in text,
          "UNRECOGNISED: an unregistered code is reported, not assumed benign")
    check(any(LABEL in a and "UNRECOGNISED" in a for a in alarms),
          "UNRECOGNISED: an unregistered code alarms")


def leg_harness_apply(mod):
    """#2416 — the harness-apply pass record. The HEADLINE is `behind`, not the exit code.

    The measured defect this row exists for: a box 91 commits behind `main` whose every signal read
    "auto". A record can therefore be perfectly well formed, recent, and `rc=0`-adjacent while the
    checkout has not moved — so `behind>0` alarms on the NUMBER, and every refusal (an ahead box, a
    tree that could not be preserved) alarms on the ACTION it names.
    """
    import time as _time
    d = tempfile.mkdtemp(prefix="ha-record-")
    # ⛔ A SECOND DIRECTORY, AND IT IS WHAT MAKES THE "no schedule" ARM HERMETIC (#3527). Popping
    # `HARNESS_APPLY_STATE_DIR` does not isolate that arm — it RE-TARGETS it at the reader's DEFAULT,
    # `~/.pi/agent/state/harness-apply.status`, and `harness_apply_record()` takes its no-record path
    # only when THAT file is absent. On a box that actually runs the harness (a cell, a hub, the
    # fleet's own runners) the file exists, so the arm read the HOST's record —
    # "record is STALE: last pass 50174s ago (bound 3600s)" — and failed. Measured here: `123 passed,
    # 1 failed`, the one failure being this arm; `origin/main`'s module behaves identically, so it is
    # base-owned, and by the time it reached the self-hosted cell runners it made `verify`
    # PERMANENTLY red for every PR: red-on-red, where a real regression in any arm behind it is
    # indistinguishable from the known one.
    empty = tempfile.mkdtemp(prefix="ha-empty-")
    keys = ("HARNESS_APPLY_STATE_DIR", "HARNESS_APPLY_STALE_SECONDS", "HARNESS_APPLY_SCHEDULE_ASSERT")
    saved = {k: os.environ.get(k) for k in keys}
    os.environ["HARNESS_APPLY_STATE_DIR"] = d
    os.environ["HARNESS_APPLY_STALE_SECONDS"] = "3600"
    path = os.path.join(d, "harness-apply.status")
    now = int(_time.time())

    def write(**kv):
        # ONE `key=value` PER LINE — the shape the pass writes and this reader parses. A single
        # space-separated line parses to ONE key (measured: every record read as "no readable epoch"),
        # so writing the wrong shape here would have pinned a reader that cannot read its artifact.
        with open(path, "w", encoding="utf-8") as fh:
            fh.write("".join("%s=%s\n" % (k, v) for k, v in kv.items()))

    def rec(**kv):
        base = dict(mode="pin", ok=1, rc=0, epoch=now, head="a" * 12, deployed="a" * 12,
                    ref="b" * 12, behind=0, ahead=0, dirty=0, pin="a" * 12, pin_tree="a" * 12,
                    preserved="none", action="none", lanes="none-signalled", fetch="ok",
                    detail="current")
        base.update(kv)
        write(**base)
        return mod.harness_apply_record()

    try:
        if os.path.exists(path):
            os.remove(path)
        # The "no schedule" arm must ALSO stay clear of the state-dir seam: that variable is itself a
        # schedule probe in the reader (`STATE_DIR` set ⇒ a scheduled box), so leaving it alone would
        # make this arm test the wrong branch and pass for the wrong reason. Pointing it at a directory
        # that provably holds no record is safe — and the seam is honoured only because
        # `_harness_apply_is_scheduled()` reads `HARNESS_APPLY_SCHEDULE_ASSERT` FIRST and returns on
        # it, before any path probe, so the override (set below) already decides the branch.
        os.environ["HARNESS_APPLY_STATE_DIR"] = empty
        os.environ["HARNESS_APPLY_SCHEDULE_ASSERT"] = "0"
        # Pin the hermeticity itself, not just its outcome: the regression this exists for is the arm
        # reading the HOST's record, and an outcome-only assertion silently passes on a fresh runner
        # (which has no such file) while failing on every box we work on.
        check(mod._harness_apply_status_path().startswith(empty),
              "HARNESS: the no-record arm reads a directory that provably holds no record (#3527)")
        detail, alarm = mod.harness_apply_record()
        check(not alarm and "no harness-apply schedule" in detail,
              "HARNESS: no record and no schedule is NOT an alarm (a box without this job)")
        os.environ["HARNESS_APPLY_STATE_DIR"] = d
        os.environ["HARNESS_APPLY_SCHEDULE_ASSERT"] = "1"
        detail, alarm = mod.harness_apply_record()
        check(alarm and "no pass record" in detail,
              "HARNESS: a SCHEDULED box with no record alarms")
        detail, alarm = rec()
        check(not alarm and "behind=0" in detail, "HARNESS: a current record is green")
        # ── #10114: the deployed-drift reading must be READ, on the TOKEN ────────────────────────
        # The pass writes the field as `<state>:<token>`, and on its red arm the state IS `drift`, so
        # the record reads `drift=drift:executes:…`. A reader that matched the token at the START of
        # the field never fired — which is exactly what happened here, and why the arm that exists to
        # stop this instrument certifying a box whose executing tree is gone was dead on arrival.
        detail, alarm = rec(rc=1, action="deployed-drift", drift="drift:executes:/gone/709dfb06eac2")
        check(alarm and "EXECUTES A HARNESS TREE IT DOES NOT HAVE" in detail,
              "HARNESS: a record whose box EXECUTES a gone tree alarms (the `<state>:<token>` shape)")
        detail, alarm = rec(rc=23, action="cannot-verify", drift="not-run:absent")
        check(alarm and "NEVER RUN" in detail,
              "HARNESS: an ABSENT checker alarms — we cannot verify what we did not run")
        # ⛔ THE SHAPE PRODUCTION ACTUALLY WRITES (review round 12, finding 3). The pre-flow refusals
        # call `write_record` BEFORE `DRIFT_STATE`/`DRIFT_TOKEN` are initialised, so they emit a BARE
        # `drift=not-run` — never `not-run:not-run`, which nothing can produce. The reader was already
        # right on the real shape; the FIXTURE was testing an impossible one, so the shape that ships
        # was uncovered.
        detail, alarm = rec(rc=23, action="unresolvable-ref", drift="not-run")
        check(alarm and "unresolvable-ref" in detail and "NEVER RUN" not in detail,
              "HARNESS: a pre-flow refusal is NOT reported as a missing checker")
        # A clean pass with drift at rest is REPORTED, not alarmed, and the field is visible either way.
        detail, alarm = rec(drift="drift:behind:709dfb06eac2")
        # ⛔ `not alarm` AND the detail, not `alarm or detail` (review round 12, finding 4): the `or`
        # form passes even if a benign at-rest reading STARTS ALARMING, which is precisely the
        # regression this arm exists to catch.
        check(not alarm and "drift=drift:behind" in detail,
              "HARNESS: a copy-at-rest reading is shown, not swallowed, and does not alarm")
        detail, alarm = rec(drift="clean:current")
        check(not alarm and "drift=clean:current" in detail,
              "HARNESS: a clean drift reading is green and visible")
        # The measured 91-commits-behind shape: the pass cannot advance (25 = behind, nothing here can
        # move it), and the NUMBER is what a human must see.
        detail, alarm = rec(rc=25, action="unmaterialisable", behind=91)
        check(alarm and "BEHIND" in detail and "91" in detail,
              "HARNESS: `behind=91` alarms on the NUMBER (the 91-commits-behind defect)")
        # ... and a record whose CODE is clean but whose READING says the box is behind still alarms:
        # the number is a fact about the checkout, the code is only a fact about the pass.
        detail, alarm = rec(rc=0, behind=91)
        check(alarm and "BEHIND" in detail and "91" in detail,
              "HARNESS: a clean exit code does NOT suppress a behind=91 reading")
        # ── #4237: the STALENESS readings, and whether the red ever reached anyone ─────────────────
        # MEASURED on a cell: `ok=0 rc=24` on every tick for six days, `deployed=` frozen at a commit
        # `origin/main` had long left, two PRs left unverdictable because the reader there was six days
        # old — and NOTHING computed "the cells are N commits behind, running code M days old".
        detail, alarm = rec(rc=24, action="farm-drift", farm_n="not-graded",
                            pin_behind=42, deployed_age_s=6 * 86400, alarm="77",
                            detail="farm: DRIFT")
        check(alarm and "42 commit(s) behind the ref" in detail and "running code 6d old" in detail,
              "HARNESS: the pinned-vs-ref DISTANCE and the AGE of deployed code are PUBLISHED (#4237)")
        check("filed as issue #77" in detail,
              "HARNESS: a red that was actually CONSUMED says which issue it was filed as")
        detail, alarm = rec(rc=24, action="farm-drift", alarm="failed:gh-issue-create",
                            detail="farm: DRIFT")
        check(alarm and "UNDELIVERED" in detail and "NOT delivered" in detail,
              "HARNESS: a red whose alarm could NOT be filed is its own finding, not a silent red")
        detail, alarm = rec(rc=24, action="farm-drift", alarm="disarmed", detail="farm: DRIFT")
        check(alarm and "DISARMED" in detail,
              "HARNESS: a DISARMED consumer is named on the red it would have delivered")
        # ⛔ PRESENT-BUT-UNMEASURABLE IS NOT "NOT RECORDED" (review P3): the pass writes
        # `pin_behind=unknown` on every pre-flow refusal, so a missing KEY and an unmeasurable VALUE are
        # different facts and the instrument must not name them the same thing.
        detail, alarm = rec(rc=23, action="unresolvable-ref", drift="not-run",
                            pin_behind="unknown", deployed_age_s="unknown")
        check("staleness=<unmeasured" in detail,
              "HARNESS: a record that RECORDED an unmeasurable staleness is not reported as 'not recorded'")
        detail, alarm = rec(rc=0, alarm="unclosed:5")
        check(not alarm and "could NOT be closed" in detail,
              "HARNESS: a green pass whose alarm close FAILED says so, and never reads as `filed`")
        # An empty key is a pre-#4237 record: NAMED, never alarmed on — alarming would red every box once
        # for a field it is about to gain, which is how an instrument teaches operators to ignore it.
        detail, alarm = rec()
        check(not alarm and "staleness=<not recorded by this pass>" in detail,
              "HARNESS: a record from before the staleness fields is NAMED, not alarmed")
        detail, alarm = rec(rc=21, action="refused-ahead", ahead=3)
        check(alarm and "refused-ahead" in detail,
              "HARNESS: an ahead refusal alarms and names the action")
        detail, alarm = rec(epoch=now - 4000)
        check(alarm and "STALE" in detail, "HARNESS: a record older than the bound alarms")
        detail, alarm = rec(epoch=now + 3600)
        check(alarm and "STALE" in detail,
              "HARNESS: a FUTURE-dated epoch is stale too, never fresh for ever")
        detail, alarm = rec(epoch="")
        check(alarm and "no readable epoch" in detail,
              "HARNESS: an unreadable epoch is an alarm, not a healthy read")
        detail, alarm = rec(fetch="failed")
        check(alarm and "NOT fresh" in detail,
              "HARNESS: a record written from a FAILED fetch alarms (the readiness gate refuses it too)")
        detail, alarm = rec()
        check(not alarm, "HARNESS: control — the same record with fetch=ok (the default fixture) is green")
        os.environ["HARNESS_APPLY_STALE_SECONDS"] = "not-a-number"
        detail, alarm = mod.harness_apply_record()
        check(alarm and "not a whole number" in detail,
              "HARNESS: an unreadable staleness seam alarms instead of crashing the scan")
    finally:
        for k, v in saved.items():
            if v is None:
                os.environ.pop(k, None)
            else:
                os.environ[k] = v
        shutil.rmtree(d, ignore_errors=True)
        shutil.rmtree(empty, ignore_errors=True)


def leg_lane_census(mod):
    """The lane census must DISAGREE LOUDLY when the frozen roster accounts for none of the
    processes actually running (measured 2026-11-03: seven `pid None / life ?` rows and
    `✅ no suspects` while 18 pi processes ran on the box).

    Two halves, because either alone is satisfiable by a cosmetic change: the predicate's own
    truth table, and `main()` end-to-end over a READABLE hook store that contains none of the
    roster — the exact state the defect rendered as a clean scan.
    """
    PREDICATE = (
        "CENSUS: pi running vs a roster with no records raises the mismatch",
        "CENSUS: the mismatch names BOTH populations — a bare 0 is the defect",
        "CENSUS: an UNREADABLE process table is NAMED, never rendered as agreement",
        # ⛔ "EMPTY TABLE" MEANS `None` IN THIS FILE, AND THIS LABEL SAID IT MEANT `0` (review
        # cycle 15, finding 1). `pi_count == 0` is a MEASURED population — a read table with no pi
        # row — while an EMPTY table is `None` (see `pi_process_count` and the PRODUCER label 100
        # lines below, which uses "empty table" for `None`). The two labels cannot both be right, and
        # this one was: silence here is the `pi_count <= 0` arm, never the empty-table case.
        "CENSUS: a MEASURED-EMPTY pi population (a read table with no pi row) raises nothing; an EMPTY table is None, rejected at the producer",
        "CENSUS: a live, attributed lane reconciles the populations",
        "CENSUS: an all-dead roster on a box with NO pi running is an idle fleet, not a stale roster",
        "CENSUS: an all-dead roster while pi RUNS is a STALE ROSTER — the roster names none of the population",
        "CENSUS: an all-dead roster over an UNREADABLE table is UNVERIFIED, never clean",
        "CENSUS: a FULLY-live roster is silent whatever the process table says",
        "CENSUS: …and silent even when that table cannot be read at all",
        "CENSUS: a live lane is silent beside a MEASURED-EMPTY population at a COMPLETE roster",
        "CENSUS: …and at an INCOMPLETE one — an empty population contradicts nothing",
    )
    # ⛔ A MISSING FUNCTION IS A RED IN THE PREDICATE BLOCK, AND THE LIMIT OF THAT IS STATED HERE
    # (review cycle 14, finding 2). The pre-fix module has no `lane_census`, and this block reports
    # that as failed checks (❌ on stdout) so the red control can key on the markers rather than on a
    # silent exit. ⛔ IT DOES NOT MAKE THE WHOLE LEG CRASHPROOF — but NOT for the reason an earlier
    # draft gave, which was false (measured 2026-11-05): the real pre-fix module has neither the
    # `lane_census` SYMBOL nor a `lane_census` CALL, so the `_drive` arms run `main()` to completion
    # and report ordinary ❌s (measured against `origin/main`'s module: 0 tracebacks, `71 passed, 44
    # failed`). Only a mutant that removes the SYMBOL while leaving `main()`'s call in place would
    # abort there, and no mutation does that. Either way it is bounded, not read as "no red": every
    # mutation in `MUTATIONS` KEEPS the symbol (the neuter mutant makes it return None), so no
    # control run is affected. The PAIR and PRODUCER blocks are guarded so they survive a `None`
    # function; the `_drive` arms deliberately are not, because there is nothing honest to fabricate
    # in its place (the checks assert BOTH presence and absence of the same markers).
    fn = getattr(mod, "lane_census", None)
    if fn is None:
        for msg in PREDICATE:
            bad(msg)
    else:
        # signature: (alive, dead, pi_count, roster_size)
        note = fn(0, 0, 9, 7)              # no verdict for any rostered lane, 9 pi running
        check(bool(note) and "MISMATCH" in note, PREDICATE[0])
        check(bool(note) and "9" in note and "7" in note, PREDICATE[1])
        # ⛔ SILENCE NEEDS A VERDICT PER LANE, NOT A RECORD PER LANE (review cycle 2, finding 1).
        # A PARTIAL census -- 1 of 7 conclusive -- must still alarm, and must say how many it has.
        # (The record-shaped case is covered end-to-end by `_drive`'s abstention arm; this is the
        # pure-predicate half, which cannot see records at all.)
        part = fn(0, 1, 18, 7)
        check(bool(part) and "MISMATCH" in part and "only 1 of the 7" in part,
              "CENSUS: a PARTIAL census alarms and names how many lanes it established")
        # ⛔ AN ABSTENTION MUST BE NAMED (review cycle 1, finding 2). Rendering an unreadable
        # process table as "no note" is indistinguishable from `pi_count == 0` and lets the
        # summary print `✅ no suspects` — the pre-fix false PASS, through the new gate's input.
        abst = fn(0, 0, None, 7)
        check(bool(abst) and "UNRECONCILED" in abst, PREDICATE[2])
        check(fn(0, 0, 0, 7) is None, PREDICATE[3])
        check(fn(2, 7, 9, 7) is None, PREDICATE[4])
        # ⛔ THE ARM THAT KEEPS A HEALTHY BOX QUIET WAS PINNED BY NOTHING (review cycle 10,
        # finding 1). `alive >= roster_size` is the branch that lets a FULLY-live roster stay
        # silent, and the only `alive > 0` call above is `fn(2, 7, 9, 7)` — which is silent through
        # the LOWER `established >= roster_size` arm, not this one. Measured: deleting the top arm
        # (`if alive >= roster_size:` -> `if False:`) left `101 passed` — the whole suite green.
        # Its one behavioural effect is the SECOND case below, `PREDICATE[9]`: a fully-live roster
        # over an UNREADABLE table is silent (the roster IS the box) where a partly-live one is
        # UNVERIFIED. ⛔ NOT THE FIRST (review cycle 24): `fn(7, 0, 18, 7)` is a READABLE table, so it
        # is silent through the LOWER `established >= roster_size` arm too and stays green when the
        # top arm is deleted — measured, the `if False:` mutant reds `PREDICATE[9]` and the
        # `_drive` `rc_liveu` arm, never this one. Citing the insensitive check as the pin is how a
        # reader concludes a live pin is bogus.
        check(fn(7, 0, 18, 7) is None, PREDICATE[8])
        check(fn(7, 0, None, 7) is None, PREDICATE[9])
        # ⛔ THESE TWO SHAPES WERE SILENT AND PINNED BY NOTHING (review cycle 16, finding 1), and their
        # silence rested on a comment claiming "nothing is running" while a lane was provably live.
        # The verdict is deliberate — `alive` is an identity read of the RECORDED incarnation (pid +
        # start, no requirement that it be the `pi` binary) while `pi_count` counts only argv0
        # basename `pi` — so the two reads are different predicates over different things.
        # ⛔ WHAT THESE PINS DO NOT BUY (review cycle 17, finding 1): they pin the VERDICT for these
        # shapes, NOT the order of the two arms. Both arms `return None`, so the order is unobservable
        # through any input; an earlier revision of this comment claimed otherwise and was wrong —
        # these checks pass against the pre-reorder module too, measurably.
        check(fn(2, 5, 0, 7) is None, PREDICATE[10])
        check(fn(2, 1, 0, 7) is None, PREDICATE[11])
        # ⛔ "A CONCLUSIVE VERDICT" IS NOT "THE ROSTER ACCOUNTS FOR THE BOX" (review cycle 7,
        # finding 1). This check used to read `check(fn(0, 7, 1, 7) is None, "an ACCURATE roster
        # whose lanes have all exited raises nothing")` — and that LABEL WAS FALSE: with
        # `pi_count=1` a pi process IS running that the roster does not name, so the roster is not
        # accurate at all. It was the assertion that certified the bypass as correct. Split into
        # the two states it had conflated: the genuinely idle box (pi measured 0) is silent, and
        # the stale roster (every lane DEAD while pi runs) ALARMS — reproduced end-to-end at
        # 17 live pi processes, seven `PID DEAD` rows, no census line, `✅ no suspects`.
        check(fn(0, 7, 0, 7) is None, PREDICATE[5])
        stale = fn(0, 7, 18, 7)
        check(bool(stale) and "STALE ROSTER" in stale, PREDICATE[6])
        # ... and the alarm is the POPULATION's, not the dead count's: six dead + one abstention
        # while pi runs is a mismatch too, so "some lane is dead" can never be the silent trigger.
        check(bool(fn(0, 6, 18, 7)) and "MISMATCH" in fn(0, 6, 18, 7),
              "CENSUS: a mostly-dead roster while pi runs still alarms")
        # ... while a MEASURED-EMPTY table means nothing is running, so the resolved roster misleads
        # nobody.
        check(fn(0, 7, 0, 7) is None,
              "CENSUS: an all-dead roster with a MEASURED-EMPTY table is a resolved idle fleet")
        # ⛔ AN UNREADABLE TABLE IS NOT A MEASURED ZERO, NOT EVEN HERE (review cycle 8, finding 1).
        # This check used to assert `fn(0, 7, None, 7) is None` — and that PINNED A FAIL-OPEN: on a
        # host whose `ps` degrades, an all-dead roster printed `✅ no suspects` with no census line,
        # while the same box with a working `ps` printed STALE ROSTER. The read FAILING flipped
        # ALARM into CLEAN. `None` means an idle fleet and a stale roster are indistinguishable,
        # which is a state to NAME (R2: "no clean claim"), never one to call clean.
        unverified = fn(0, 7, None, 7)
        check(bool(unverified) and "UNVERIFIED" in unverified, PREDICATE[7])
        # ⛔ AND THE DIAGNOSIS MUST NOT CONTRADICT THE ROWS IT SITS BENEATH (review cycle 9,
        # finding 1). Gateing that arm on `established >= roster_size` alone made it fire with SOME
        # lanes ALIVE, printing "all 7 rostered lanes are DEAD/absent … an idle fleet and a stale
        # roster are indistinguishable" under a `life running` row — two causes the state excludes.
        mixed = fn(1, 6, None, 7)
        check(bool(mixed) and "UNVERIFIED" in mixed and "1 of the 7 rostered lanes is alive" in mixed,
              "CENSUS: a PARTLY-live roster over an UNREADABLE table names the live lane")
        check(bool(mixed) and "all 7 rostered lanes are DEAD" not in mixed
              and "idle fleet" not in mixed,
              "CENSUS: …and does not claim an all-dead box or an idle fleet it can see is false")

    # ⛔ THE PRODUCER'S OWN CONTRACT — `pi_process_count()` — was stubbed by this leg and pinned
    # by nothing, the same producer-contract gap this lane closed for `beta-progress.gh()`: a
    # failed `ps` collapsing into `0` would satisfy every check above while re-creating the
    # "unknown is zero" defect at the source. Pinned here against a fake `subprocess`.
    class _R:
        def __init__(self, rc, out):
            self.returncode = rc
            self.stdout = out
            self.stderr = ""

    PRODUCER = (
        "CENSUS: a FAILED `ps` read abstains — unknown is never a manufactured 0",
        "CENSUS: an empty `ps` table is UNREADABLE (None), never a measured 0",
        "CENSUS: argv0 basename matches exactly `pi` — a `pi-*` helper is not a lane",
        "CENSUS: a header-only `ps` table is UNREADABLE (None), never a measured 0",
        "CENSUS: a `ps` that could not be SPAWNED abstains — the spawn arm never renders as 0",
    )
    counter = getattr(mod, "pi_process_count", None)
    saved_run = mod.subprocess.run
    try:
        if counter is None:
            for msg in PRODUCER:
                bad(msg)
        else:
            for rc in (1, 2):                       # unreadable table
                mod.subprocess.run = lambda *a, **k: _R(rc, "1 pi\n")
                check(counter() is None, PRODUCER[0])
            # ⛔ THE SPAWN ARM WAS UNPINNED (review cycle 18, finding 1). Every case above hands a
            # COMPLETED command back, so nothing reached `except Exception: return None` -- the arm
            # that fires when `ps` is missing, unelevatable, or killed by the `timeout=20`. Measured:
            # mutating that arm to the fail-open `return 0` left the suite green apart from the
            # ambient HARNESS failure, while a box with no `ps` then read `pi_count == 0` ->
            # `lane_census(0,0,0,7) is None` -> `✅ no suspects`, exit 0: the original defect, reached
            # through the producer. (Same convention this lane pins one file over for `gh()`: a
            # binary that could not be spawned is UNKNOWN, never an empty list.)
            def _cannot_spawn(*a, **k):
                raise OSError("ps is not on PATH")
            mod.subprocess.run = _cannot_spawn
            check(counter() is None, PRODUCER[4])
            # ⛔ AN EMPTY rc-0 TABLE IS UNREADABLE, NOT 0 (review cycle 3, finding 3, and the
            # contract scripts/lib/pid-identity.sh pins as `pid_table_nonempty`: "a read that
            # 'succeeds' but prints no table is not 'no such process' ... an empty table is an
            # UNREADABLE read, never absence" (#1178 C3)). `0` here would take the census's
            # silent arm on exactly the hosts where `ps` degraded.
            mod.subprocess.run = lambda *a, **k: _R(0, "")
            check(counter() is None, PRODUCER[1])
            # ⛔ A HEADER-ONLY TABLE IS THE SAME FAIL-OPEN ONE FORMAT TOKEN AWAY (review cycle 10,
            # finding 2). `ps -Ao pid=,command=` suppresses the header, but a `ps` that does not
            # honour the trailing `=` prints one. The rows guard counted it (two fields), found no
            # pi row, and returned a MEASURED 0 — `lane_census(0,0,0,7)` is None, so `main()`
            # printed `✅ no suspects` and exited 0. Measured before the fix: 0, not None.
            mod.subprocess.run = lambda *a, **k: _R(0, "    PID COMMAND\n")
            check(counter() is None, PRODUCER[3])
            # ... while a table that IS present and holds no pi row is a real, measured zero.
            mod.subprocess.run = lambda *a, **k: _R(0, "  1 bash\n  2 sshd\n")
            check(counter() == 0,
                  "CENSUS: a present table with no pi row is a real 0 (not an abstention)")
            # ⛔ THE `pi-*` ROW (review cycle 1, finding 4). The matcher was a prefix test, so a
            # reaper named `pi-cache-reap` counted as a lane-bearing pi and could fabricate a
            # MISMATCH on a box whose roster is current. Exact basename only.
            mod.subprocess.run = lambda *a, **k: _R(
                0, "  123 pi --flag x\n  124 /usr/bin/pi\n  125 pidb\n"
                   "  126 pi-cache-reap\n  127 /usr/local/bin/pi-task-session-prune.sh\n")
            check(counter() == 2, PRODUCER[2])
    finally:
        mod.subprocess.run = saved_run

    # ── the note -> exit-line pairing, pinned as a PREDICATE (cycles 7, 8, 9 each found a word
    # or a tail that described a state its note did not) ───────────────────────────────────────────
    pair = getattr(mod, "census_exit_verdict", None)
    PAIR = (
        "EXITLINE: a STALE ROSTER note says no rostered lane is a running pi process",
        "EXITLINE: an UNVERIFIED note over a PARTLY-live roster says the population cannot be reconciled",
        "EXITLINE: …and an UNVERIFIED note over an all-dead roster keeps the idle-fleet wording",
        "EXITLINE: a partial MISMATCH reads INCOMPLETE — rows without a verdict are not a verdict",
        "EXITLINE: an UNRECONCILED note also reads INCOMPLETE, never the UNVERIFIED tails",
    )
    if pair is None:
        for msg in PAIR:
            bad(msg)
    else:
        w, t = pair("LANE CENSUS STALE ROSTER: x", 0, 7, 7)
        check(w == "STALE ROSTER" and "running pi process" in t, PAIR[0])
        # ⛔ THE FOURTH PAIRING WAS PINNED BY NOTHING (review cycle 18, finding 3), though the
        # function's docstring says the pure-function split exists so "the pairing is PINNED
        # directly". UNRECONCILED reached INCOMPLETE only through the function's DEFAULT return, and
        # the one end-to-end arm that sees it greps the NOTE, not the exit word — so widening the
        # UNVERIFIED branch to swallow UNRECONCILED left 0 non-ambient reds. That mutant is not
        # cosmetic: an unreadable table over a 0-6 lane roster would print "an idle fleet and a
        # stale roster are indistinguishable", a claim the UNRECONCILED note itself excludes.
        w, t = pair("LANE CENSUS UNRECONCILED: x", 0, 0, 7)
        check(w == "INCOMPLETE" and "rows without a verdict" in t, PAIR[4])
        # ⛔ THESE TWO USE REAL NOTES, NOT THE SYNTHETIC `"LANE CENSUS UNVERIFIED: x"` (review cycle
        # 13, finding 2). The synthetic placeholder carries NO shape, so the only thing that used to
        # separate the two tails was the `attributed` count — the very correlation the function's
        # docstring forbids. With the tail derived from the note, a shapeless note cannot exercise
        # the mixed arm at all, and passing it here would only re-encode the old coupling.
        # ⛔ …AND THEY MUST NOT DEPEND ON `lane_census` SUCCEEDING (review cycle 13). Building the
        # notes with `fn()` alone made this block CRASH under the red control's "neuter" mutant
        # (which makes `lane_census` return None), aborting the leg BEFORE the three paired `_drive`
        # checks and silently dropping them from the control's verdict. The literal fallbacks carry
        # the same SHAPES the real notes do; that the real notes exist at all is already pinned,
        # so a fallback here cannot mask a missing note. ⛔ CITE THE RIGHT PINS (review cycle 18,
        # finding 2): `PREDICATE[2]` pins the UNRECONCILED shape `fn(0,0,None,7)` and `PREDICATE[7]`
        # pins the ALL-DEAD note — neither is the MIXED shape `fn(1,6,None,7)` behind `mixed_note`
        # below. What pins that one is the "PARTLY-live roster over an UNREADABLE table" pair above
        # (which goes red under every mutant that silences the mixed arm), and PREDICATE[7] pins the
        # all-dead fallback's counterpart.
        mixed_note = ((fn(1, 6, None, 7) if fn else None) or
                      "LANE CENSUS UNVERIFIED: 1 of the 7 rostered lanes is alive and 6 are "
                      "DEAD/absent, but the process table could not be read — x")
        all_dead_note = ((fn(0, 7, None, 7) if fn else None) or
                         "LANE CENSUS UNVERIFIED: all 7 rostered lanes are DEAD/absent and the "
                         "process table could not be read — an idle fleet and a stale roster are "
                         "indistinguishable here, so this is NOT a clean result")
        w, t = pair(mixed_note, 1, 7, 7)
        check(w == "UNVERIFIED" and "cannot be reconciled" in t and "idle fleet" not in t, PAIR[1])
        w, t = pair(all_dead_note, 0, 7, 7)
        check(w == "UNVERIFIED" and "idle fleet" in t, PAIR[2])
        # ⛔ THE TAIL FOLLOWS THE NOTE, NOT THE COUNT (review cycle 13, finding 2). Feeding the REAL
        # all-dead note with a NON-ZERO `attributed` used to switch the tail to "the population
        # cannot be reconciled" — a statement that note explicitly excludes (it says all lanes are
        # DEAD/absent). `main()` passes consistent arguments today, so this was latent; the check
        # pins the rule the function's docstring states.
        w, t = pair(all_dead_note, 3, 7, 7)
        check(w == "UNVERIFIED" and "idle fleet" in t and "cannot be reconciled" not in t,
              "EXITLINE: an all-dead note keeps its idle-fleet wording even with a non-zero count")
        # ... and the converse: the partly-live note keeps the reconciliation wording at count 0.
        w, t = pair(mixed_note, 0, 7, 7)
        check(w == "UNVERIFIED" and "cannot be reconciled" in t and "idle fleet" not in t,
              "EXITLINE: a partly-live note keeps the reconciliation wording at count 0")
        w, t = pair("LANE CENSUS MISMATCH: x", 0, 1, 7)
        check(w == "INCOMPLETE" and "rows without a verdict" in t, PAIR[3])

    # ── main() end-to-end over a read-only store holding none of the roster ──
    def _drive(pi_stub, records=None, holder=False, corrupt_store=False, observed=None):
        """Run `main()` over a hook store.

        `records` defaults to two NON-rostered sessions (the stale-roster shape). Pass a list to
        model other store shapes -- notably a roster record whose identity read ABSTAINS.

        That is the exact state the original defect rendered as a clean scan, and it keeps the
        "unreadable store" fail-closed path from masking this one. Returns (exit_code, stdout).
        `corrupt_store=True` writes a store that cannot be parsed, which models the PARSE-failure
        route to `hook_ok is False` -- the shape the census's store-read guard depends on. It is NOT
        the only route: `load_hook` also reports `hook_ok is False` on SHAPE DRIFT, which is a store
        where `walk_records` COLLECTED at least one record and none of the collected records carries a
        non-empty `sessionId`/`session_id` (the test is truthiness). The predicate is over COLLECTED
        records only: `walk_records` collects a dict only when it carries `sessionId`, `pid`,
        `agentLifecycle` or `cwd`, so a record whose ONLY key is `session_id` is never collected, and
        `records=[{"pid": 1}, {"session_id": "x"}]` still drifts. `records=[...]` models the shape,
        and this arm does not exercise it (review cycles 8-10). Every patched
        global is restored, and a name the pre-fix module never had is deleted rather than left
        behind, so later legs see the module they expect.
        """
        _MISSING = object()
        keys = ("HOOK", "STATE", "TASK", "SESS", "pi_process_count",
                "reaper_section", "harness_apply_section", "lane_container_reap_section",
                "_observed")
        saved = {k: getattr(mod, k, _MISSING) for k in keys}
        tmp = tempfile.mkdtemp(prefix="fleet-health-census-")
        old = sys.stdout
        buf = io.StringIO()
        rc = None
        try:
            hook = os.path.join(tmp, "hook.json")
            if corrupt_store:
                # ⛔ A STORE THE LEG CANNOT READ, so `hook_ok` is False (review cycle 18, finding 2).
                # Without this shape the "NO CENSUS VERDICT WITHOUT A STORE READ" guard was pinned
                # by NOTHING: removing it stayed at `114 passed` while `main()` printed the exact
                # wrong diagnosis the guard exists to prevent — a census MISMATCH blaming the ROSTER
                # beside "hook store unreadable" — sending an operator to edit the roster when the
                # STORE READ was the fault.
                with open(hook, "w", encoding="utf-8") as fh:
                    fh.write('{"sessions":{')
            if records is None and not corrupt_store:
                records = [
                    {"sessionId": "aaaaaaaa-0000-0000-0000-00000000beef",
                     "agentLifecycle": "idle"},
                    {"sessionId": "bbbbbbbb-0000-0000-0000-00000000beef",
                     "agentLifecycle": "idle"},
                ]
            if not corrupt_store:
                with open(hook, "w", encoding="utf-8") as fh:
                    json.dump({"sessions": records}, fh)
            mod.HOOK = hook
            mod.STATE = os.path.join(tmp, "prev.json")
            mod.TASK = os.path.join(tmp, "task-sessions")
            mod.SESS = os.path.join(tmp, "sessions")   # keep the transcript glob off the real tree
            os.makedirs(mod.TASK)
            os.makedirs(mod.SESS)
            mod.pi_process_count = pi_stub
            mod.reaper_section = lambda: []           # keep the leg off the scheduler panels
            mod.harness_apply_section = lambda: []
            # ⛔ AND OFF THE LIVE DOCKER DAEMON (#3372). `lane_container_reap_section()` runs
            # `docker ps -a` / `git worktree list` against THIS host, so leaving it unwired made every
            # census arm's exit code depend on whether the runner happened to hold over-age
            # `fdb-lane-*` containers — the same ambient-input defect `run_section` names for
            # `_tortoise_repo_resolved`. Stubbed here, it is exercised hermetically by
            # `leg_lane_container_reap`.
            mod.lane_container_reap_section = lambda: []
            # ⛔ A FULLY-LIVE ROSTER NEEDS A HOLDER THE REAL PROBE CAN PRODUCE, and on a test box
            # it cannot: the roster's session ids do not belong to this kernel. Stubbing the ONE
            # identity function (never the census) is what makes the healthy-box arm drivable
            # without pretending the census made a second liveness decision.
            if holder:
                mod._observed = lambda pid, start: mod.HOLDER_OBSERVED
            elif observed is not None:
                # Stub the ONE identity function (never the census), exactly as the holder arm
                # does — a roster that ABSTAINS on every lane cannot be produced on a test box
                # from real pids either.
                mod._observed = lambda pid, start: observed
            sys.stdout = buf
            rc = mod.main()
        finally:
            sys.stdout = old
            out = buf.getvalue()
            shutil.rmtree(tmp, ignore_errors=True)
            for k, v in saved.items():
                if v is _MISSING:
                    try:
                        delattr(mod, k)
                    except AttributeError:
                        pass
                else:
                    setattr(mod, k, v)
        return rc, out

    rc, out = _drive(lambda: 9)          # the population the roster cannot account for
    check("LANE CENSUS MISMATCH" in out,
          "CENSUS: main() prints the mismatch over a readable store holding none of the roster")
    check("no suspects" not in out,
          # ⛔ SCOPED TO THE POPULATION (review cycle 15, finding 1). Unscoped, this label claimed a
          # global invariant that `main()` deliberately does NOT hold: over an INCONCLUSIVE roster
          # with a MEASURED-EMPTY pi population it prints `✅ no suspects` and exits 0 on purpose —
          # a measured-empty population contradicts nothing, so a roster that names nobody cannot
          # mislead. That arm is pinned end-to-end just below; the claim that holds in THIS arm is
          # the one with a population.
          "CENSUS: main() never prints a clean scan over 0 measured lanes while pi processes run")
    # ⛔ BOTH ARE CHECKED, AND BOTH DISCRIMINATE (review cycle 5, finding 1). An earlier comment
    # here claimed the exit code could not fail because this box carries a scheduled-maintainer
    # alarm — false INSIDE these arms: `_drive` stubs `reaper_section` and `harness_apply_section`
    # to `[]`, so `main()` reaches `return 1` ONLY through the census. Measured on the shipped
    # mutation, the exit check goes red. The marker is still checked separately because it names
    # the STATE, and a scheduler reading an exit code could not tell a census failure from a
    # maintainer alarm on a real box that has one.
    check("lane census INCOMPLETE" in out,
          "CENSUS: main() marks the scan INCOMPLETE so a scheduler sees it")
    check(rc == 1,
          "CENSUS: main() exits non-zero — a census that prints rows and exits 0 is the false PASS")

    # ⛔ THE ABSTENTION ARM (review cycle 1, finding 2): an unreadable process table must be
    # NAMED. Before this check the state returned no note at all, so `main()` printed
    # `✅ no suspects` and exited 0 — the pre-fix false PASS, reachable through the new gate's
    # own input, on any host where `ps` is absent, denied or slow.
    rc_abs, out_abs = _drive(lambda: None)
    check("LANE CENSUS UNRECONCILED" in out_abs,
          "CENSUS: main() NAMES an unreadable process table instead of reporting clean")
    check("no suspects" not in out_abs,
          "CENSUS: an unreadable process table is never rendered as a clean scan")
    check(rc_abs == 1,
          "CENSUS: an unreconcilable census exits non-zero, so a scheduler can see it")

    # ⛔ THE DELIBERATE `pi_count <= 0` ARM, PINNED END-TO-END (review cycle 15, finding 1). An
    # INCONCLUSIVE roster over a MEASURED-EMPTY population is silent on purpose: the population
    # CONTRADICTS nothing, so a roster that names nobody cannot mislead anybody. ⛔ NOT "nothing is
    # running" (review cycle 18, finding 1): `alive` may be non-zero here — `lane_census(2, 1, 0, 7)`
    # is silent too — because `alive` fences the RECORDED pid+start and does not require that
    # process to be the `pi` binary, while `pi_count` counts only argv0 basename exactly `pi`.
    # Stating that only in a PREDICATE label left it as an un-pinned claim about `main()`; this
    # drives the real entry point over the same readable store and asserts the CLEAN result is the
    # intended one rather than an accident.
    rc0, out0 = _drive(lambda: 0)
    check("LANE CENSUS" not in out0 and not rc0,
          "CENSUS: a MEASURED-EMPTY pi population is silent, whatever the roster")
    check("no suspects" in out0,
          "CENSUS: …and a clean scan there is the DELIBERATE arm, not a missed alarm")

    # ⛔ "NO CENSUS VERDICT WITHOUT A STORE READ" WAS PINNED BY NOTHING (review cycle 18,
    # finding 2). `main()` guards the census with `if hook_ok else None` so a FAILED STORE READ is
    # never reported as a roster problem; removing that guard stayed at `114 passed`, while `main()`
    # printed the exact wrong diagnosis it exists to prevent:
    #   "LANE CENSUS MISMATCH: 19 pi process(es) running but only 0 of the 7 … the roster is stale on
    #    this box …" beside "hook store unreadable or shape-drifted — scan INCOMPLETE"
    # — i.e. pointing an operator at editing the ROSTER when the STORE READ was the fault. This arm
    # supplies the shape: a store the leg cannot parse, with a population that WOULD alarm.
    rc_ns, out_ns = _drive(lambda: 19, corrupt_store=True)
    check("LANE CENSUS" not in out_ns,
          "CENSUS: an UNREADABLE store silences the census — it may not blame the roster for a failed store read")
    check("INCOMPLETE" in out_ns and rc_ns == 1,
          "CENSUS: …the store failure is still reported, by its OWN path and with its own exit")

    # ── end-to-end: an ALL-DEAD roster must not read as a clean scan ────────────────
    # ⛔ THE PREDICATE ARMS ABOVE WERE ALL GREEN THROUGH BOTH OF CYCLES 7 AND 8's P1s, because the
    # bypass was reachable only through `main()`: seven `PID DEAD` rows, no census line,
    # `✅ no suspects`. Pinned end-to-end for BOTH populations, because the population is exactly
    # what the verdict turns on and the read failing is what flipped ALARM into CLEAN.
    DEAD_PID = 99999999          # beyond any plausible pid_max; the probe must read it ABSENT
    check(mod._observed(DEAD_PID, 1000000000) == "absent",
          "CENSUS: PRECONDITION: the all-dead fixture's pid reads ABSENT through the real probe")
    dead_recs = [{"sessionId": sid, "pid": DEAD_PID, "pidStartSeconds": 1000000000,
                  "agentLifecycle": "idle"} for _, sid in mod.LANES]
    rc_stale, out_stale = _drive(lambda: 18, records=dead_recs)
    check("LANE CENSUS STALE ROSTER" in out_stale,
          "CENSUS: main() names a STALE ROSTER when every lane is DEAD while pi runs")
    check("no suspects" not in out_stale,
          "CENSUS: an all-dead roster never prints a clean scan while pi runs")
    check(rc_stale == 1, "CENSUS: the stale-roster scan exits non-zero")
    # ⛔ THE EXIT LINE ITSELF WAS PINNED ONLY AT THE PURE-FUNCTION LEVEL (review cycle 25). PAIR[0..4]
    # pin `census_exit_verdict` in isolation, and the arms around this one pin the NOTE plus the exit
    # CODE — so a `main()` that ignored the note and printed a constant `("INCOMPLETE", "rows without
    # a verdict are not a verdict")`, or computed `established = 0`, kept the whole suite green while
    # reproducing BOTH defects this lane claims to fix: "INCOMPLETE" under a 7-of-7 roster (cycle 7
    # finding 1) and "0 … conclusive" for every note (cycle 3 finding 2). The line below asserts all
    # three derived values at once — the WORD the note selects, the CONCLUSIVE COUNT it was told, and
    # the TAIL — so neither can be re-introduced silently.
    check("lane census STALE ROSTER (7 of 7 rostered lanes conclusive, 0 attributed alive"
          in out_stale,
          "CENSUS: the exit line carries the note's OWN word, count and tail — a complete roster "
          "is not INCOMPLETE, and the count is not a constant")
    rc_unv, out_unv = _drive(lambda: None, records=dead_recs)
    check("LANE CENSUS UNVERIFIED" in out_unv,
          "CENSUS: …and an UNREADABLE table makes the same roster UNVERIFIED, never clean")
    check("no suspects" not in out_unv,
          "CENSUS: an unreadable table never turns an all-dead roster into a clean scan")
    check(rc_unv == 1, "CENSUS: the unverified scan exits non-zero")
    check("lane census UNVERIFIED (7 of 7 rostered lanes conclusive, 0 attributed alive"
          in out_unv,
          "CENSUS: …and the UNVERIFIED exit line carries its own word, count and tail")

    # ⛔ THE CYCLE-2 DEFECT ITSELF (review cycle 3, finding 1): a rostered lane whose record is
    # PRESENT but whose identity read ABSTAINS (a live pid and no `pidStartSeconds` -> the row
    # prints `PID ? (unreadable)`) must not silence the census. Before cycle 2 that one record was
    # enough to drop the alarm while 18 pi processes ran. This is the arm that PINS it: the
    # predicate cannot see records, and the `_drive` arms above carry no rostered session at all.
    roster_sid = mod.LANES[0][1]
    rc_abs2, out_abs2 = _drive(
        lambda: 18,
        records=[{"sessionId": roster_sid, "pid": os.getpid(), "agentLifecycle": "running"}])
    check("LANE CENSUS MISMATCH" in out_abs2,
          "CENSUS: a PRESENT-but-ABSTAINING roster record does not silence the census")
    check("no suspects" not in out_abs2,
          "CENSUS: an abstaining roster record is never rendered as a clean scan")
    check(rc_abs2 == 1,
          "CENSUS: the abstaining-record arm exits non-zero")

    # ⛔ A FULLY-ABSTAINING ROSTER WAS UNPINNED (review cycle 18, finding 2). The only abstaining
    # fixture above carries ONE record out of seven, so `established` could never reach
    # `roster_size` from abstentions and the census's silence arms were unreachable from this
    # direction. Two mutants on `main()`'s counters survived the whole suite:
    #   A) `observed == HOLDER_OBSERVED` -> also true for `unreadable`/`off-fence`: an
    #      all-abstaining roster under 18 live pi processes returns None -> `✅ no suspects`,
    #      exit 0 — the ORIGINAL defect, through the counter the census reads.
    #   B) `observed in DEAD_OBSERVED` -> also true for the abstentions: the same roster reports
    #      "all 7 rostered lanes are DEAD/absent", counting a read that DID NOT HAPPEN as an
    #      established death — the collapse `_observed`'s own docstring forbids.
    # Both must turn THIS arm red, so it asserts the population mismatch, not merely "not clean".
    abst_all = [{"sessionId": sid, "pid": os.getpid(), "agentLifecycle": "running"}
                for _, sid in mod.LANES]
    rc_abs3, out_abs3 = _drive(lambda: 18, records=abst_all, observed="unreadable")
    check("LANE CENSUS MISMATCH" in out_abs3 and "STALE ROSTER" not in out_abs3,
          "CENSUS: a FULLY-abstaining roster alarms as a MISMATCH — never STALE, never silent")
    check("no suspects" not in out_abs3,
          "CENSUS: seven abstaining roster rows over a live population are not a clean scan")
    check(rc_abs3 == 1,
          "CENSUS: the fully-abstaining roster exits non-zero")

    # ── end-to-end: a FULLY-LIVE roster must stay SILENT ───────────────────────────────
    # ⛔ THE HEALTHY-BOX ARM WAS PINNED BY NOTHING (review cycle 10, finding 1). Every `_drive` arm
    # above carries a roster the box cannot account for, so nothing asserted the other direction:
    # that a roster whose every lane IS a live bound incarnation prints no census line and exits 0.
    # Measured: deleting `attributed += 1` from `main()` — the ONLY producer of the count — left
    # `101 passed`, i.e. the whole suite green. Under that mutant every healthy, fully-live box
    # reads MISMATCH and exits 1 forever: the un-clearable false alarm this instrument exists to
    # cure, indistinguishable from a real one to any scheduler reading the exit code.
    live_recs = [{"sessionId": sid, "pid": DEAD_PID, "pidStartSeconds": 1000000000,
                  "agentLifecycle": "running"} for _, sid in mod.LANES]
    rc_live, out_live = _drive(lambda: 18, records=live_recs, holder=True)
    check("LANE CENSUS" not in out_live,
          "CENSUS: main() is SILENT over a fully-live roster — the healthy-box arm")
    check("no suspects" in out_live,
          "CENSUS: a fully-live roster still reports a clean scan (the census must not cry wolf)")
    # `main()` returns None on a clean run (and `sys.exit(None)` is exit 0), so a clean arm asserts
    # falsiness — `rc == 0` would red the healthy case for a reason that is not the census's.
    check(not rc_live,
          "CENSUS: a fully-live roster exits 0 — a permanent false alarm is a false instrument too")
    # ... and the same roster stays silent over an UNREADABLE table: the roster IS the box, so a
    # failed `ps` cannot make it UNVERIFIED. This is the ONLY case the dedicated top arm decides
    # (`alive >= roster_size`), because every other fully-live shape is caught below it.
    rc_liveu, out_liveu = _drive(lambda: None, records=live_recs, holder=True)
    check("LANE CENSUS" not in out_liveu and not rc_liveu,
          "CENSUS: a fully-live roster is silent even when the process table cannot be read")


# ── #3372: the per-lane test-DB container reaper ──────────────────────────────────────────────
# The section carries TWO signals, and this leg drives BOTH: the pass record + launchd row (what the
# job says about itself) and an independent live over-age `fdb-lane-*` probe (what the box actually
# holds). Neither alone is the instrument: a plist can sit unloaded on disk while looking installed,
# and the pre-fix reaper exited 0 over 51 leaked containers.
LC_LABEL = "com.eldato.lane-container-reap"


class _FakeContainerProbes:
    """Stand-in for the module's `subprocess` name: docker / launchctl / git, nothing real.

    ⛔ A LEG THAT SHELLED OUT WOULD BE ASSERTING ABOUT THE RUNNER, NOT THE READER. A CI box has no
    Docker daemon (every arm would take the not-applicable path); a dev Mac has one (the arms would
    read whatever containers that laptop happens to hold). Every arm below drives the module's own
    dispatch instead.
    """

    TimeoutExpired = subprocess.TimeoutExpired
    CompletedProcess = subprocess.CompletedProcess

    def __init__(self, ps_rc=0, containers=(), created=None, inspect_rc=0,
                 worktree_paths=("/fake/tortoise",), worktrees_rc=0, launch_table="", launch_rc=0,
                 proc_ps_rows=None, proc_ps_rc=0, labels=None):
        self.ps_rc = ps_rc
        self.containers = list(containers)
        self.created = dict(created or {})
        self.inspect_rc = inspect_rc
        # ⛔ `proc_ps_rows` IS THE **PROCESS** TABLE, AND `ps_rc` IS THE **DOCKER** ONE — two different
        # reads that the same leg drives. Conflating them (one `ps_rc` for both) would make the `ci`
        # causality arms assert about the wrong probe: the docker listing and the process census fail
        # independently, and each has its own abstention.
        self.proc_ps_rows = proc_ps_rows
        self.proc_ps_rc = proc_ps_rc
        # `labels` maps a container name to the CI label it carries (None = unlabelled).
        self.labels = dict(labels or {})
        # ⛔ A BLANK `git worktree list` IS A FAILED READ in the module (the real command always
        # prints at least the main worktree), so the fixture's default carries one — the shape a real
        # repo answers with — and the fail-closed arm asks for `worktrees_rc=1` explicitly.
        self.worktree_paths = list(worktree_paths)
        self.worktrees_rc = worktrees_rc
        self.launch_table = launch_table
        self.launch_rc = launch_rc
        self.calls = []

    def run(self, argv, capture_output=True, text=True, timeout=None):
        self.calls.append([str(a) for a in argv])
        prog = os.path.basename(str(argv[0]))
        if prog == "launchctl":
            return self.CompletedProcess(argv, self.launch_rc, stdout=self.launch_table, stderr="")
        # ⛔ THE PROCESS `ps` DISPATCH COMES FIRST: `docker ps` is argv[1] == "ps" on the DOCKER
        # binary, while the process census runs `ps -axo ...` as argv[0]. Checking the docker shape
        # first would answer the process read with a container table.
        if prog == "ps":
            if self.proc_ps_rc != 0:
                return self.CompletedProcess(argv, self.proc_ps_rc, stdout="", stderr="denied")
            return self.CompletedProcess(argv, 0, stdout=self.proc_ps_rows or "", stderr="")
        if prog == "git":
            if self.worktrees_rc != 0:
                return self.CompletedProcess(argv, self.worktrees_rc, stdout="", stderr="fatal")
            out = "".join("worktree %s\nHEAD %s\n\n" % (p, "0" * 40) for p in self.worktree_paths)
            return self.CompletedProcess(argv, 0, stdout=out, stderr="")
        if len(argv) > 1 and argv[1] == "ps":
            # The four-column shape the module asks for, so a label-carrying container is expressible
            # and an UNLABELLED one still answers two empty columns (a real `{{.Label}}` does).
            out = "".join("%s\texited\t%s\t%s\n" % (
                c,
                "tortoise-ci-falkordb" if self.labels.get(c) == "falkordb" else "",
                "tortoise-ci-postgres" if self.labels.get(c) == "postgres" else "",
            ) for c in self.containers)
            return self.CompletedProcess(argv, self.ps_rc, stdout=out if self.ps_rc == 0 else "", stderr="")
        if len(argv) > 1 and argv[1] == "inspect":
            names = [a for a in argv[2:] if "{{" not in a]
            out = "".join("/%s\t%s\n" % (n, self.created.get(n, "")) for n in names)
            return self.CompletedProcess(argv, self.inspect_rc,
                                         stdout=out if self.inspect_rc == 0 else "", stderr="")
        return self.CompletedProcess(argv, 127, stdout="", stderr="unexpected probe")


def leg_lane_container_reap(mod):
    """#3372 — the two signals, and the fail-closed arms between them.

    (a) healthy pass record + 0 orphaned over-age containers — including an OVER-AGE container that
        belongs to a LIVE worktree (excluded through the reaper's own `sha1(path)[:10]` slug) and
        containers carrying 2/5/9-digit Go `RFC3339Nano` fractions (`.12Z`/`.12345Z`/`.123456789Z`),
        which raise `ValueError` on CPython < 3.11 — the stock macOS python3 — unless the fraction is
        stripped before `fromisoformat`;
    (b) an orphaned over-age container ALARMS even when the record looks perfectly ok;
    (c) unreadable docker / unreadable git worktree list → fail-closed alarm, never a 0;
    (d) no docker → `not applicable`, no alarm;
    (e) stale / rc=3 / rc=4 records alarm; launchd rc=6 and `-` do not; and a Docker-installed Mac
        with no checkout, no plist and no containers stays silent.
    """
    import time as _time
    from contextlib import redirect_stdout

    tmp = tempfile.mkdtemp(prefix="lc-reap-")
    repo = os.path.join(tmp, "tortoise")
    os.makedirs(os.path.join(repo, ".git"))
    live_wt = os.path.join(repo, ".worktrees", "project", "lane-live")
    os.makedirs(live_wt)
    # The REAPER's identity for a worktree, computed the same way it does (`sha1(path)[:10]`), so the
    # exclusion is proved against the convention that ships rather than a second one invented here.
    live_slug = hashlib.sha1(live_wt.encode("utf-8")).hexdigest()[:10]
    dead_slug = "0badc0de11"
    empty_home = os.path.join(tmp, "empty-home")
    os.makedirs(empty_home)
    # ⛔ NOT a sibling of the fake checkout: the resolver's `<infra>/../tortoise` candidate must MISS
    # on this box, or the "no checkout discoverable" arm would resolve one by accident.
    infra = os.path.join(tmp, "infra", "agent-infra")
    os.makedirs(infra)
    status = os.path.join(tmp, "lane-container-reap.status")
    now = int(_time.time())

    def _ts(epoch, frac=""):
        return _time.strftime("%Y-%m-%dT%H:%M:%S", _time.gmtime(epoch)) + frac + "Z"

    def write_record(**kv):
        base = dict(epoch=now, at="2026-11-01T00:00:00Z", rc=0, ok=1, mode="apply", repo=repo,
                    candidates=3, removed=0, kept=3, abstained=0, failed=0,
                    watchdog="timeout", detail="ok")
        base.update(kv)
        with open(status, "w", encoding="utf-8") as fh:
            fh.write("".join("%s=%s\n" % (k, v) for k, v in base.items()))

    keys = ("LANE_CONTAINER_STATUS", "LANE_CONTAINER_STATE_DIR", "LANE_CONTAINER_REPO",
            "LANE_CONTAINER_SCHEDULE_ASSERT", "LANE_CONTAINER_UNITS", "TORTOISE_REPO", "TORTOISE_HOME",
            "REPO", "CELL_HOME", "HOME", "AGENT_INFRA_PATH")
    saved = {k: os.environ.get(k) for k in keys}
    real_subprocess, real_which = mod.subprocess, mod.shutil.which
    real_artifact_paths = mod._lane_container_artifact_paths

    def pinned_artifact_paths():
        """The TWO artifacts a fixture can control: the user unit and the LaunchAgents plist.

        ⛔ THE AMBIENT INPUT THIS HARNESS LEFT UNPINNED (the `verify` red of agent-infra#2741, the same defect #1863
        fixed for `_tortoise_repo_resolved`). `/etc/systemd/system/eldato-lane-container-reap.*`
        is a ROOT path no fixture can write, and on every real fleet box — and every CI runner,
        which is a fleet box — the hourly installer of #4436 leaves BOTH the `.timer` and an armed
        `.service` there. So the "no schedule artifact" arm was red on every such box (its premise
        is "nothing is installed here", which is false on the boxes that gate merges), and the
        disarm arm read the root `.service` first and never saw the fixture's `--dry-run` plist.
        Measured on main `6bef934d`: `173 passed, 3 failed`, all three CONTAINER-REAP, none caused
        by any PR — and `verify` is the one job `admin-merge.sh` can never base-exempt, so it
        refused EVERY PR while reading as a code red.
        """
        home = os.environ["HOME"]
        return (os.path.join(home, ".config", "systemd", "user",
                             "eldato-lane-container-reap.service"),
                os.path.join(home, "Library", "LaunchAgents", mod.LANE_CONTAINER_LABEL + ".plist"))

    def run(fake, docker=True, launchctl=True):
        mod.subprocess = fake
        mod._lane_container_artifact_paths = pinned_artifact_paths
        mod.shutil.which = lambda name: ("/usr/bin/%s" % name
                                         if (name == "docker" and docker)
                                         or (name == "launchctl" and launchctl) else None)
        buf = io.StringIO()
        try:
            with redirect_stdout(buf):
                alarms = mod.lane_container_reap_section()
        finally:
            mod.subprocess, mod.shutil.which = real_subprocess, real_which
            mod._lane_container_artifact_paths = real_artifact_paths
        return buf.getvalue(), alarms

    def base_env():
        # ⛔ EVERY AMBIENT INPUT THE RESOLVER READS IS PINNED, or the leg would assert about this
        # host: a dev Mac resolves a real tortoise checkout and takes the live-worktree path, CI does
        # not. `HOME`/`AGENT_INFRA_PATH` point at empty temp dirs so the installer candidates miss.
        os.environ["HOME"] = empty_home
        os.environ["AGENT_INFRA_PATH"] = infra
        os.environ["LANE_CONTAINER_STATUS"] = status
        os.environ["LANE_CONTAINER_REPO"] = repo
        os.environ["LANE_CONTAINER_SCHEDULE_ASSERT"] = "1"
        # ⛔ AND THE UNIT PATHS, TOO (fresh-review F1, P2). `_lane_container_artifact_armed()` runs for
        # EVERY arm that has a readable record, and its default tuple contains the absolute
        # `/etc/systemd/system/eldato-lane-container-reap.service`. On a host where that unit is
        # installed DISARMED — a state `install-lane-container-reap-timer.sh --report-only` produces —
        # five arms that assert "no alarms" (:1300, :1335, :1357, :1360, :1372) each gained a DISARMED
        # alarm with nothing about the diff. Pointing the seam at a path that cannot exist makes the
        # whole leg state which artifacts exist; arm (f) overrides it with its own fixtures.
        os.environ["LANE_CONTAINER_UNITS"] = os.path.join(tmp, "no-unit-installed.service")
        for k in ("LANE_CONTAINER_STATE_DIR", "TORTOISE_REPO", "TORTOISE_HOME", "REPO", "CELL_HOME"):
            os.environ.pop(k, None)

    try:
        # ── the timestamp parse, pinned independently of the reported age ────────────────────────
        # ⛔ CPYTHON BEFORE 3.11 RAISES `ValueError` ON ANYTHING BUT EXACTLY 6 FRACTIONAL DIGITS, and
        # the stock macOS python3 is 3.9 — the box this section chiefly serves. Go writes
        # `RFC3339Nano` with 1/2/4/5/9 digits. The fraction is stripped ENTIRELY, so `…00.12Z` must
        # resolve to the SAME epoch as `…00Z`; asserted directly because on a 3.11+ runner an
        # unstripped fraction would still parse (0.12s later) and every other arm would stay green
        # while macOS reported an abstention for every container it holds.
        _base_ts = _ts(now - 60)
        check(mod._parse_docker_created(_base_ts[:-1] + ".12Z") == mod._parse_docker_created(_base_ts),
              "CONTAINER-REAP: a 2-digit Go fraction is STRIPPED before `fromisoformat` (the "
              "CPython<3.11 ValueError shape)")

        # ⛔ BOTH SYSTEMD PATHS ARE STILL THIS BOX'S, shown WITHOUT letting the ambient box decide an
        # arm: the pinned seam above hides them from every fixture, so their membership is asserted
        # directly on the unpatched resolver. Without this the pin could silently drop a real unit.
        _sys = "/etc/systemd/system/eldato-lane-container-reap"
        check(_sys + ".service" in real_artifact_paths(),
              "CONTAINER-REAP: the root systemd .service is in the artifact derivation")
        check(_sys + ".timer" in mod._lane_container_schedule_artifacts(),
              "CONTAINER-REAP: the root systemd .timer is the SCHEDULE artifact (a unit alone is "
              "installed, a timer is scheduled)")

        # ── (a) healthy: a live lane's over-age container is excluded, fractions parse ─────────────
        base_env()
        write_record()
        live_name = "fdb-lane-" + live_slug
        fake = _FakeContainerProbes(
            containers=[live_name, "fdb-lane-orphan00a1", "fdb-lane-orphan00b2", "falkordb"],
            created={live_name: _ts(now - 5 * 3600, ".12"),
                     "fdb-lane-orphan00a1": _ts(now - 60, ".12345"),
                     "fdb-lane-orphan00b2": _ts(now - 120, ".123456789")},
            worktree_paths=[live_wt, repo], launch_table=launchctl_table([("0", LC_LABEL)]))
        text, alarms = run(fake)
        check(not alarms,
              "CONTAINER-REAP: a healthy pass record, a live worktree's over-age container EXCLUDED "
              "and 2/5/9-digit fractions parsed is 0 alarms — got %r" % (alarms,))
        check("orphaned over-age fdb-lane-* containers (>=14400s): 0" in text,
              "CONTAINER-REAP: the live count is PRINTED (the symptom signal, not just the record)")
        check("STALE" not in text and "UNRECOGNISED" not in text,
              "CONTAINER-REAP: a fresh rc=0 record is not reported as stale or unrecognised")

        # ── (b) the symptom alarms even over an ok-looking record ────────────────────────────────
        orphan = "fdb-lane-" + dead_slug
        fake = _FakeContainerProbes(
            containers=[orphan], created={orphan: _ts(now - 5 * 3600, ".12")},
            worktree_paths=[live_wt, repo], launch_table=launchctl_table([("0", LC_LABEL)]))
        text, alarms = run(fake)
        check(any("over-age" in a and "fdb-lane-" in a and "1" in a for a in alarms),
              "CONTAINER-REAP: an orphaned over-age container ALARMS even when the record reads ok — %r"
              % (alarms,))
        check("orphaned over-age fdb-lane-* containers (>=14400s): 1" in text,
              "CONTAINER-REAP: ... and the count it reports is the MEASURED one")

        # ── (c) unreadable reads fail CLOSED, never to 0 ─────────────────────────────────────────
        fake = _FakeContainerProbes(ps_rc=1, launch_table=launchctl_table([("0", LC_LABEL)]))
        text, alarms = run(fake)
        check(any("cannot verify" in a and "fdb-lane-" in a for a in alarms),
              "CONTAINER-REAP: an unreadable docker is a FAIL-CLOSED alarm — %r" % (alarms,))
        check("orphaned over-age" not in text,
              "CONTAINER-REAP: ... and an unreadable docker is never rendered as a 0 count")
        fake = _FakeContainerProbes(containers=[orphan], worktrees_rc=1,
                                    launch_table=launchctl_table([("0", LC_LABEL)]))
        text, alarms = run(fake)
        check(any("worktree list unreadable" in a for a in alarms),
              "CONTAINER-REAP: a checkout that cannot be listed fails closed (a live lane must never "
              "be read as an orphan) — %r" % (alarms,))

        # ── (d) no docker is INAPPLICABLE, not a failure ────────────────────────────────────────
        fake = _FakeContainerProbes(launch_table=launchctl_table([("0", LC_LABEL)]))
        text, alarms = run(fake, docker=False)
        check("not installed (not applicable)" in text and not alarms,
              "CONTAINER-REAP: no docker → `not installed (not applicable)` and no alarm — %r" % (alarms,))
        check(not [c for c in fake.calls if os.path.basename(c[0]) == "docker"],
              "CONTAINER-REAP: ... and no docker probe is attempted at all")

        # ── (e) the RECORD's own verdicts ───────────────────────────────────────────────────────
        write_record(epoch=now - 3 * 3600)
        text, alarms = run(_FakeContainerProbes(launch_table=launchctl_table([("0", LC_LABEL)])))
        check(any("STALE" in a for a in alarms),
              "CONTAINER-REAP: a record older than the bound ALARMS (the job stopped running)")
        write_record(rc=3, ok=0, detail="docker-unreadable")
        text, alarms = run(_FakeContainerProbes(launch_table=launchctl_table([("0", LC_LABEL)])))
        check(any("fail-closed" in a for a in alarms),
              "CONTAINER-REAP: rc=3 (fail-closed: nothing reaped) ALARMS — %r" % (alarms,))
        write_record(rc=4, ok=0, failed=1, detail="removal-failed")
        text, alarms = run(_FakeContainerProbes(launch_table=launchctl_table([("0", LC_LABEL)])))
        check(any("removal FAILED" in a for a in alarms),
              "CONTAINER-REAP: rc=4 (a removal FAILED) ALARMS — %r" % (alarms,))
        # ... while the two launchd non-verdicts stay benign: a deferral is a busy box, and `-` is a
        # job loaded this login that has not exited yet.
        write_record()
        text, alarms = run(_FakeContainerProbes(launch_table=launchctl_table([("6", LC_LABEL)])))
        check(not alarms and "deferred" in text,
              "CONTAINER-REAP: launchd rc=6 (another pass holds the lock) raises NO alarm — %r" % (alarms,))
        text, alarms = run(_FakeContainerProbes(launch_table=launchctl_table([("-", LC_LABEL)])))
        check(not alarms and "no exit since load" in text,
              "CONTAINER-REAP: launchd `-` (no exit since load) raises NO alarm — %r" % (alarms,))

        # ── (e2) the "only alarm where the job would do something" rule ─────────────────────────
        # A Docker-installed Mac with no tortoise checkout, no schedule artifact and no `fdb-lane-*`
        # container has nothing to reap: its unloaded job is a provisioning outcome, not a missing
        # clock (the same split REQUIRED_LABELS makes in the reaper table).
        for k in ("LANE_CONTAINER_REPO", "TORTOISE_REPO", "TORTOISE_HOME", "REPO", "CELL_HOME"):
            os.environ.pop(k, None)
        os.environ["LANE_CONTAINER_SCHEDULE_ASSERT"] = "0"
        write_record(repo="")
        text, alarms = run(_FakeContainerProbes(launch_table=launchctl_table([])))
        check(not alarms,
              "CONTAINER-REAP: docker + no checkout + no plist + no containers is SILENT — %r" % (alarms,))
        # ... and the moment ONE of the three is present, the missing job is a missing clock.
        fake = _FakeContainerProbes(containers=[live_name], created={live_name: _ts(now - 60)},
                                    worktree_paths=[live_wt], launch_table=launchctl_table([]))
        text, alarms = run(fake)
        check(any("NOT LOADED" in a for a in alarms),
              "CONTAINER-REAP: an unloaded job beside a live fdb-lane-* container ALARMS — %r" % (alarms,))
        # ... and a schedule artifact with NO pass record is the silent-failure arm.
        os.remove(status)
        os.environ["LANE_CONTAINER_SCHEDULE_ASSERT"] = "1"
        text, alarms = run(_FakeContainerProbes(launch_table=launchctl_table([])))
        check(any("no pass record" in a for a in alarms),
              "CONTAINER-REAP: a scheduled box with NO record alarms (the job is not writing it) — %r"
              % (alarms,))
        os.environ["LANE_CONTAINER_SCHEDULE_ASSERT"] = "0"
        text, alarms = run(_FakeContainerProbes(launch_table=launchctl_table([])))
        check(not alarms,
              "CONTAINER-REAP: no record, no schedule and nothing over age is NOT an alarm — %r" % (alarms,))
        # ⛔ AND THE **TRUE** POLARITY OF THE SAME TERM (agent-infra#4507). Every other row that reaches
        # the `NOT LOADED` verdict supplies one of the OTHER three terms — a resolvable checkout, a live
        # `fdb-lane-*` container, an over-age CI container — or asserts SILENCE, so the `has_artifacts`
        # term itself was pinned in no row that can fail: `has_artifacts = False` survived the whole leg
        # (measured on main 94e3d346: 178 passed, 0 failed). This is the panel's MISSING CLOCK and it must
        # alarm — a schedule is installed (the seam says so), the last pass wrote a HEALTHY record, and
        # launchd has no row for the label, so nothing will run the next pass. `LANE_CONTAINER_REPO` is
        # dropped for this row only, because a resolvable checkout is itself one of the other three terms
        # and would satisfy the verdict without this one.
        # ⛔ RESTORE WHAT THIS ARM FOUND, NOT A GUESS (#1862 x #4507 MERGE). This row must run with
        # `LANE_CONTAINER_REPO` UNSET (a resolvable checkout is itself one of the other three terms), so
        # it drops the variable — and its first spelling then PUT IT BACK as `= repo`, silently setting a
        # variable every later arm had left unset. #1862's SCHEDULE-ASSERT arm further down asserts
        # SILENCE on a box with no resolvable checkout; the leaked `repo` handed it one and it alarmed
        # `NOT LOADED` (measured on this merge: 181 passed, 1 failed). Neither change is wrong alone —
        # #1862's head is 181/0, and this row on top of it is 181/0 too — so the leak was only observable
        # in the COMBINATION, which is exactly what a merge is obliged to check.
        _prev_repo = os.environ.get("LANE_CONTAINER_REPO")
        _prev_assert = os.environ.get("LANE_CONTAINER_SCHEDULE_ASSERT")
        os.environ.pop("LANE_CONTAINER_REPO", None)
        os.environ["LANE_CONTAINER_SCHEDULE_ASSERT"] = "1"
        sched_dir = os.path.join(os.environ["HOME"], "Library", "LaunchAgents")
        os.makedirs(sched_dir, exist_ok=True)
        sched_artifact = os.path.join(sched_dir, mod.LANE_CONTAINER_LABEL + ".plist")
        # the schedule artifact is what makes `has_artifacts` TRUE; an ARMED body keeps the DISARMED
        # verdict quiet, so the ONLY thing that can raise here is the absent-job term itself.
        with open(sched_artifact, "w", encoding="utf-8") as fh:
            fh.write("<array><string>--apply</string></array>")
        write_record(repo="")
        text, alarms = run(_FakeContainerProbes(launch_table=launchctl_table([])))
        check(any("NOT LOADED" in a for a in alarms),
              "CONTAINER-REAP: a scheduled box with a HEALTHY record beside no loaded job alarms NOT "
              "LOADED — the missing clock, and the only term that can say it here — %r" % (alarms,))
        os.remove(sched_artifact)
        if _prev_repo is None:
            os.environ.pop("LANE_CONTAINER_REPO", None)
        else:
            os.environ["LANE_CONTAINER_REPO"] = _prev_repo
        if _prev_assert is None:
            os.environ.pop("LANE_CONTAINER_SCHEDULE_ASSERT", None)
        else:
            os.environ["LANE_CONTAINER_SCHEDULE_ASSERT"] = _prev_assert

        # ── (f) the ARTIFACT decides the disarm verdict, not the record (review round 2, P2) ─────
        # `--report-only`/`--disarm` re-render the SAME unit with --dry-run, and the pass then writes a
        # self-consistent `rc=0 ok=1` record every hour while deleting nothing — so the installed
        # artifact's own mode is what separates that box from an armed one. ⛔ AND THE RECORD'S `mode=`
        # IS NOT THAT SIGNAL: `lane-container-reap.sh` with NO FLAGS is a dry run by design, so an
        # operator diagnosing one container by hand writes `mode=dry-run` into the record of a
        # perfectly armed box. Both directions are pinned here, on a real plist the reader opens.
        os.environ["LANE_CONTAINER_SCHEDULE_ASSERT"] = "1"
        # ⛔ THIS ARM STATES WHICH ARTIFACTS EXIST, IT DOES NOT DISCOVER THEM — AND ITS FIXTURES LIVE
        # OUTSIDE EVERY DEFAULT PATH (fresh-review F2, P2). Two reasons, both measured: the real
        # `/etc/systemd/system/eldato-lane-container-reap.service` is ARMED on a Linux cell, so a
        # fixture placed beside it was masked by the host's unit and the DISARMED row red; and while the
        # fixture sat at `$HOME/Library/LaunchAgents/<label>.plist` — itself one of the three DEFAULT
        # paths — deleting the seam's `if override:` branch changed nothing on macOS, so the seam was
        # unpinned on the boxes that run this suite. Under a reverted seam these files are unreadable
        # and `armed` is None, i.e. the DISARMED row reds on every host.
        armed_unit = os.path.join(tmp, "armed-unit.service")
        disarmed_unit = os.path.join(tmp, "disarmed-unit.plist")
        os.environ["LANE_CONTAINER_UNITS"] = armed_unit
        with open(armed_unit, "w", encoding="utf-8") as fh:
            # the systemd half of the reader: the `ExecStart=` line is what decides
            fh.write("ExecStart=/usr/local/bin/lane-container-reap.sh --apply\n")
        write_record(mode="dry-run", repo=live_wt)
        text, alarms = run(_FakeContainerProbes(worktree_paths=[live_wt],
                                                launch_table=launchctl_table([("0", LC_LABEL)])))
        check(not alarms,
              "CONTAINER-REAP: a hand-run dry-run record beside an ARMED unit is NOT an alarm — %r"
              % (alarms,))
        # ⛔ AND THE LAUNCHD ARMED BRANCH KEEPS ITS OWN ROW (fresh-review F1, P2). Moving the armed fixture
        # to a `.service` left `_lane_container_artifact_armed()`'s `<string>--apply</string>` reader with
        # NO row that can fail — so an edit that stopped matching the plist would go green here, in the
        # red control and in CI, and every ARMED macOS box would then alarm "the INSTALLED unit is
        # DISARMED … the schedule will reap nothing" once per hour while it is reaping, which
        # `install-lane-container-reap-timer.sh --status` turns into a cell refusal. Same shape as the
        # systemd row above, on the other reader; the fixture is under `tmp`, so it stays host-independent.
        armed_plist = os.path.join(tmp, "armed-unit.plist")
        with open(armed_plist, "w", encoding="utf-8") as fh:
            fh.write("<array><string>--apply</string></array>")
        os.environ["LANE_CONTAINER_UNITS"] = armed_plist
        write_record(mode="dry-run", repo=live_wt)
        text, alarms = run(_FakeContainerProbes(worktree_paths=[live_wt],
                                                launch_table=launchctl_table([("0", LC_LABEL)])))
        check(not alarms,
              "CONTAINER-REAP: an ARMED launchd plist beside a dry-run record is NOT an alarm — %r"
              % (alarms,))
        # ... and the launchd half, on a DISARMED artifact
        os.environ["LANE_CONTAINER_UNITS"] = disarmed_unit
        with open(disarmed_unit, "w", encoding="utf-8") as fh:
            fh.write("<array><string>--dry-run</string></array>")
        write_record(mode="apply", repo=live_wt)
        text, alarms = run(_FakeContainerProbes(worktree_paths=[live_wt],
                                                launch_table=launchctl_table([("0", LC_LABEL)])))
        check(any("DISARMED" in a for a in alarms),
              "CONTAINER-REAP: a DISARMED unit ALARMS even when the record says mode=apply — %r"
              % (alarms,))
        os.remove(disarmed_unit)
        os.environ["LANE_CONTAINER_UNITS"] = os.path.join(tmp, "no-such-unit.service")
        write_record(repo=live_wt)
        text, alarms = run(_FakeContainerProbes(worktree_paths=[live_wt],
                                                launch_table=launchctl_table([("0", LC_LABEL)])))
        check(not alarms,
              "CONTAINER-REAP: …and with no artifact to read the record alone raises none — %r" % (alarms,))
        # ⛔ AND THE SEAM IS PINNED IN THE OTHER DIRECTION TOO (fresh-review F2.1, P2): with the assert
        # held at "0" while a REAL schedule artifact exists at a path the raw scan reads, the seam must
        # win and the box must be SILENT. Reverting `has_artifacts` to the raw `os.path.exists` scan
        # returns True here and reds — on macOS as well as on Linux, which is the point: the mutant was
        # previously observable only on a host carrying the `/etc` timer.
        os.remove(status)
        agents_dir = os.path.join(os.environ["HOME"], "Library", "LaunchAgents")
        os.makedirs(agents_dir, exist_ok=True)
        silent_artifact = os.path.join(agents_dir, mod.LANE_CONTAINER_LABEL + ".plist")
        with open(silent_artifact, "w", encoding="utf-8") as fh:
            fh.write("<array><string>--dry-run</string></array>")
        os.environ["LANE_CONTAINER_SCHEDULE_ASSERT"] = "0"   # the seam says: not scheduled here
        text, alarms = run(_FakeContainerProbes(launch_table=launchctl_table([])))
        check(not alarms and "not applicable" in text,
              "CONTAINER-REAP: the SCHEDULE-ASSERT seam beats a schedule artifact that exists on disk — "
              "and the box is SILENT — %r" % (alarms,))
        os.remove(silent_artifact)
        # ⛔ THE `True`-POLARITY ROW IS NOT REPEATED HERE (#1862 x #4507 MERGE). This branch carried its
        # own copy of the #4507 arm; `main` now carries that arm upstream (the block above, which is the
        # one that runs). Keeping both would assert the same sentence twice and — measurably — double the
        # env mutation that the upstream copy was already leaking; one row that can fail is the whole
        # point of the pin, and a second identical row adds no discriminating power. The text is
        # unchanged, so MUTATIONS' `must_red` entry for it still resolves to the surviving row.
    finally:
        for k, v in saved.items():
            if v is None:
                os.environ.pop(k, None)
            else:
                os.environ[k] = v
        shutil.rmtree(tmp, ignore_errors=True)



# ── the `ci` population, and the cross-driver parity gate (#4435) ──────────────────────────────────
_BASH_REAPER = os.path.join(os.path.dirname(os.path.abspath(__file__)),
                            "..", "..", "scripts", "orchestrator-harness", "lane-container-reap.sh")


def _bash_ci_verdicts(containers, created, labels, ps_rows, now, margin, tmp):
    """The REAL `lane-container-reap.sh --ci-only --dry-run` verdicts for one fixture matrix.

    ⛔ THE POINT OF RUNNING THE SHIPPED SCRIPT IS PARITY: the reader and the deleter must agree about
    which containers a live CI worker owns. Two independent implementations of the same proof is how a
    box gets a green report over a leak (or a red one over a healthy host), so the fixture is driven
    through BOTH and their verdicts are compared.
    """
    import shutil as _shutil
    bindir = os.path.join(tmp, "bin")
    os.makedirs(bindir, exist_ok=True)
    docker_list = os.path.join(tmp, "docker.list")
    ps_fixture = os.path.join(tmp, "ps.fixture")
    with open(docker_list, "w", encoding="utf-8") as fh:
        for name in containers:
            lab = labels.get(name)
            fh.write("%s\texited\t%s\n" % (name, "ci" if lab else ""))
    with open(ps_fixture, "w", encoding="utf-8") as fh:
        fh.write(ps_rows)
    stub = """#!/bin/sh
case " $* " in
  *" ps -a "*)
    awk -F'\\t' '{ printf "%s\\t%s\\t%s\\t\\n", $1, $2, ($3 == "ci" ? "tortoise-ci-falkordb" : "") }' "$DOCKER_LIST"
    ;;
  *" inspect "*)
    name=""
    for a in "$@"; do case "$a" in -*) ;; *) name="$a" ;; esac; done
    v="$(awk -F'\\t' -v n="$name" '$1 == n { print $2; exit }' "$CREATED_MAP")"
    printf '%s\\n' "$v"
    ;;
  *" rm -f "*) exit 0 ;;
esac
exit 0
"""
    created_map = os.path.join(tmp, "created.map")
    with open(created_map, "w", encoding="utf-8") as fh:
        for name, stamp in created.items():
            fh.write("%s\t%s\n" % (name, stamp))
    for tool in ("docker",):
        path = os.path.join(bindir, tool)
        with open(path, "w", encoding="utf-8") as fh:
            fh.write(stub)
        os.chmod(path, 0o755)
    with open(os.path.join(bindir, "timeout"), "w", encoding="utf-8") as fh:
        fh.write("#!/bin/sh\nshift\nexec \"$@\"\n")
    os.chmod(os.path.join(bindir, "timeout"), 0o755)
    # ⛔ THE PROCESS TABLE IS A FIXTURE, NOT THIS HOST'S. Left real, the reaper would census the machine
    # running the suite (no `Runner.Worker` anywhere), answer "no worker", and agree with a Python probe
    # that had one — an agreement of two readings of the same wrong input. Both drivers get the SAME rows.
    with open(os.path.join(bindir, "ps"), "w", encoding="utf-8") as fh:
        fh.write("#!/bin/sh\ncat \"$PS_FIXTURE\"\n")
    os.chmod(os.path.join(bindir, "ps"), 0o755)
    env = dict(os.environ)
    env.update({
        "PATH": bindir + os.pathsep + env.get("PATH", ""),
        "DOCKER_LIST": docker_list,
        "CREATED_MAP": created_map,
        "PS_FIXTURE": ps_fixture,
        "LANE_CONTAINER_DOCKER_BIN": os.path.join(bindir, "docker"),
        "LANE_CONTAINER_TIMEOUT_BIN": os.path.join(bindir, "timeout"),
        "LANE_CONTAINER_NOW": str(now),
        "LANE_CONTAINER_MIN_AGE": "14400",
        "LANE_CONTAINER_LOG": "",
        "LANE_CONTAINER_STATE_DIR": os.path.join(tmp, "state"),
        "LANE_CONTAINER_LOCK_FILE": os.path.join(tmp, "state", "lock"),
        "REAP_CI_CLOCK_MARGIN_S": str(margin),
    })
    env.pop("LANE_CONTAINER_REPO", None)
    env.pop("REPO", None)
    env.pop("LANE_CONTAINER_DATE_BIN", None)
    out = subprocess.run(["bash", _BASH_REAPER, "--ci-only", "--dry-run"],
                         capture_output=True, text=True, timeout=180, env=env)
    removed = set()
    for line in out.stdout.splitlines():
        if line.startswith("WOULD-REMOVE "):
            removed.add(line.split()[1])
    return removed, out.returncode, out.stdout + out.stderr


def leg_ci_containers(mod):
    """#4435 — the `ci` population: its own ownership proof, and parity with the shipped deleter."""
    import time as _time

    tmp = tempfile.mkdtemp(prefix="ci-reap-")
    now = int(_time.time())
    keys = ("LANE_CONTAINER_STATUS", "LANE_CONTAINER_STATE_DIR", "LANE_CONTAINER_REPO",
            "LANE_CONTAINER_SCHEDULE_ASSERT", "TORTOISE_REPO", "TORTOISE_HOME", "REPO",
            "CELL_HOME", "HOME", "AGENT_INFRA_PATH", "REAP_CI_CLOCK_MARGIN_S")
    saved = {k: os.environ.get(k) for k in keys}
    real_subprocess, real_which = mod.subprocess, mod.shutil.which

    def _ts(epoch):
        return _time.strftime("%Y-%m-%dT%H:%M:%SZ", _time.gmtime(int(epoch)))

    def probe(fake, docker=True):
        mod.subprocess = fake
        mod.shutil.which = lambda name: ("/usr/bin/%s" % name if (name == "docker" and docker) else None)
        try:
            return mod.overage_ci_containers(now=now)
        finally:
            mod.subprocess, mod.shutil.which = real_subprocess, real_which

    worker_10h = "70001 1 10:00:00 /opt/gh-runner/bin/Runner.Worker spawnclient 1 2\n"
    try:
        os.environ.pop("REAP_CI_CLOCK_MARGIN_S", None)
        old_ci = "falkordb-6673-pw-2007164-1-1-999-42"
        young_ci = "falkordb-6673-legacy-2007164"
        # ── (a) over age and NO live worker: it is counted (the leak the #3372 reader could not see) ──
        p = probe(_FakeContainerProbes(containers=[old_ci], created={old_ci: _ts(now - 90000)},
                                       proc_ps_rows="   PID  PPID ELAPSED COMMAND\n"))
        check(p["count"] is None and any("process age UNREADABLE" in ln for ln in p["lines"]),
              "CI-REAP: a header-only process table is UNMEASURED (count None), never 0 — %r" % (p,))
        p = probe(_FakeContainerProbes(containers=[old_ci], created={old_ci: _ts(now - 90000)},
                                       proc_ps_rows="1 0 09-08:09:08 /sbin/init\n"))
        check(p["count"] == 1 and p["overage"] == 1,
              "CI-REAP: an over-age ci container with NO live worker is counted — %r" % (p,))
        # ── (b) a LIVE worker that started AFTER the container cannot own it ─────────────────────────
        p = probe(_FakeContainerProbes(containers=[old_ci], created={old_ci: _ts(now - 90000)},
                                       proc_ps_rows="70001 1 00:30 /opt/gh-runner/bin/Runner.Worker x\n"))
        check(p["count"] == 1 and not p["alarms"],
              "CI-REAP: …and still counted when the only worker started AFTER it (it predates every worker) — %r" % (p,))
        # ── (c) a worker that started BEFORE the container KEEPS it (both spellings) ─────────────────
        for rows, tag in (("70001 1 10:00:00 /opt/gh-runner/bin/Runner.Worker x\n", "Runner.Worker"),
                          ("70002 1 10:00:00 /usr/bin/dotnet /opt/gh-runner/bin/Runner.Worker.dll\n",
                           "dotnet Runner.Worker.dll")):
            p = probe(_FakeContainerProbes(containers=[old_ci], created={old_ci: _ts(now - 20000)},
                                           proc_ps_rows=rows))
            check(p["count"] == 0 and not p["alarms"],
                  "CI-REAP: a %s that started after the container means it is NOT counted — %%r" % tag % (p,))
        p = probe(_FakeContainerProbes(containers=[old_ci], created={old_ci: _ts(now - 20000)},
                                       proc_ps_rows="70003 1 10:00:00 /usr/bin/dotnet /opt/gh-runner/bin/Runner.Listener.dll\n"))
        check(p["count"] == 1,
              "CI-REAP: a Runner.Listener is NOT a worker witness (it runs no job) — %r" % (p,))
        # ── (d) an unreadable age on a MATCHED worker abstains ──────────────────────────────────────
        p = probe(_FakeContainerProbes(containers=[old_ci], created={old_ci: _ts(now - 90000)},
                                       proc_ps_rows="70001 1 1:2 /opt/gh-runner/bin/Runner.Worker x\n"))
        check(p["count"] is None and any("ps/etime unreadable" in a for a in p["alarms"]),
              "CI-REAP: an unparseable etime on a matched worker is UNMEASURED, never a count — %r" % (p,))
        p = probe(_FakeContainerProbes(containers=[old_ci], created={old_ci: _ts(now - 90000)},
                                       proc_ps_rows=worker_10h, proc_ps_rc=1))
        check(p["count"] is None and any("ps/etime unreadable" in a for a in p["alarms"]),
              "CI-REAP: an unreadable `ps` is UNMEASURED, never a count — %r" % (p,))
        # ── (e) the label classifies a container whose NAME says nothing; PROTECTED is excluded ──────
        labelled = "mystery-7788-pg"
        p = probe(_FakeContainerProbes(containers=[labelled, "falkordb"], labels={labelled: "postgres"},
                                       created={labelled: _ts(now - 90000)},
                                       proc_ps_rows="1 0 09-08:09:08 /sbin/init\n"))
        check(p["count"] == 1 and p["any_ci"] is True,
              "CI-REAP: a tortoise-ci-postgres LABEL classifies a name with no recognisable prefix — %r" % (p,))
        # ── (f) the age floor and the "no over-age" short circuit ───────────────────────────────────
        p = probe(_FakeContainerProbes(containers=[young_ci], created={young_ci: _ts(now - 60)},
                                       proc_ps_rows=worker_10h))
        check(p["count"] == 0 and p["any_ci"] is True,
              "CI-REAP: a young ci container inside the floor is never counted — %r" % (p,))
        fake = _FakeContainerProbes(containers=[young_ci], created={young_ci: _ts(now - 60)},
                                    proc_ps_rows=worker_10h)
        probe(fake)
        check(not [c for c in fake.calls if os.path.basename(c[0]) == "ps"],
              "CI-REAP: the process table is NOT read when nothing is over age (the expensive read)")
        # ── (g) no docker at all: inapplicable, and ZERO subprocesses ───────────────────────────────
        fake = _FakeContainerProbes(containers=[old_ci])
        p = probe(fake, docker=False)
        check(p["count"] is None and not fake.calls,
              "CI-REAP: no docker → no probe at all (0 subprocesses), never a count — %r" % (p,))

        # ── (h) CROSS-DRIVER PARITY: the shipped deleter and this reader must agree ─────────────────
        # A matrix that exercises every branch both sides implement: an old orphan, a young one, a
        # container inside a live worker's window, an in-flight unlabelled PR container, plus two
        # etime spellings (`08:09` mm:ss, `09-08:09:08` dd-hh:mm:ss) and a ±1s margin boundary.
        margin = 60
        worker_start = now - 36000          # a RUNNING worker that started 10 h ago
        stamp = lambda e: _ts(e)
        matrix = {
            # 25 h old: predates every worker => ownerless.
            "falkordb-6673-pw-parity-old": stamp(now - 90000),
            # inside the age floor: never a candidate on either driver.
            "falkordb-6673-legacy-parity-young": stamp(now - 60),
            # over age but created AFTER the worker started => that worker may own it.
            "falkordb-6673-pw-parity-inwindow": stamp(worker_start + 500),
            # the ±1s boundary: exactly AT the margin is still the worker's; one second earlier is not.
            "falkordb-6673-pw-parity-at-margin": stamp(worker_start - margin),
            "falkordb-6673-pw-parity-past-margin": stamp(worker_start - margin - 1),
        }
        # BOTH spellings in one table: `08:09` (mm:ss) and `10:00:00` (hh:mm:ss) for the dotnet form.
        rows = ("70001 1 08:09 /opt/gh-runner/bin/Runner.Worker spawnclient\n"
                "70002 1 10:00:00 /usr/bin/dotnet /opt/gh-runner/bin/Runner.Worker.dll\n")
        p = probe(_FakeContainerProbes(containers=list(matrix), created=matrix, proc_ps_rows=rows))
        bash_removed, bash_rc, bash_out = _bash_ci_verdicts(
            list(matrix), matrix, {}, rows, now, margin, os.path.join(tmp, "parity"))
        check(p["count"] is not None,
              "CI-PARITY: the Python probe produced a measured count — %r" % (p,))
        check(bash_rc == 0, "CI-PARITY: the shipped reaper completed the same matrix (rc=%r) — %s"
              % (bash_rc, bash_out.strip().splitlines()[-1:] or ""))
        # ownerless = old AND one second past the margin; `at-margin` is still the worker's (strict <),
        # `inwindow` postdates the worker, and `young` never clears the age floor.
        expected = {"falkordb-6673-pw-parity-old", "falkordb-6673-pw-parity-past-margin"}
        check(bash_removed == expected,
              "CI-PARITY: the SHIPPED deleter reaps exactly the ownerless set — got %r, want %r"
              % (sorted(bash_removed), sorted(expected)))
        check(p["count"] == len(bash_removed),
              "CI-PARITY: Bash and Python agree on the SAME fixture (%d vs %d)"
              % (p["count"], len(bash_removed)))
        # …and the dd-hh:mm:ss spelling, which is the only one a multi-day worker uses.
        rows3 = "70001 1 09-08:09:08 /opt/gh-runner/bin/Runner.Worker spawnclient\n"
        m3 = {"falkordb-6673-pw-parity-days-old": stamp(now - 10 * 86400),
              "falkordb-6673-pw-parity-days-new": stamp(now - 5 * 86400)}
        p = probe(_FakeContainerProbes(containers=list(m3), created=m3, proc_ps_rows=rows3))
        bash_removed3, _rc3, _out3 = _bash_ci_verdicts(
            list(m3), m3, {}, rows3, now, margin, os.path.join(tmp, "parity3"))
        check(p["count"] == len(bash_removed3) == 1
              and bash_removed3 == {"falkordb-6673-pw-parity-days-old"},
              "CI-PARITY: a 9-day `dd-hh:mm:ss` worker is parsed identically by both drivers (%r vs %r)"
              % (p["count"], sorted(bash_removed3)))

        # ── (i) the RECORD/anchor wiring: an absent record alarms on ci overage alone ────────────────
        os.environ["LANE_CONTAINER_SCHEDULE_ASSERT"] = "1"
        os.environ["LANE_CONTAINER_STATUS"] = os.path.join(tmp, "absent.status")
        detail, alarm, _ = mod.lane_container_reap_record(
            probe={"overage": 0, "count": 0, "any_lane": False},
            ci_probe={"overage": 2, "count": 2, "any_ci": True})
        check(alarm and "no pass record" in detail and "ci test-DB" in detail,
              "CI-REAP: an ABSENT record alarms on ci overage alone — %r" % (detail,))
        os.environ["LANE_CONTAINER_SCHEDULE_ASSERT"] = "0"
        detail, alarm, _ = mod.lane_container_reap_record(
            probe={"overage": 0, "count": 0, "any_lane": False},
            ci_probe={"overage": 0, "count": 0, "any_ci": False})
        check(not alarm, "CI-REAP: …and stays silent when neither population has anything — %r" % (detail,))
        # ── (j) a `--ci-only` host is not nagged about the checkout it does not have ─────────────────
        p = mod.overage_fdb_lane_containers(status_kv={"scope": "ci-only"}, now=now, ) \
            if False else None
        os.environ["HOME"] = os.path.join(tmp, "empty-home")
        os.makedirs(os.environ["HOME"], exist_ok=True)
        os.environ["AGENT_INFRA_PATH"] = os.path.join(tmp, "infra", "agent-infra")
        os.makedirs(os.environ["AGENT_INFRA_PATH"], exist_ok=True)
        for k in ("LANE_CONTAINER_REPO", "TORTOISE_REPO", "TORTOISE_HOME", "REPO", "CELL_HOME"):
            os.environ.pop(k, None)
        mod.subprocess = mod.subprocess
        fake = _FakeContainerProbes(containers=[])
        saved_sub, saved_which = mod.subprocess, mod.shutil.which
        mod.subprocess = fake
        mod.shutil.which = lambda name: "/usr/bin/%s" % name if name == "docker" else None
        try:
            p_all = mod.overage_fdb_lane_containers(status_kv={"scope": "all"})
            p_ci = mod.overage_fdb_lane_containers(status_kv={"scope": "ci-only"})
        finally:
            mod.subprocess, mod.shutil.which = saved_sub, saved_which
        check(any("worktrees not checked" in ln for ln in p_all["lines"]),
              "CI-REAP: a scope=all host WITHOUT a checkout still discloses that it could not check owners")
        check(not any("worktrees not checked" in ln for ln in p_ci["lines"]) and p_ci["count"] == 0,
              "CI-REAP: a scope=ci-only host with 0 fdb-lane-* containers is NOT nagged about a checkout "
              "it does not have — %r" % (p_ci,))
    finally:
        for k, v in saved.items():
            if v is None:
                os.environ.pop(k, None)
            else:
                os.environ[k] = v
        shutil.rmtree(tmp, ignore_errors=True)


def run_legs(mod):
    leg_registered(mod)
    leg_lane_census(mod)
    leg_launchctl_abstention(mod)
    leg_harness_apply(mod)
    leg_lane_container_reap(mod)
    leg_ci_containers(mod)
    # 0 ok — the shipped dry-run stance, and a pass that never had a candidate.
    leg_meaning(mod, 0, "ok", expect_alarm=False, tag="OK")
    # 3 fail-closed: ps/lsof/identity/launchctl unusable, or the lock held — NOTHING signalled.
    leg_meaning(mod, 3, "fail-closed",
                forbid=("holds the lock", "benign", "removal FAILED"), tag="FAILCLOSED")
    # 4 "the pass completed but a kill FAILED" — NOT worktree's "a removal FAILED".
    leg_meaning(mod, 4, "kill FAILED", forbid=("removal FAILED",), tag="KILLFAILED")
    leg_meaning(mod, 2, "usage", expect_alarm=True, tag="USAGE")
    leg_drift(mod)
    leg_absent(mod)
    leg_absent_checkout(mod)
    leg_no_verdict(mod)
    leg_unrecognised(mod)


# ── red control ─────────────────────────────────────────────────────────
def _sub(old, new):
    """A mutation that rewrites one anchor string (inert if the anchor is gone -> RED, visibly)."""
    return lambda src: (src.replace(old, new, 1), old in src)


def _flatten_exit4(src):
    """Flatten the ORPHAN table's exit-4 row to a benign `ok` — located by the family key, not by the
    row's prose, so a wording change cannot make this mutation silently inert."""
    m = re.search(r'"orphan":\s*\{.*?\n\s*4: \("([^"]*)", True\)\}', src, re.S)
    if not m:
        return src, False
    return src[:m.start(1)] + "ok" + src[m.end(1):], True


def _drop_live_worktree_exclusion(src):
    """Count a LIVE lane's container as orphaned — the permanent-false-alarm defect (#3372).

    `tools/test_lane.py` deliberately keeps its DB container across runs inside a live worktree, so a
    probe that does not exclude live slugs alarms on every healthy box for ever. Located by SHAPE
    (`orphaned = [n for n in lane_containers … for s in live)]`), not by a prose anchor.
    """
    new, n = re.subn(r"    orphaned = \[n for n in lane_containers\s*\n.*?for s in live\)\]\n",
                     "    orphaned = list(lane_containers)  # MUTANT: ownership never checked\n",
                     src, count=1, flags=re.S)
    return new, n == 1


MUTATIONS = [
    # ⛔ THE MUTANT MUST NEUTER, NOT RE-ROUTE (review cycle 7). The anchor was
    # `if established >= roster_size:` -> `if True:`, which used to BE the pre-fix behaviour. After
    # the stale-roster split that substitution only re-routes the predicate into its all-dead arm,
    # so it still RETURNED a note and 4 of the 5 paired checks still went red — while the exit-code
    # pairing silently went green and the control correctly reported the pairing as MISSED. The
    # mutation is now an early `return None`, which cannot be re-routed by any later branch: under
    # it the predicate is genuinely silenced, which is the state the pairs assert against.
    ("neuter the lane-census reconciliation (the pre-fix module)",
     _sub("    established = alive + dead\n",
          "    established = alive + dead\n    return None   # MUTANT: pre-fix — no verdict is ever produced\n"),
     ["CENSUS: pi running vs a roster with no records raises the mismatch",
      "CENSUS: an UNREADABLE process table is NAMED, never rendered as agreement",
      "CENSUS: main() prints the mismatch over a readable store holding none of the roster",
      "CENSUS: main() NAMES an unreadable process table instead of reporting clean",
      "CENSUS: main() exits non-zero — a census that prints rows and exits 0 is the false PASS"]),
    # ⛔ THE OPPOSITE POLARITY, AND IT SURVIVED EVERYTHING UNTIL CYCLE 10 (finding 1): the three
    # mutations above all NEUTER the alarm, so the suite only ever proved the census can fire. A
    # mutant that makes it fire ALWAYS — dropping the one counter that lets a healthy roster stay
    # silent — went `101 passed`. The paired reds are the healthy-box arms, which is the only place
    # that mutant is visible.
    ("drop `attributed` — the census cries wolf on every healthy box",
     _sub("            attributed += 1      # positively bound to a live incarnation — see lane_census()\n",
          "            pass  # MUTANT: a live lane is never counted\n"),
     ["CENSUS: main() is SILENT over a fully-live roster — the healthy-box arm",
      "CENSUS: a fully-live roster still reports a clean scan (the census must not cry wolf)",
      "CENSUS: a fully-live roster exits 0 — a permanent false alarm is a false instrument too"]),
    # ⛔ THE TAIL'S OWN RULE, PINNED THE SAME WAY (review cycle 13, finding 2). The discriminator is
    # the NOTE's words; this mutant puts the `attributed` COUNT back, the correlation the function's
    # own docstring forbids. It is latent today because `main()` passes consistent arguments, which
    # is exactly why it needs a mutation rather than a fixture.
    ("split the UNVERIFIED tails on `attributed` instead of the note",
     _sub('        if "is alive and" in note:',
          '        if attributed:  # MUTANT: back to the count'),
     ["EXITLINE: an all-dead note keeps its idle-fleet wording even with a non-zero count",
      "EXITLINE: a partly-live note keeps the reconciliation wording at count 0"]),
    ("drop the orphan row from REAPERS (the pre-#1862 module)",
     _sub('    ("com.eldato.pi-reap-orphans",     "orphan"),\n', ""),
     ["REGISTERED: %s is in REAPERS" % LABEL]),
    # ⛔ THE STORE-READ GUARD (review cycle 18, finding 2). Without it the census blames the ROSTER
    # for a failed STORE READ — the wrong diagnosis, sending an operator to edit the roster when the
    # store was the fault. Pinned by the `corrupt_store` `_drive` arm -- the only ARM in this leg that
    # reaches the `hook_ok is False` path. It is not the only SHAPE that does: a shape-drifted store
    # (`walk_records` collected at least one record and none of them carries a non-empty
    # `sessionId`/`session_id`) reaches it too, and is deliberately not exercised here (see
    # `_drive`'s docstring).
    ("let the census speak about a roster it could not read",
     _sub("    census_note = (lane_census(attributed, dead, pi_process_count(), len(LANES))\n"
          "                   if hook_ok else None)",
          "    census_note = lane_census(attributed, dead, pi_process_count(), len(LANES))"),
     ["CENSUS: an UNREADABLE store silences the census — it may not blame the roster for a failed store read"]),
    # exit 3 CANNOT be a paired red here: worktree's exit-3 text contains "fail-closed" too, so the
    # MEANING-III leg stays green under this mutation. The family discriminator that does fire is the
    # exit-3 DISTINCTNESS check (two families must not read the same sentence).
    ('re-file "orphan" as "worktree"',
     _sub('("com.eldato.pi-reap-orphans",     "orphan")', '("com.eldato.pi-reap-orphans",     "worktree")'),
     ["REGISTERED: its family is 'orphan'",
      "DRIFT: %s is filed under a family whose exit 3 is its own fact" % LABEL,
      "MEANING KILLFAILED: exit 4 says"]),
    ("drop the label from REQUIRED_LABELS",
     _sub(', "com.eldato.pi-reap-orphans"}', '}'),
     ["REQUIRED: %s is in REQUIRED_LABELS" % LABEL, "ABSENT: an uninstalled REQUIRED label raises the required-only alarm"]),
    ("flatten orphan exit 4 to a benign ok",
     _flatten_exit4,
     ["MEANING KILLFAILED: exit 4 says", "DRIFT: exit 4's meaning names BOTH"]),
    # ⛔ #3372: the two halves of the container-reaper section that are NOT the record reader.
    # Without these the new leg's green could be satisfied by a section that reports the symptom and
    # never fails, or by one that counts a LIVE lane's container — the two ways this instrument
    # becomes either blind or permanently red, and the reason the section carries two signals.
    ("count a LIVE worktree's container as orphaned (#3372)",
     _drop_live_worktree_exclusion,
     ["CONTAINER-REAP: a healthy pass record, a live worktree's over-age container EXCLUDED",
      "CONTAINER-REAP: the live count is PRINTED"]),
    # ⛔ #4435: the causality arm is what makes the `ci` population safe to delete. A mutant that drops
    # it counts every over-age CI container — including one a worker STARTED AFTER is using — so the
    # delete it licenses is the data loss this feature exists to prevent, not a cosmetic miscount.
    ("let the ci probe count a container a LIVE worker can own (#4435)",
     _sub("        if oldest is None or epoch < oldest - margin:\n",
          "        if True:  # MUTANT: causality never checked\n"),
     ["CI-REAP: a Runner.Worker that started after the container means it is NOT counted"]),
    ("report the over-age symptom but never alarm on it (#3372)",
     _sub('    if probe["overage"]:\n',
          '    if False:  # MUTANT: the symptom never reaches the exit status\n'),
     ["CONTAINER-REAP: an orphaned over-age container ALARMS even when the record reads ok"]),
    # ⛔ #4507's `False`-POLARITY PIN ARRIVES HERE, RE-EXPRESSED AGAINST THE NEW SEAM — and it is not
    # optional that it moved. #4507 registered this mutant with `_sub` on
    # `has_artifacts = any(os.path.exists(p) for p in _lane_container_schedule_artifacts())`, and THIS
    # change REPLACES that line with `has_artifacts = _lane_container_reap_is_scheduled()`. `_sub`
    # reports `old in src`, and `red_control()` grades a mutation whose anchor is gone as `bad(… "the
    # mutation is inert")` — so carrying #4507's entry verbatim would have turned `--red-control` RED
    # with a pin that protects nothing, which is the exact failure the entry was added to prevent.
    # Keeping BOTH is therefore not the safe merge: the assertion below is #4507's own text, unchanged,
    # paired with the mutant re-anchored on the line this tree actually ships.
    # ⛔ THE TWO SEAMS THIS CHANGE ADDS, REGISTERED SO `--red-control` RE-PROVES THEM ON EVERY RUN
    # (fresh-review F2, P3). The plain suite already reds on either reversion, but only where the host
    # happens to carry the artifact — which is the same host-dependence this change removes. These two
    # mutants are the host-INDEPENDENT half, and the pairing is what turns a PR-body measurement into a
    # check that runs on every PR (`.github/workflows/ci.yml`'s `--red-control` step).
    ("ask the raw schedule-artifact paths instead of the SCHEDULE-ASSERT seam (#1862)",
     _sub("        has_artifacts = _lane_container_reap_is_scheduled()",
          "        has_artifacts = any(os.path.exists(p) for p in "
          "_lane_container_schedule_artifacts())  # MUTANT: the seam is bypassed\n"),
     ["CONTAINER-REAP: the SCHEDULE-ASSERT seam beats a schedule artifact that exists on disk — "
      "and the box is SILENT"]),
    # ⛔ THE SECOND ONE ALSO BLANKS THE DEFAULT UNIT TUPLE. Deleting the override branch alone is
    # invisible on a host whose own artifact happens to answer for the fixture; blanking the defaults
    # as well models "a box with no unit installed at all", so the pair holds on a Mac and on a Linux
    # cell alike (the same reason the fixtures moved out of every default path).
    ("ignore LANE_CONTAINER_UNITS and read the module's own unit tuple (#1862)",
     lambda src: (src.replace(
         '    override = (os.environ.get("LANE_CONTAINER_UNITS") or "").strip()\n'
         '    if override:\n'
         '        return tuple(p for p in override.split(os.pathsep) if p)\n',
         '    # MUTANT: the seam is ignored\n', 1).replace(
         '    return ("/etc/systemd/system/eldato-lane-container-reap.service",',
         '    return ("/nonexistent/eldato-lane-container-reap.service",', 1),
      'if override:' in src),
     ["CONTAINER-REAP: a DISARMED unit ALARMS even when the record says mode=apply"]),
    # ⛔ THE OTHER POLARITY OF THE SAME TERM (fresh-review F1, P2 at 79649da8). `has_artifacts = True` was
    # already paired; a one-token `= False` was not, and it survived the whole leg — a fail-open that
    # silences the panel's missing clock on every scheduled box. Registered so both directions are
    # re-proved on every run, not just the alarming one.
    ("silence `has_artifacts` — the missing clock never fires on a scheduled box (#1862)",
     _sub("        has_artifacts = _lane_container_reap_is_scheduled()",
          "        has_artifacts = False  # MUTANT: the schedule is never seen\n"),
     ["CONTAINER-REAP: a scheduled box with a HEALTHY record beside no loaded job alarms NOT "
      "LOADED — the missing clock, and the only term that can say it here"]),
    # ⛔ AND THE macOS READER ITSELF (fresh-review P3-4 at 1ba1ed46): the launchd ARMED pin was proved by
    # the plain suite and a body measurement only, so an edit that stopped matching `<string>--apply
    # </string>` would survive the red control. Registered here, a future "simplify this to one parser"
    # reds on every PR instead of silently turning every ARMED macOS box into a per-hour false alarm.
    ("stop matching the launchd ARMED argument (the plist reader goes blind)",
     _sub('            if re.search(r"<string>\\s*--apply\\s*</string>", body):',
          '            if re.search(r"<string>\\s*--force\\s*</string>", body):  # MUTANT'),
     ["CONTAINER-REAP: an ARMED launchd plist beside a dry-run record is NOT an alarm"]),
]


def run_mutation(desc, mutate, must_red, tmp):
    """Run one mutant in a subprocess. Returns (returncode, missed) — `missed` is polarity-keyed.

    ⛔ POLARITY, not text presence — see the module docstring. A paired check counts as red only
    under its `❌` marker; the identical message text under `✅` is a GREEN leg and must be reported
    as a missed pair, never as evidence.
    """
    src = open(MODULE_PATH, encoding="utf-8").read()
    mutated, found = mutate(src)
    if not found:
        return None, None
    # A stable (not hash-randomised) filename per mutation, so a leftover temp copy is identifiable.
    path = os.path.join(tmp, "fleet-health-mut-%s.py" % re.sub(r"\W+", "_", desc)[:40].strip("_"))
    with open(path, "w", encoding="utf-8") as fh:
        fh.write(mutated)
    out = subprocess.run([sys.executable, os.path.abspath(__file__), "--_mutant", path],
                         capture_output=True, text=True)
    return out.returncode, [m for m in must_red if (RED_MARK + m) not in out.stdout]


# A pairing whose paired check stays GREEN on the mutant: `worktree`'s exit-3 text contains
# "fail-closed" too, so the MEANING-III leg passes. A control that reads the message TEXT calls this
# a successful red (measured at the previous head, which is the whole of finding #1863/P1); a control
# that keys on the marker must report it as MISSED. This is the control's own falsifier.
BLIND_PAIRING = ('re-file "orphan" as "worktree" (its exit-3 leg stays green)',
                 _sub('("com.eldato.pi-reap-orphans",     "orphan")',
                      '("com.eldato.pi-reap-orphans",     "worktree")'),
                 ["MEANING FAILCLOSED: exit 3 says"])


def red_control():
    print("\n── RED CONTROL: each mutation must turn its paired leg red ──")
    tmp = tempfile.mkdtemp(prefix="fleet-health-mut-")
    try:
        for desc, mutate, must_red in MUTATIONS:
            rc, missed = run_mutation(desc, mutate, must_red, tmp)
            if rc is None:
                bad("MUTATION %r: anchor not found in the module — the mutation is inert" % desc)
                continue
            if rc == 0:
                bad("MUTATION %r: suite stayed GREEN on the mutated module" % desc)
            elif missed:
                bad("MUTATION %r: paired check(s) did NOT go red (message seen without the ❌ "
                    "marker, or absent entirely): %s" % (desc, missed))
            else:
                ok("MUTATION %r -> RED (%s)" % (desc, ", ".join(m.split(":")[0] for m in must_red)))
        rc, missed = run_mutation(*BLIND_PAIRING, tmp=tmp)
        check(rc not in (None, 0) and bool(missed),
              "RED CONTROL: a pairing whose check stays GREEN is reported as MISSED, not as a red "
              "— the control keys on the ❌ marker, not on the message text")
    finally:
        shutil.rmtree(tmp, ignore_errors=True)


def main(argv):
    mutant = None
    if "--_mutant" in argv:
        mutant = argv[argv.index("--_mutant") + 1]
    red = "--red-control" in argv and mutant is None

    print("fleet-health REAPER table suite (#1862)%s" % ("  [MUTANT]" if mutant else ""))
    try:
        mod = load_module(mutant or MODULE_PATH, "fleet_health_%s" % ("mut" if mutant else "live"))
    except Exception as exc:                                     # noqa: BLE001
        bad("MODULE LOAD: %s" % exc)
        return 1
    run_legs(mod)

    if red:
        red_control()

    print("\n%d passed, %d failed" % (PASS, FAIL))
    return 1 if FAIL else 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
