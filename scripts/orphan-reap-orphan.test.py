#!/usr/bin/env python3
"""orphan-reap-orphan.test.py — the gate suite for the ORPHAN POOL (agent-infra#1142).

`scripts/orphan-reap.test.py` covers the `pi` SESSION pool. The orphan pool — `ppid=1`, ours,
test/tooling-shaped — had NO suite at all: its decision was five chained conditions inside the census
loop, so the only way to exercise a gate was to run a census over the live `ps`, i.e. never. That is
why #1142 could see a reaper "exists" for sixteen days while three children burned 1.5 cores.

WHAT THIS SUITE DRIVES, AND WHY EACH ARM EXISTS
  (1) SPIN      a child that reparents to 1 and SPINS is REAPABLE.
                The fixture from the issue: `ppid 1`, an hour of CPU over hours of wall clock, a
                test-shaped argv, no owner on the walk. Dropping gate 1 makes it REAPABLE by
                accident — dropping gate 3 makes it REAPABLE while young — both must go RED.
  (2) HUMAN     ancestry that includes a human terminal is KEEP-HUMAN and is NEVER signalled.
                This is the safety property that has nearly killed a human's session twice
                (#1207's pids 10589/10607 is the recorded near-miss). Everything about the fixture
                makes the process look reapable EXCEPT the walk, because that is the only thing
                carrying the property.
  (2x) INCOMPLETE a walk that could not be RESOLVED is UNREADABLE, never REAPABLE — an unreadable
                hop, a depth-truncated walk and a cyclic one. `drop gate 2` above only proves gate 2
                for a chain in which the terminal is VISIBLE; this is the arm that covers the branch
                the review found running the other way (a human's process with a broken walk read
                as ownerless).
  (3) CONTAINER a container-managed process is CONTAINER-OWNED — classified, never killed, and
                never counted as reaped. Measured (2026-12-03): 4 kills → 8 processes within
                seconds, because the container restarts what we kill.
  (4) READING   every verdict carries the numbers it used — pid, ppid, age, CPU seconds, CPU delta,
                the ancestry chain, and the cgroup read — and the census PRINTS them per row. A
                reaper that acts without them is indistinguishable from one that guessed, and the
                numbers are the only thing that lets an operator refute a wrong decision afterwards.
  (5) SCOPE     the apply path signals the process GROUP when the candidate leads one, and says so;
                a pid-only signal is reported as such rather than passed off as a scope kill —
                because the measured 16-day leak RESPAWNED whenever a single child was killed.
  (6c/d) VERIFY the reap is verified over the SCOPE THAT WAS SIGNALLED: a leader that exited over a
                live group is a SURVIVOR and a non-zero status, never `verified gone`; and a row that
                was never signalled is never reported as verified gone either.

Everything is INJECTED: `ps` snapshots, the launchd registry, the cgroup read and the designed-daemon
probe. The only real process touched is the test's own, and `os.kill`/`os.killpg` are replaced by
recorders on the apply-path arms, so a suite run cannot signal anything on the machine.

    python3 scripts/orphan-reap-orphan.test.py              # the suite
    python3 scripts/orphan-reap-orphan.test.py --mutations  # every mutation must make an arm FAIL
"""
from __future__ import annotations

import contextlib
import importlib.util
import io
import os
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
SPEC = importlib.util.spec_from_file_location("orphan_reap", os.path.join(HERE, "orphan-reap.py"))
mod = importlib.util.module_from_spec(SPEC)
sys.modules["orphan_reap"] = mod
SPEC.loader.exec_module(mod)

FAILS = 0


def ck(name: str, ok: bool, detail: str = "") -> None:
    global FAILS
    print(f"{'PASS' if ok else 'FAIL'} {name}{'' if ok else '  <- ' + detail}")
    if not ok:
        FAILS += 1


def row(pid: str = "4242", ppid: str = "1", time_: str = "10:00", etime: str = "8:00:00",
        comm: str = "python", args: str = "/Users/me/Documents/GitHub/r/.venv/bin/python -m pytest") -> dict:
    return {"pid": pid, "ppid": ppid, "pcpu": "50.0", "time": time_, "etime": etime,
            "comm": comm, "args": args}


# `ps -o time=` is `[[dd-]hh:]mm:ss` — NOT hours:minutes. `10:00` is TEN MINUTES (600 s), which is the
# reading every fixture below is written against; a `3600:00` spelling would be 3600 MINUTES and made
# the first draft of this suite read a 60-minute CPU advance as "parked".
PARKED_BEFORE = "10:00"       # 600 s of CPU
PARKED_AFTER = "10:00.02"     # +0.02 s over the window — below the stated 0.10 s tolerance
ALIVE_AFTER = "12:00"         # +120 s — a spin, two orders past the tolerance


def verdict(before=None, after=None, **kw):
    before = row(time_=PARKED_BEFORE) if before is None else before
    after = row(time_=PARKED_AFTER) if after is None else after
    kw.setdefault("registered", set())
    return mod.orphan_verdict("4242", before, after, **kw)


# ── (1) the spin: reparented to 1, parked, hours past its own distribution ─────────────────────
def case_spin():
    v = verdict(chain=["python", "/sbin/launchd"], cgroup_text="")     # "" = read OK, not a container
    return v


def case_spin_alive():
    """The same process, but its CPU ADVANCED inside the window — it is working, not leaked."""
    return verdict(before=row(time_=PARKED_BEFORE), after=row(time_=ALIVE_AFTER),
                   chain=["python", "/sbin/launchd"], cgroup_text="")


def case_spin_young():
    """Parked and ownerless, but only 10 minutes old — inside its class's own distribution."""
    return verdict(before=row(time_="00:03:00", etime="0:10:00"),
                   after=row(time_="00:03:00.02", etime="0:10:00"),
                   chain=["python", "/sbin/launchd"], cgroup_text="")


# ── (2) the human: every gate passes except the ancestry walk ─────────────────────────────────
def case_human():
    return verdict(chain=["python", "-zsh", "/Applications/Utilities/Terminal.app/Contents/MacOS/Terminal"],
                   cgroup_text="")


# ── (3) the container: cgroup read is decisive; the ancestry walk is the fallback ─────────────
def case_container_cgroup():
    return verdict(chain=["redis-server", "/sbin/launchd"],
                   cgroup_text="0::/system.slice/docker-9f2a1c.service")


def case_container_ancestor():
    return verdict(chain=["redis-server", "containerd-shim-runc-v2", "/usr/bin/containerd"],
                   cgroup_text="")


def case_container_unreadable_cgroup():
    """`None` is an ABSTENTION, not 'not a container' — but with no runtime on the walk either, the
    row must still be decidable on the remaining gates rather than frozen."""
    return verdict(chain=["python", "/sbin/launchd"], cgroup_text=None)


# ── (2x) THE INCOMPLETE WALK: a chain that could not be resolved is never a licence to reap ─────
# ⛔ THE GAP THE REVIEW FOUND (finding 1, declared threat T1). Every other arm here builds a chain in
# which the human terminal is VISIBLE, so `drop gate 2` proves gate 2 is load-bearing only for a walk
# that worked. An unreadable hop is the COMMON case (`ancestry()`'s own comment: a parent that exits
# between two `ps` reads), and it read as "no human on the walk" => REAPABLE => a group SIGKILL.
HOP = ["python", "<pid 999 not visible>"]
DEPTH = ["python"] + [f"lvl{i}" for i in range(30)] + ["<pid 2 not walked (depth bound reached)>"]
CYCLE = ["python", "a", "<pid a not walked (cycle)>"]


def case_incomplete_hop():
    """A walk that hit a pid missing from the snapshot — indistinguishable from a clean walk before."""
    return verdict(chain=HOP, cgroup_text="")


def case_incomplete_depth():
    """A walk truncated by the depth bound, with no marker: the second half of the same fail-open."""
    return verdict(chain=DEPTH, cgroup_text="")


def case_incomplete_cycle():
    return verdict(chain=CYCLE, cgroup_text="")


def case_human_and_container():
    """BOTH owners on one chain: a human terminal AND a container-runtime ancestor.

    ⛔ THIS PINS GATE ORDER (#4307 round 2). Both verdicts refuse to signal, so the ordering has no
    safety consequence — but it has a CENSUS consequence: reaching gate 6 first would label a human's
    process as a container's, and the next lane reading that row would have a false reason to act on.
    The comment calls the order "THE SAFETY PROPERTY" and nothing tested it. (Its mutation is a source
    reorder, which the in-suite seam cannot express — the arm is the durable guard.)
    """
    return verdict(chain=["redis-server", "containerd-shim-runc-v2", "-zsh", "/usr/bin/login"],
                   cgroup_text="")


# ── (4/5) other owners, and the exits ────────────────────────────────────────────────────────────
def case_designed():
    # `--port` is what the REAL `designed_daemon()` recognises as daemon-ish argv (it answers before
    # it ever reaches the `lsof` arm), so the mutation can neuter the function and the case changes —
    # an injected `designed=` kwarg would have made the mutation unobservable, which is exactly the
    # vacuous-arm shape the mutation table exists to catch (it caught this one).
    return verdict(before=row(args="/Users/me/Documents/GitHub/r/.venv/bin/python -m http.server --port 8000"),
                   after=row(time_=PARKED_AFTER,
                             args="/Users/me/Documents/GitHub/r/.venv/bin/python -m http.server --port 8000"),
                   chain=["python", "/sbin/launchd"], cgroup_text="")


def case_registered():
    return verdict(chain=["python", "/sbin/launchd"], cgroup_text="", registered={"4242"})


def case_exited():
    return mod.orphan_verdict("4242", row(), None, registered=set(), chain=[], cgroup_text="")


def case_cpu_unreadable():
    return verdict(before=row(time_="garbage"), after=row(time_=ALIVE_AFTER),
                   chain=["python"], cgroup_text="")


def suite() -> int:
    fails0 = FAILS
    print("── (1) spin: reparented, parked, out of distribution ──")
    v = case_spin()
    ck("(1) a reparented spinning child is REAPABLE", v["state"] == "REAPABLE",
       f"got {v['state']} ({v['reason']})")
    ck("(1) its deciding gate is named", v["gate"] == "ALL", f"got {v['gate']}")
    v = case_spin_alive()
    ck("(1b) CPU advancing in the window => ALIVE (a working process is not leaked)",
       v["state"] == "ALIVE", f"got {v['state']} ({v['reason']})")
    v = case_spin_young()
    ck("(1c) parked but INSIDE its own distribution => IN-DISTRIBUTION",
       v["state"] == "IN-DISTRIBUTION", f"got {v['state']} ({v['reason']})")

    print("\n── (2) human ancestry: the safety property ──")
    v = case_human()
    ck("(2) a human-terminal ancestor => KEEP-HUMAN", v["state"] == "KEEP-HUMAN",
       f"got {v['state']} ({v['reason']})")
    ck("(2) the deciding gate is 2-ancestry", v["gate"] == "2-ancestry", f"got {v['gate']}")
    ck("(2) the report NAMES the host it matched", "Terminal.app" in v["reason"],
       f"got {v['reason']}")
    # The same fixture WITHOUT the terminal, to prove the arm is not vacuous: the identical reading
    # is reapable, so it is the walk — not some other gate — that carries the property.
    bare = verdict(chain=["python", "/sbin/launchd"], cgroup_text="")
    ck("(2b) the same reading WITHOUT the terminal is REAPABLE (arm is not vacuous)",
       bare["state"] == "REAPABLE", f"got {bare['state']}")

    print("\n── (2x) an INCOMPLETE walk abstains (a chain that cannot be resolved is not a licence) ──")
    for name, fn in (("(2c) an unreadable hop", case_incomplete_hop),
                     ("(2d) a depth-truncated walk", case_incomplete_depth),
                     ("(2e) a cyclic walk", case_incomplete_cycle)):
        v = fn()
        ck(f"{name} is UNREADABLE, never REAPABLE", v["state"] == "UNREADABLE",
           f"got {v['state']} ({v['reason']})")
        ck(f"{name} names 2-ancestry as the deciding gate", v["gate"] == "2-ancestry",
           f"got {v['gate']}")
        ck(f"{name} reports WHY the walk broke", "ancestry-incomplete:" in v["reason"],
           f"got {v['reason']}")
    # ⛔ AND THE OTHER DIRECTION MUST NOT MOVE: `hostless` is the orphan pool's TARGET population. A
    # fix that turned a complete, ownerless walk into an abstention would empty the pool this issue
    # exists for — a false negative dressed as caution, and the suite would still look safe.
    ck("(2f) a COMPLETE ownerless walk is still REAPABLE (the fix must not empty the pool)",
       case_spin()["state"] == "REAPABLE", case_spin()["state"])

    print("\n── (3) container-owned: classified, never killed ──")
    v = case_container_cgroup()
    ck("(3) a docker cgroup => CONTAINER-OWNED", v["state"] == "CONTAINER-OWNED",
       f"got {v['state']} ({v['reason']})")
    ck("(3) the evidence names the runtime", "docker" in v["reason"], f"got {v['reason']}")
    ck("(3) the container read is recorded in the reading", v["reading"]["cgroup"] == "container",
       f"got {v['reading']['cgroup']}")
    both = case_human_and_container()
    ck("(3a) a chain with BOTH a human and a container names the HUMAN (gate order is pinned)",
       both["state"] == "KEEP-HUMAN", f"got {both['state']} ({both['reason']})")
    v = case_container_ancestor()
    ck("(3b) a containerd-shim ancestor => CONTAINER-OWNED (the fallback read)",
       v["state"] == "CONTAINER-OWNED", f"got {v['state']} ({v['reason']})")
    v = case_container_unreadable_cgroup()
    ck("(3c) an UNREADABLE cgroup still decides on the other gates (not frozen)",
       v["state"] == "REAPABLE", f"got {v['state']}")
    ck("(3d) …and it says the cgroup read was unreadable rather than claiming 'host'",
       v["reading"]["cgroup"] == "unreadable", f"got {v['reading']['cgroup']}")

    print("\n── (4) other owners ──")
    ck("(4) a designed daemon => DESIGNED", case_designed()["state"] == "DESIGNED")
    ck("(4b) a registered launchd job => REGISTERED", case_registered()["state"] == "REGISTERED")
    ck("(4c) a pid that vanished mid-sample => EXITED", case_exited()["state"] == "EXITED")
    ck("(4d) an unparseable CPU time => UNREADABLE", case_cpu_unreadable()["state"] == "UNREADABLE")

    print("\n── (5) the reading, and the scope ──")
    v = case_spin()
    line = mod.format_reading(v)
    for token in ("pid=", "ppid=", "age=", "cpu=", "delta=", "chain=", "cgroup="):
        ck(f"(5) the printed reading carries {token}", token in line, line)
    ck("(5) it reports the pid and ppid it read", "pid=4242" in line and "ppid=1" in line, line)
    ck("(5) it reports CPU SECONDS, not a percentage", "cpu=600.00s" in line, line)
    ck("(5) it reports the DELTA over the window", "delta=+0.02s" in line, line)
    ck("(5) it reports AGE", "age=28800s" in line, line)

    cn = case_container_cgroup()
    ck("(5b) CONTAINER-OWNED is never REAPABLE, so the apply set cannot contain it",
       cn["state"] != "REAPABLE", cn["state"])
    hm = case_human()
    ck("(5c) KEEP-HUMAN is never REAPABLE", hm["state"] != "REAPABLE", hm["state"])

    fails = apply_path()
    fails += census_prints_reading()
    return (FAILS - fails0) + fails


@contextlib.contextmanager
def _census(rows_before, rows_after, *, rows_postsignal=None, registered=(), designed=None,
            kills=None, survives=(), vanished=(), dies_after_probes=0):
    """Run the REAL main() against injected readings. Nothing on this machine is signalled.

    ⛔ THE SNAPSHOTS CARRY PID 1, because a real `ps -Ao` read always does. The first draft omitted
    it, which made every fixture chain an INCOMPLETE walk and hid the walk's own incompleteness
    behind an artefact of the injection — a fixture that is not the shape of the reading it stands in
    for cannot test the code that reads it.

    `survives` names process groups that stay alive through TERM and KILL, so an arm can express the
    one thing the old verification could not be caught by: the LEADER gone and a MEMBER alive.
    `dies_after_probes` models the OTHER real property: a SIGKILL is delivered asynchronously, so the
    group is still visible to `killpg(pgid, 0)` for a moment after `killpg(pgid, 9)` returns
    (measured on a real group: alive at +0 ms, gone by +50 ms). Without it, a model that discards the
    group synchronously inside the kill call makes "did the escalation settle?" untestable — the
    suite would certify a settle that is not there, which is exactly what it did (#4307 round 2).
    """
    calls = kills if kills is not None else []
    survs = set(survives)          # mutable: a group may stop surviving once its KILL lands
    saved = {n: getattr(mod, n) for n in
             ("ps_fields", "registered_launchd_pids", "designed_daemon", "cgroup_of_pid")}
    init = {"1": row(pid="1", ppid="0", comm="/sbin/launchd", args="/sbin/launchd")}
    # THREE reads, like the real thing: the BEFORE census, the AFTER sample window, and the
    # post-signal verification. The middle one is not the verification, and conflating them makes it
    # impossible to express "the leader was alive when we signalled it and gone when we checked".
    post = rows_after if rows_postsignal is None else rows_postsignal
    snapshots = [{**init, **rows_before}, {**init, **rows_after}, {**init, **post}]
    alive_groups = {int(p) for p in rows_before}

    def _ps():
        return snapshots.pop(0) if snapshots else snapshots_after

    snapshots_after = snapshots[2]

    mod.ps_fields = _ps
    mod.registered_launchd_pids = lambda: set(registered)
    mod.designed_daemon = lambda pid, args: designed
    mod.cgroup_of_pid = lambda pid: ""
    real_sleep, real_kill, real_killpg, real_getpgid = mod.time.sleep, os.kill, os.killpg, os.getpgid
    mod.time.sleep = lambda *_: None
    os.kill = lambda pid, sig: calls.append(("pid", pid, sig))

    def _killpg(pgid, sig):
        """Model the kernel: signal 0 ASKS whether any member is alive."""
        calls.append(("group", pgid, sig))
        if sig == 0:
            if late["pgid"] == pgid:
                # A KILLED group is still visible for a short while (kill(2) queues, the targets
                # then die and are reaped asynchronously). Each probe burns one unit of that window.
                if late["probes"] > 0:
                    late["probes"] -= 1
                    return None
                alive_groups.discard(pgid)
                survs.discard(pgid)
            if pgid not in alive_groups:
                raise ProcessLookupError(3, "no such process")
            return None
        if pgid in vanished:
            raise ProcessLookupError(3, "no such process")
        if pgid in survs:
            return None
        alive_groups.discard(pgid)
        return None

    late = {"pgid": None, "probes": 0}      # set when a KILL is delivered to a dying group

    def _killpg2(pgid, sig):
        if sig == 9 and dies_after_probes:
            late["pgid"], late["probes"] = pgid, dies_after_probes
            calls.append(("group", pgid, sig))
            return None
        return _killpg(pgid, sig)

    os.killpg = _killpg2
    os.getpgid = lambda pid: int(pid)          # a group leader: the shape `set -m` produces
    argv = sys.argv
    sys.argv = ["orphan-reap.py"]
    try:
        yield calls
    finally:
        for n, f in saved.items():
            setattr(mod, n, f)
        mod.time.sleep = real_sleep
        os.kill, os.killpg, os.getpgid = real_kill, real_killpg, real_getpgid
        sys.argv = argv


def _run_main(argv) -> tuple:
    buf = io.StringIO()
    sys.argv = sys.argv[:1] + argv
    try:
        with contextlib.redirect_stdout(buf):
            rc = mod.main()
    finally:
        sys.argv = sys.argv[:1]
    return rc, buf.getvalue()


def leader_absent_member_alive() -> tuple:
    """The finding-3 shape: the leader exited, the group it led is still alive.

    Shared by arm (6c) and by the mutation that reverts the verification to the leader-keyed
    predicate, so the mutation drives the SAME reading the arm does rather than a re-typed copy.
    """
    calls: list = []
    with _census({"4242": row(time_=PARKED_BEFORE)}, {"4242": row(time_=PARKED_AFTER)},
                 rows_postsignal={}, kills=calls, survives=(4242,)):
        return _run_main(["--pool", "orphan", "--apply", "--sample", "0"])


def dies_late() -> tuple:
    """The escalation's own reading: the group is still visible for a moment after `killpg(9)`.

    Shared by arm (6e) and by the mutation that removes the settle, so both drive the same reading.
    """
    calls: list = []
    with _census({"4242": row(time_=PARKED_BEFORE)}, {"4242": row(time_=PARKED_AFTER)},
                 kills=calls, survives=(4242,), dies_after_probes=3):
        return _run_main(["--pool", "orphan", "--apply", "--sample", "0"])


def apply_path() -> int:
    """The apply path is the only code that signals. Drive it, and read what it did."""
    fails0 = FAILS
    print("\n── (6) apply path: scope, and container exclusion ──")
    before = {"4242": row(time_=PARKED_BEFORE),
              "7777": row(pid="7777", args="/Users/me/Documents/GitHub/r/.venv/bin/python -m pytest")}
    after = {"4242": row(time_=PARKED_AFTER),
             "7777": row(pid="7777", time_=PARKED_AFTER,
                          args="/Users/me/Documents/GitHub/r/.venv/bin/python -m pytest")}
    calls: list = []
    with _census(before, after, kills=calls):
        rc, out = _run_main(["--pool", "orphan", "--apply", "--sample", "0"])
    ck("(6) a group leader is signalled BY GROUP, not by pid",
       ("group", 4242, 15) in calls and not [c for c in calls if c[0] == "pid" and c[1] == 4242],
       f"calls={calls}")
    ck("(6) the apply line says which primitive ran", "SIGTERM -> group 4242" in out, out[-400:])
    ck("(6) the census PRINTED a reading per row before acting", "reading pid=4242" in out, out[-800:])
    ck("(6) …and the decisive gate on the row", "ALL:" in out, out[-800:])

    # A container-owned candidate must produce NO signal at all, and must be counted as such.
    calls2: list = []
    with _census({"9191": row(pid="9191", args="/Users/me/Documents/GitHub/r/.venv/bin/python -m pytest")},
                 {"9191": row(pid="9191", time_=PARKED_AFTER,
                              args="/Users/me/Documents/GitHub/r/.venv/bin/python -m pytest")},
                 kills=calls2):
        saved = mod.cgroup_of_pid
        mod.cgroup_of_pid = lambda pid: "0::/system.slice/docker-abc123.service"
        try:
            rc2, out2 = _run_main(["--pool", "orphan", "--apply", "--sample", "0"])
        finally:
            mod.cgroup_of_pid = saved
    ck("(6b) a container-owned row is NEVER signalled", calls2 == [], f"calls={calls2}")
    ck("(6b) …it is reported as CONTAINER-OWNED", "CONTAINER-OWNED" in out2, out2[-500:])
    ck("(6b) …and the summary counts it separately from 'no gate passed'",
       "container-owned 1" in out2, out2[-300:])
    ck("(6b) it is NOT reported as reaped", "1 reapable" not in out2, out2[-300:])

    # ⛔ (6c) THE ROW THE REVIEW FOUND (finding 3, P1). SIGTERM/SIGKILL go to the whole GROUP; the old
    # verification asked `ps` about the LEADER. So a leader that exited while its members kept
    # respawning printed `verified gone: <leader>` and the run returned 0 — the 16-day leak reported
    # as reaped. The arm is the exact shape: the leader is GONE from the post-signal snapshot and the
    # group it led is still alive.
    rc3, out3 = leader_absent_member_alive()
    ck("(6c) a leader that exited is NOT evidence the GROUP is gone",
       "verified gone" not in out3, out3[-400:])
    ck("(6c) …the survivors are named, with the scope that was signalled",
       "SURVIVED SIGKILL" in out3 and "group 4242" in out3, out3[-400:])
    ck("(6c) …and the run does not exit 0 over a live scope", rc3 != 0, f"rc={rc3}")

    # (6d) A row nothing was signalled for is not a reap either: `vanished` makes the TERM raise
    # ProcessLookupError, so the row is reported as already gone and must NOT then be reported
    # `verified gone` — the same false PASS, one branch over.
    calls4: list = []
    with _census({"4242": row(time_=PARKED_BEFORE)}, {"4242": row(time_=PARKED_AFTER)},
                 kills=calls4, vanished=(4242,)):
        rc4, out4 = _run_main(["--pool", "orphan", "--apply", "--sample", "0"])
    ck("(6d) a row that vanished before the signal is reported as such",
       "already gone" in out4, out4[-400:])
    ck("(6d) …and is NOT reported `verified gone` (nothing was signalled for it)",
       "verified gone" not in out4, out4[-400:])

    # (6e) A SIGKILL IS DELIVERED ASYNCHRONOUSLY. `killpg(pgid, 9)` returns as soon as the signal is
    # QUEUED; the members die and are reaped on their own schedule, so a `killpg(pgid, 0)` taken on
    # the next statement still finds them. Reading it there printed `SURVIVED SIGKILL` over a group it
    # had just killed and saturated the non-zero status this whole arm exists to make meaningful.
    rc5, out5 = dies_late()
    ck("(6e) a group that dies just AFTER the KILL is verified gone, not reported a survivor",
       "SURVIVED SIGKILL" not in out5 and "verified gone" in out5, out5[-400:])
    ck("(6e) …and the run exits 0, because it did reap it", rc5 == 0, f"rc={rc5}")
    return FAILS - fails0


def census_prints_reading() -> int:
    fails0 = FAILS
    print("\n── (7) a HUMAN-owned row is reported and never signalled ──")
    calls: list = []
    before = {"5150": row(pid="5150", args="/Users/me/Documents/GitHub/r/.venv/bin/python -m pytest")}
    after = {"5150": row(pid="5150", time_=PARKED_AFTER,
                         args="/Users/me/Documents/GitHub/r/.venv/bin/python -m pytest")}
    with _census(before, after, kills=calls):
        real_ancestry = mod.ancestry
        mod.ancestry = lambda pid, rows, depth=25: ["python", "-zsh", "/usr/bin/login"]
        try:
            rc, out = _run_main(["--pool", "orphan", "--apply", "--sample", "0"])
        finally:
            mod.ancestry = real_ancestry
    ck("(7) a human-terminal chain is NEVER signalled", calls == [], f"calls={calls}")
    ck("(7) …it is reported KEEP-HUMAN", "KEEP-HUMAN" in out, out[-400:])
    ck("(7) …and the summary counts it", "human 1" in out, out[-300:])
    return FAILS - fails0


# ── mutations: each gate must be load-bearing ────────────────────────────────────────────────
@contextlib.contextmanager
def _drop(what: str):
    saved = {}
    if what == "human":
        saved["HUMAN"] = mod.HUMAN
        mod.HUMAN = ()
    elif what == "container":
        saved["container_owner"] = mod.container_owner
        mod.container_owner = lambda *a, **k: None
    elif what == "designed":
        saved["designed_daemon"] = mod.designed_daemon
        mod.designed_daemon = lambda *a, **k: None
    elif what == "parked":
        saved["TOLERANCE_S"] = mod.TOLERANCE_S
        mod.TOLERANCE_S = 10 ** 9          # every reading is "parked"
    elif what == "age":
        saved["OVERLONG_S"] = mod.OVERLONG_S
        mod.OVERLONG_S = 0                 # every reading is "overlong"
    elif what == "incomplete":
        # ⛔ THE REVERT OF FINDING 1, expressed as the predicate it replaced: gate 2 searched the chain
        # for a human string and never asked whether the chain was WHOLE. `ancestry_complete` going
        # back to "always True" is exactly that code.
        saved["ancestry_complete"] = mod.ancestry_complete
        mod.ancestry_complete = lambda chain: True
    try:
        yield
    finally:
        for n, v in saved.items():
            setattr(mod, n, v)


MUTATIONS = [
    ("human", case_human, "KEEP-HUMAN",
     "drop gate 2 => a human's process becomes REAPABLE"),
    ("container", case_container_cgroup, "CONTAINER-OWNED",
     "drop gate 6 => a container-owned child becomes REAPABLE (the treadmill kill)"),
    ("designed", case_designed, "DESIGNED",
     "drop gate 5 => a designed daemon becomes REAPABLE"),
    ("age", case_spin_young, "IN-DISTRIBUTION",
     "drop gate 3 => a 10-minute-old process becomes REAPABLE"),
    ("incomplete", case_incomplete_hop, "UNREADABLE",
     "stop asking whether the walk is COMPLETE => an unresolved chain reads REAPABLE again"),
    ("incomplete", case_incomplete_depth, "UNREADABLE",
     "stop asking whether the walk is COMPLETE => a DEPTH-TRUNCATED walk reads REAPABLE again"),
]


def mutations() -> int:
    print("\n── mutations: each dropped gate must make its arm FAIL ──")
    bad = 0
    for what, fn, clean_state, label in MUTATIONS:
        with _drop(what):
            got = fn()["state"]
        red = got != clean_state
        print(f"{'PASS' if red else 'FAIL'} {label}: now reads {got} "
              f"(expected the arm to go RED)")
        if not red:
            bad += 1
    # gate 1 is a POSITIVE direction (dropping it must make a working process reapable), which is a
    # different shape from the four above and is why it is not folded into the table.
    with _drop("parked"):
        got = case_spin_alive()["state"]
    red = got == "REAPABLE"
    print(f"{'PASS' if red else 'FAIL'} drop gate 1 (parked) => a CPU-ADVANCING process reads "
          f"{got} (expected REAPABLE, i.e. the arm went RED)")
    if not red:
        bad += 1

    # ⛔ FINDING 3'S MUTATION IS A REVERT, NOT A GATE DROP. The old verification asked the `ps`
    # snapshot about the LEADER (`pid in still`), so the reverted predicate is exactly
    # `pid in ps_fields()`. If the group-wide verification is removed, the leader-absent /
    # member-alive arm must print `verified gone` and return 0 — the false PASS the fix exists for.
    # ⛔ AND THE SAME SHAPE FOR THE SETTLE: with no grace at all the escalation reads a group it has
    # just killed as a survivor. (A stub that discards the group synchronously inside the kill call
    # cannot see this — which is why the model has to age the group across probes.)
    saved_k = mod.KILL_SETTLE_S
    mod.KILL_SETTLE_S = 0
    try:
        rc_set, out_set = dies_late()
    finally:
        mod.KILL_SETTLE_S = saved_k
    red = ("SURVIVED SIGKILL" in out_set) and rc_set != 0
    print(f"{'PASS' if red else 'FAIL'} verify the KILL with no settle => a group that dies 50 ms "
          f"later reads {('a survivor, rc ' + str(rc_set)) if red else f'rc {rc_set}'} "
          f"(expected the arm to go RED)")
    if not red:
        bad += 1

    saved = mod.group_alive
    mod.group_alive = lambda pgid: str(pgid) in mod.ps_fields()
    try:
        rc_rev, out_rev = leader_absent_member_alive()
    finally:
        mod.group_alive = saved
    red = ("verified gone" in out_rev) and rc_rev == 0
    print(f"{'PASS' if red else 'FAIL'} verify the group by its LEADER => a dead leader over a live "
          f"group reads {('verified gone, rc 0' if red else f'rc {rc_rev}')} "
          f"(expected the arm to go RED)")
    if not red:
        bad += 1
    if bad:
        print(f"\n{bad} mutation(s) did NOT go red — that gate is not load-bearing")
        return 1
    print("\nall mutations go RED: gates 1, 2, 3, 5 and 6 are each load-bearing, an incomplete walk\n"
          "is caught in both shapes, and the reap verification is bound to the signalled scope")
    return 0


def main(argv=None) -> int:
    argv = list(sys.argv[1:] if argv is None else argv)
    print("── suite ──")
    fails = suite()
    if fails:
        print(f"\n{fails} test(s) FAILED")
        return 1
    print("\nall orphan-pool gate tests PASS")
    if "--mutations" not in argv:
        print("(run with --mutations to prove each gate is load-bearing)")
        return 0
    return mutations()


if __name__ == "__main__":
    sys.exit(main())
