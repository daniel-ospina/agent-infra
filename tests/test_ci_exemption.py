"""Acceptance tests for the pre-merge exemption decision (tortoise #3756).

Every case here is a MUTATION that must RED if the fix regresses. The declared
threat surface is the **exemption face**: a failure excused because main recently
failed it. Each declared class gets its own test:

* **E1** presence-in-window immunity
* **E2** id-granularity immunity (same id, DIFFERENT failure inside it)
* **E3** rate-blindness (``main 1/8`` vs ``PR 8/8``)
* **E4** silent exemption (a green with no recorded exemption line)
* plus the **window-boundary** case (in the acceptance, NOT in the threat surface:
  it is fixed as a CONSEQUENCE of the effect change — once the decision is a
  re-measurement there is no window to be outside of)
* plus **verdict-stability** (the same failure set evaluated twice must return the
  same verdict)
* plus the **fail-closed parser** (a stray non-nodeid must REFUSE the exemption,
  never enter the union)

Out of scope and deliberately not claimed: over-block (face 1) is a COST, not a
bypass — it is fixed here, but it is not part of the exemption surface.
"""

from __future__ import annotations

import pytest

import importlib.util
import itertools
import re
import subprocess
import sys
from pathlib import Path

# ── THE MODULE UNDER TEST — loaded BY PATH, exactly the way the rail runs it ──
# `scripts/` is NOT a package, so the canonical module is loaded through
# importlib by FILE LOCATION. That is deliberately the same file the rail execs
# — never a copy:
#
#   scripts/admin-merge.sh:159  EXEMPTION_PY="$SELF_DIR/ci_exemption.py"
#   scripts/admin-merge.sh:256  "$PYTHON_BIN" "$EXEMPTION_PY" decide …
#
# A retarget at a vendored copy (tortoise's tools/ci_exemption.py, PR #3761)
# would leave this suite green while the REAL module drifts. A green suite over
# a copy is a false-PASS generator — the class #3756 exists to eliminate. The
# coupling is pinned by test_tests_load_the_file_the_rail_execs below.
_CANONICAL_PATH = Path(__file__).resolve().parents[1] / "scripts" / "ci_exemption.py"
_spec = importlib.util.spec_from_file_location("ci_exemption_canonical", _CANONICAL_PATH)
if _spec is None or _spec.loader is None:  # pragma: no cover - environment failure
    raise ImportError(f"canonical exemption module is ABSENT at {_CANONICAL_PATH}")
ci_exemption = importlib.util.module_from_spec(_spec)
sys.modules[_spec.name] = ci_exemption
_spec.loader.exec_module(ci_exemption)

Failure = ci_exemption.Failure
Rate = ci_exemption.Rate
decide = ci_exemption.decide
detect_rotating_identity = ci_exemption.detect_rotating_identity
guard_step_key = ci_exemption.guard_step_key
is_failure_key = ci_exemption.is_failure_key
is_failure_key_loose = ci_exemption.is_failure_key_loose
normalize_guard_error = ci_exemption.normalize_guard_error
parse_failed_ids = ci_exemption.parse_failed_ids
parse_failure_rows = ci_exemption.parse_failure_rows
parse_pr_failure_text = ci_exemption.parse_pr_failure_text
parse_rates = ci_exemption.parse_rates
parse_rotation_runs = ci_exemption.parse_rotation_runs
parse_signature_rows = ci_exemption.parse_signature_rows

ID = "tests/test_dr_endpoints.py::TestDrDrill::test_restores_to_scratch"


def _f(failures: int, runs: int, *sigs: str) -> Failure:
    return Failure(rate=Rate(failures, runs), signatures=frozenset(sigs))


# ── the fail-closed parser ────────────────────────────────────────────────


def test_parser_rejects_a_stray_non_nodeid_line():
    """A bare `may` token must NOT enter the union (the measured artifact)."""
    parsed = parse_failed_ids(f"may\nFAILED {ID}\n")

    assert parsed.ids == [ID]
    assert "may" in parsed.rejected, "a stray token must be rejected AND counted"


def test_parser_rejects_a_failed_line_whose_payload_is_not_a_nodeid():
    """`FAILED may` is not a failure record — the payload is not a nodeid."""
    parsed = parse_failed_ids("FAILED may\n")

    assert parsed.ids == []
    assert parsed.rejected == ["FAILED may"]


def test_parser_is_fail_closed_when_nothing_parses():
    """An unreadable set must not present as an empty one."""
    parsed = parse_failed_ids("some prose\nanother line\n")

    assert parsed.ids == []
    assert parsed.ok is False, "zero parsed ids must not read as a valid empty set"
    assert len(parsed.rejected) == 2


def test_parser_accepts_both_FAILED_and_ERROR_and_dedupes():
    parsed = parse_failed_ids(f"FAILED {ID}\nERROR {ID}\n")

    assert parsed.ids == [ID], "one id, deduped"
    assert parsed.rejected == []


def test_stray_line_cannot_buy_an_exemption():
    """THE POINT OF THE PARSER RULE: junk must not weaken the gate.

    `may` must never end up in the set a PR is excused against.
    """
    parsed = parse_failed_ids("may\n")
    main_rates = {i: Rate(4, 4) for i in parsed.ids}

    decision = decide({ID: _f(4, 4, "AssertionError: x")}, main_rates,
                      main_signatures={ID: frozenset({"AssertionError: x"})},
                      k_pr=4)

    assert decision.any_blocked, "a junk union must not exempt anything"
    assert main_rates == {}, "the stray token bought no entry"


# ── the anchored record rule (#1396 mechanism A / tortoise #5194) ──────────
# A `FAILED` that does not START the line is prose, not a record. Both producers
# below were measured: the workflow echoes its own shell source, and a tool
# prints its own verdict. Reading the token after a bare `FAILED` DROPPED an
# English word, and a single drop marks the set CLIPPED / NOT COMPARABLE — which
# blocks every merge repo-wide in the vacuous branch, green PRs included.


def test_echoed_workflow_prose_with_a_bare_FAILED_is_not_a_record():
    """The measured `python-ci.yml` heartbeat comment must not drop tokens.

    These are the exact lines (run 36083467843, main 0824b850c): they yielded
    `may` and `lines`, which were DROPPED. The real nodeid must survive and the
    dropped set must be EMPTY.
    """
    capture = (
        "test (b)\tRun selected files\t2026-09-25T01:55:17.9136425Z "
        "# re-lists failures, so FAILED may double-count on the last tick;\n"
        "test (b)\tRun selected files\t2026-09-25T01:55:17.9148357Z "
        "# line log puts the FAILED lines ~2.4k lines back), so the tail\n"
        f"test (b)\tRun selected files\t2026-09-25T01:55:18.0000000Z FAILED {ID}\n"
    )
    parsed = parse_failed_ids(capture, raw_log=True)

    assert parsed.ids == [ID], "the real nodeid must still be extracted"
    assert parsed.rejected == [], (
        "prose is not a failure record; counting it as DROPPED marked the set "
        "CLIPPED and blocked the fleet (agent-infra #1396)"
    )
    assert parsed.ok


def test_a_tool_message_with_a_bare_FAILED_is_not_a_record():
    """agent-infra #1466: the VGATE extension's own verdict line, which blocked a
    green PR repo-wide. It previously yielded the id `(unparseable`.
    """
    capture = (
        "extension-tests / unit-test\tRun unit tests\t"
        "2026-09-25T00:00:00.0000000Z [verification-gate] "
        "\u274c Verifier FAILED (unparseable verdict): keep blocking, no merge\n"
    )
    parsed = parse_failed_ids(capture, raw_log=True)

    assert parsed.ids == []
    assert parsed.rejected == [], (
        "a tool's prose is not a dropped failure token — six of these made "
        "main's baseline CLIPPED and blocked every merge (#1396)"
    )


def test_pytest_progress_line_is_not_a_record_and_not_a_drop():
    """`<nodeid> FAILED [ 42%]` is the -v progress line, not the -r fE summary.

    It was never an id source (the token after FAILED was `[`), so skipping it
    loses nothing — but it must not be COUNTED as a drop either.
    """
    capture = f"test (b)\tRun selected files\t2026-09-25T00:00:00.0000000Z {ID} FAILED                                       [ 42%]\n"
    parsed = parse_failed_ids(capture, raw_log=True)

    assert parsed.ids == []
    assert parsed.rejected == []


def test_a_leading_FAILED_before_a_PROGRESS_FRAGMENT_is_skipped_not_dropped():
    """`FAILED [  2%]` is a progress bar in front of the record anchor, not a record.

    ⛔ THIS IS NOT A LOOSENING. A run log echoes pytest's progress output, and a
    leading `FAILED` can land in front of a bare percentage. That payload is not a
    malformed id — there is NO id on the line at all — so counting it as a drop
    marks the whole set CLIPPED, and a CLIPPED set is NOT COMPARABLE to a measured
    zero (#1319). The PR then cannot be certified however green it is, and every
    re-run RETRACTS the evidence (`<!-- admin-merge-retraction: … -->`) and fails
    the same way.

    Measured on tortoise #6917: `PR=0` failing tests, refused permanently by
    `PR=2 | main=0` drops whose only named token was `[  2%]`.

    ⚠️ `_SUMMARY_RE` must NOT be consulted first: its nodeid group is `.+?`, so it
    accepts `[  2%]` AS a nodeid and returns it. The first attempt at this fix put
    the check after the summary match, was unreachable, and silently did nothing.
    """
    parsed = parse_failed_ids("FAILED [  2%]\n", raw_log=True)

    assert parsed.ids == []
    assert parsed.rejected == [], "a progress bar is not a record, so not a drop"

    # The NARROWNESS that keeps it fail-closed: only an ENTIRELY bracketed
    # percentage qualifies. Anything else is still a malformed record -> DROPPED.
    for malformed in ("FAILED [ 47%] something-extra\n", "FAILED garbage\n"):
        p = parse_failed_ids(malformed, raw_log=True)
        assert p.ids == [], malformed
        assert p.rejected, f"{malformed!r} must still be a counted drop"
        assert p.ok is False


def test_a_leading_FAILED_with_a_non_nodeid_payload_is_still_counted():
    """The anchor narrows WHERE a record starts — it does not loosen what one
    needs. A malformed record at line start is still DROPPED and COUNTED, so the
    fix cannot fail open.
    """
    parsed = parse_failed_ids("FAILED may\n", raw_log=True)

    assert parsed.ids == []
    assert parsed.rejected == ["may"], "an anchored malformed record is still a drop"
    assert parsed.ok is False


def test_xdist_progress_line_recovers_the_nodeid():
    """pytest-xdist writes status BEFORE the nodeid (pytest 9.x terminal.py).

    `[gw0] [ 50%] FAILED <nodeid>` is a REAL identity and the pre-anchor parser
    recovered it. The anchor alone would have discarded it — a fail-open whenever
    the run's `-r` summary omits the failing category — so a nodeid that follows
    a NON-leading `FAILED`/`ERROR` is recovered, while prose is not.
    """
    capture = (
        "test (b)\tRun selected files\t2026-09-25T00:00:00.0000000Z "
        f"[gw0] [ 50%] FAILED {ID}\n"
    )
    parsed = parse_failed_ids(capture, raw_log=True)

    assert parsed.ids == [ID], "the xdist progress nodeid must be recovered"
    assert parsed.rejected == [], "recovery is not a drop"


def test_a_nonleading_FAILED_with_a_non_nodeid_payload_is_skipped():
    """The recovery half must not fire on prose: a mid-line `FAILED` followed by
    a word is skipped, never dropped. This is the pair to the xdist case.
    """
    capture = (
        "test (b)\tRun selected files\t2026-09-25T00:00:00.0000000Z "
        "# so FAILED may double-count on the last tick\n"
    )
    parsed = parse_failed_ids(capture, raw_log=True)

    assert parsed.ids == []
    assert parsed.rejected == [], "prose must not be recovered NOR counted"


def test_a_bare_leading_FAILED_is_a_blank_token_drop():
    """A leading `FAILED` as the LAST token is a truncated record: it must be a
    counted drop with blank token text — the path the shell renders as the
    `CLIPPED` evidence body (admin-merge.sh #1353).
    """
    parsed = parse_failed_ids("FAILED\n", raw_log=True)

    assert parsed.ids == []
    assert parsed.rejected == [""], "a truncated record is a drop with blank text"
    assert parsed.ok is False


def test_the_id_door_and_the_signature_door_name_the_same_spaced_param_id():
    """A pytest parameter id may contain SPACES (::test_x[chromium-Claude Desktop]).

    The id door must take the payload the same way the signature door does
    (`_SUMMARY_RE`, up to an optional ` - <detail>`), not the next whitespace
    field — otherwise the two doors name different ids, `main_signatures` misses
    and the rail blocks (module header: the shell and the decision can never
    disagree about the id universe).
    """
    spaced = "tests/test_x.py::test_y[chromium-Claude Desktop]"
    capture = f"FAILED {spaced} - AssertionError: boom\n"

    assert parse_failed_ids(capture, raw_log=True).ids == [spaced]
    assert spaced in parse_pr_failure_text(capture).ids, (
        "the signature door already names the full id — the id door must agree"
    )


def test_id_file_mode_does_not_recover_a_nonleading_nodeid():
    """`recover_nodeid` is a RAW-LOG concern: an id FILE carries records, so a
    non-leading field is a defect and is rejected, never scanned for a nodeid.
    """
    parsed = parse_failed_ids(f"note FAILED may, and later FAILED {ID}\n")

    assert parsed.ids == []
    assert parsed.rejected == [f"note FAILED may, and later FAILED {ID}"], (
        "id-file mode must not widen what an id file may contain"
    )


# ── E1 · presence-in-window immunity ──────────────────────────────────────


def test_E1_a_single_main_flake_does_not_grant_immunity():
    """One unrelated main failure must not excuse a PR that now breaks it.

    main failed it 1/8; the PR breaks it 8/8. Under a presence test ("it fails on
    main too") this was EXCUSED. Rate comparison must BLOCK it.
    """
    decision = decide(
        {ID: _f(8, 8, "AssertionError: boom")},
        {ID: Rate(1, 8)},
        main_signatures={ID: frozenset({"AssertionError: boom"})},
        k_pr=8,
    )

    assert decision.any_blocked
    assert not decision.exempt
    assert "materially higher" in decision.blocked[0].reason


# ── E2 · id-granularity immunity ──────────────────────────────────────────


def test_E2_same_id_different_failure_is_not_exempt():
    """A PR holding the RATE while breaking a DIFFERENT assertion must BLOCK.

    This is the case a rate comparison ALONE cannot catch: same id, same rate,
    different signature.
    """
    decision = decide(
        {ID: _f(4, 8, "AssertionError: the PR's new failure")},
        {ID: Rate(4, 8)},
        main_signatures={ID: frozenset({"ConnectionError: socket gone"})},
        k_pr=8,
    )

    assert decision.any_blocked
    assert "signature differs" in decision.blocked[0].reason


def test_E2_matching_signature_at_the_same_rate_is_exempt():
    """The complement: SAME signature and SAME rate IS the exemption."""
    decision = decide(
        {ID: _f(4, 8, "ConnectionError: socket gone")},
        {ID: Rate(4, 8)},
        main_signatures={ID: frozenset({"ConnectionError: socket gone"})},
        k_pr=8,
    )

    assert not decision.any_blocked
    assert len(decision.exempt) == 1


# ── E3 · rate-blindness ───────────────────────────────────────────────────


def test_E3_main_1_of_8_vs_pr_8_of_8_blocks():
    """The canonical counterexample, asserted directly."""
    decision = decide(
        {ID: _f(8, 8, "sg")}, {ID: Rate(1, 8)},
        main_signatures={ID: frozenset({"sg"})}, k_pr=8,
    )

    assert decision.any_blocked, "an 8x deterministic regression must not ship"


def test_E3_equivalent_rates_are_exempt():
    decision = decide(
        {ID: _f(3, 8, "sg")}, {ID: Rate(4, 8)},
        main_signatures={ID: frozenset({"sg"})}, k_pr=8,
    )

    assert not decision.any_blocked


def test_E3_small_k_cannot_excuse():
    """One main observation cannot establish a rate — fail closed."""
    decision = decide(
        {ID: _f(8, 8, "sg")}, {ID: Rate(1, 1)},
        main_signatures={ID: frozenset({"sg"})}, k_pr=8, min_runs=3,
    )

    assert decision.any_blocked
    assert any("insufficient evidence" in n for n in decision.notes)


# ── E3b · the TOTAL-failure residual (tortoise #3756 residual / #3762) ─────
#
# `rate_tolerance` is MULTIPLICATIVE, so its absolute width grows as main's rate
# rises. A PR that fails EVERY observed run therefore rode main's breakage into a
# green: `main 6/8` vs `PR 8/8` was EXEMPT (0.75 x 1.5 = 1.125 >= 1.0). This is
# the deferred residual Option B authorized as a follow-up (agent-infra #1209).
# The BLOCKING cases below RED if the guard is removed; the EXEMPTION cases alongside them are
# their negative controls (they RED if the guard is over-widened instead).


def test_E3b_a_total_pr_failure_is_not_bridged_by_the_tolerance():
    """The measured false PASS: `main 6/8` vs `PR 8/8` must BLOCK.

    MUTATION: delete the `pr_total and not main_total` guard -> the tolerance test
    admits 1.00 <= 0.75 x 1.5 and this assertion REDs — a DETERMINISTIC total
    regression must not ship on the tolerance.
    """
    decision = decide(
        {ID: _f(8, 8, "sg")}, {ID: Rate(6, 8)},
        main_signatures={ID: frozenset({"sg"})}, k_pr=8,
    )

    assert decision.any_blocked, "a deterministic total failure must not ship"
    assert not decision.exempt
    assert "TOTAL" in decision.blocked[0].reason


def test_E3b_a_total_pr_failure_is_not_bridged_at_main_two_of_three():
    """The exact number measured on #3762: `main 2/3` vs `PR 3/3` must BLOCK.

    MUTATION: same as above — without the guard `1.00 > 0.667 x 1.5` is False, so
    this reads as "rates equivalent" and is EXEMPT.
    """
    decision = decide(
        {ID: _f(3, 3, "sg")}, {ID: Rate(2, 3)},
        main_signatures={ID: frozenset({"sg"})}, k_pr=3,
    )

    assert decision.any_blocked
    assert not decision.exempt


def test_E3b_a_total_pr_failure_is_not_bridged_at_main_seven_of_eight():
    """The band edge: `main 7/8` (the highest non-total rate at k=8) vs `PR 8/8`.

    This pins the guard to the real predicate rather than a threshold someone
    might substitute later: a mis-fix such as `mr.rate < 0.8` leaves the 6/8 and
    2/3 cases BLOCKing while this one EXEMPTs. MUTATION: replace the guard with a
    rate-threshold form whose cutoff is BELOW the band edge (e.g. `mr.rate < 0.8`)
    -> this assertion REDs. (An over-blocking threshold at or above the edge is
    caught by the total-on-total exemption control below, not by this test.)
    """
    decision = decide(
        {ID: _f(8, 8, "sg")}, {ID: Rate(7, 8)},
        main_signatures={ID: frozenset({"sg"})}, k_pr=8,
    )

    assert decision.any_blocked
    assert not decision.exempt
    assert "TOTAL" in decision.blocked[0].reason


def test_E3b_a_total_pr_failure_IS_exempt_when_main_is_also_total():
    """The boundary that keeps the guard honest: total-on-total stays EXEMPT.

    The issue's own acceptance (§11) requires `main 4/4` vs `PR 4/4` to be
    permitted and RECORDED with both rates — refusing every saturated PR rate
    would be the wrong fix. MUTATION: widen the guard to `if pr_total:` -> this
    assertion REDs (the exemption disappears and main is blamed for nothing).
    """
    decision = decide(
        {ID: _f(4, 4, "sg")}, {ID: Rate(4, 4)},
        main_signatures={ID: frozenset({"sg"})}, k_pr=4,
    )

    assert not decision.any_blocked
    lines = decision.visible_exemptions()
    assert len(lines) == 1, "a permitted exemption must still be recorded"
    assert "4/4" in lines[0] and "k_pr=4" in lines[0]


def test_E3b_the_non_total_residual_is_unchanged():
    """Pin the SURVIVING authorized residual, so the guard is not over-read.

    `main 6/8` vs `PR 7/8` is a non-total rate inside the 1.5x band and stays
    EXEMPT. MUTATION: make the guard `pr.rate.rate >= mr.rate` (or any stricter
    comparison) -> this assertion REDs.
    """
    decision = decide(
        {ID: _f(7, 8, "sg")}, {ID: Rate(6, 8)},
        main_signatures={ID: frozenset({"sg"})}, k_pr=8,
    )

    assert not decision.any_blocked
    assert len(decision.exempt) == 1


def test_E3b_the_thin_pr_sample_path_is_untouched():
    """The #5250 floor still exempts a thin PR sample on attribution.

    MUTATION: move the TOTAL guard ABOVE the `k_pr < min_runs` branch -> the
    deliberate #5250 re-scope (a PR that merely inherited a red at 1/1) REDs, and
    the false-block #5237 was filed about returns.
    """
    decision = decide(
        {ID: _f(1, 1, "sg")}, {ID: Rate(3, 5)},
        main_signatures={ID: frozenset({"sg"})}, k_pr=1,
    )

    assert not decision.any_blocked
    assert len(decision.exempt) == 1
    assert "NOT measurable" in decision.exempt[0].reason


# ── #5250 · the PR-side sample floor ──────────────────────────────────────
#
# A PR gets ONE run per push, so its rate is a single observation and `1/1` is
# `100%` BY CONSTRUCTION. The rate comparison then blocks unconditionally
# (`1.00 > 0.60 × 1.5`) whenever main is red for a check the PR merely inherited
# — the rail unusable exactly when it is most needed (#5250; tortoise PR #5237).
# `min_runs` must floor BOTH sides: below it the RATE dimension is NOT-MEASURABLE
# and the decision falls back to the attribution question it has already answered.


def test_5250_a_single_sample_pr_rate_is_not_measurable_and_the_exemption_says_so():
    """THE defect: `k_pr=1` makes `pr_rate == 1.0` against a flaky main 3/5.

    With the PR sample below `min_runs` the rate is used NEITHER to exempt NOR to
    block; the exemption rests on signature + main presence. MUTATION: keep the
    rate comparison for a thin PR sample → this REDs (`1.00 > 0.90`). MUTATION:
    exempt silently → the `in lines[0]` assertions RED.
    """
    decision = decide(
        {ID: _f(1, 1, "sg")}, {ID: Rate(3, 5)},
        main_signatures={ID: frozenset({"sg"})}, k_pr=1,
    )

    assert not decision.any_blocked, "a 1/1 rate must not block by construction"
    lines = decision.visible_exemptions()
    assert len(lines) == 1, "the exemption must be recorded, never silent"
    assert "NOT measurable" in lines[0], lines[0]
    assert "signature + main presence" in lines[0], lines[0]
    assert "main 3/5" in lines[0], lines[0]
    assert "k_pr=1" in lines[0], lines[0]
    assert "5 run(s)" in lines[0], lines[0]


def test_5250_a_thin_pr_sample_does_not_exempt_a_disjoint_signature():
    """The fallback IS the attribution question — a different failure still BLOCKs.

    MUTATION: disable the signature gate (`if False:`) → this REDs (the thin sample
    would fall through to the rate floor and EXEMPT a failure main never had).
    """
    decision = decide(
        {ID: _f(1, 1, "sg-pr")}, {ID: Rate(3, 5)},
        main_signatures={ID: frozenset({"sg-main"})}, k_pr=1,
    )

    assert decision.any_blocked
    assert "signature differs" in decision.blocked[0].reason
    assert decision.visible_exemptions() == []


def test_5250_a_thin_pr_sample_does_not_exempt_an_id_main_never_failed():
    """Membership is required: an id absent from main's table is PR-unique.

    MASKING, stated so the mutation claim is accurate: with `main_signatures` keyed
    only by `other`, removing the `mr is None` gate makes the SIGNATURE gate
    intercept first (the missing main signature fails the overlap check), so the
    mutation does not surface as an exemption here — the reason assertion is what
    pins the membership gate. MUTATION: remove the `mr is None` membership block →
    the blocked reason changes → this REDs on the `"absent from main's failure set"`
    assertion. That wording is itself pinned (tortoise #7734): the reason must not
    claim main never MEASURED the file, which the failure-only baseline cannot know.
    """
    other = "tests/test_other.py::TestT::test_other"
    decision = decide(
        {ID: _f(1, 1, "sg")}, {other: Rate(3, 5)},
        main_signatures={other: frozenset({"sg"})}, k_pr=1,
    )

    assert decision.any_blocked
    assert "absent from main's failure set" in decision.blocked[0].reason
    assert "no main-side measurement" not in decision.blocked[0].reason
    # #7734: the reason must claim NEITHER un-measurability NOR novelty. The old text
    # asserted the first; asserting the second would be equally unsupported for the
    # non-nodeid families this branch also covers. Pin the honest clause positively.
    assert "NOT evidence of novelty" in decision.blocked[0].reason
    assert decision.blocked[0].blocked is True
    assert decision.visible_exemptions() == []


def test_5250_a_measured_pr_sample_still_compares_rates():
    """`k_pr >= min_runs` behaviour is UNCHANGED: a materially worse PR blocks.

    MUTATION: make the PR floor unconditional (`if True:`) → this REDs (the `3/3`
    sample is exempted instead of compared).
    """
    decision = decide(
        {ID: _f(3, 3, "sg")}, {ID: Rate(3, 5)},
        main_signatures={ID: frozenset({"sg"})}, k_pr=3,
    )

    assert decision.any_blocked
    assert "materially higher" in decision.blocked[0].reason


def test_5250_a_thin_pr_sample_does_not_bypass_the_zero_main_rate_guard():
    """`main 0/8` is NOT "measured red" — bypass 1a survives the fallback.

    MUTATION: exempt on main presence alone (drop `mr.rate > 0`) → this REDs and a
    PR failure main never had is excused by a single-sample PR rate.
    """
    decision = decide(
        {ID: _f(1, 1, "sg")}, {ID: Rate(0, 8)},
        main_signatures={ID: frozenset({"sg"})}, k_pr=1,
    )

    assert decision.any_blocked
    assert "materially higher" in decision.blocked[0].reason


def test_5250_an_undeclared_pr_sample_preserves_the_rate_comparison():
    """`k_pr=None` = the caller declared no PR sample; not a free exemption.

    The HISTORICAL comparison still runs, so a materially-worse PR blocks BY THE
    RATE COMPARISON — asserted on the reason, so a hard-block-on-`None` regression
    is distinguishable from the comparison this test is named for. The complement
    (equivalent rates are still exempt) is pinned by the test below.
    """
    decision = decide(
        {ID: _f(1, 1, "sg")}, {ID: Rate(3, 5)},
        main_signatures={ID: frozenset({"sg"})},
    )

    assert decision.any_blocked
    assert "materially higher" in decision.blocked[0].reason
    assert decision.visible_exemptions() == []


def test_5250_an_undeclared_pr_sample_can_still_exempt_on_the_rates():
    """The complement: with `k_pr=None` the rate comparison can still EXEMPT.

    Asserted on the RECORDED REASON, so the #5250 fallback's "NOT measurable" line
    cannot satisfy it: routing `k_pr is None` through the PR-floor branch would RED
    here. MUTATION: hard-block when `k_pr is None` (add it to the rate comparison's
    condition) → this REDs; the sibling above names the opposite mutation.
    """
    decision = decide(
        {ID: _f(3, 8, "sg")}, {ID: Rate(4, 8)},
        main_signatures={ID: frozenset({"sg"})},
    )

    lines = decision.visible_exemptions()
    assert not decision.any_blocked
    assert len(lines) == 1
    assert "rates equivalent" in lines[0], lines[0]


def test_5250_a_thin_pr_sample_does_not_rescue_a_thin_main_row():
    """The MAIN floor is checked BEFORE the PR floor: a thin PR sample must not
    exempt a single-observation main row.

    Both sides thin is the NORMAL production shape (`k_pr = max(row.runs)` is 1 for
    a head tested once). If the two floors were collapsed or reordered so the
    PR-side NOT-MEASURABLE fallback could decide first, `main 1/1` would be exempted
    off an unmeasurable main rate — bypass 1b as a false PASS. MUTATION: make the
    main floor skip when `k_pr < min_runs` → this REDs. MUTATION: reorder the floors
    → same.
    """
    decision = decide(
        {ID: _f(1, 1, "sg")}, {ID: Rate(1, 1)},
        main_signatures={ID: frozenset({"sg"})}, k_pr=1,
    )

    assert decision.any_blocked
    assert any("insufficient evidence" in n for n in decision.notes)
    assert decision.visible_exemptions() == []


def test_5250_a_thin_pr_sample_does_not_preempt_the_rotating_identity_gate():
    """The UNATTRIBUTABLE (rotating) gate runs BEFORE the PR floor — even when thin.

    Main has a WELL-MEASURED, signature-matching row for the id, so every other gate
    would let a thin PR sample exempt; the rotating identity must still win. The
    existing E5 test calls ``decide`` without ``k_pr`` (=None), so it never exercises
    the interaction. MUTATION: hoist the PR-floor block above the rotating check →
    this REDs (an UNATTRIBUTABLE id is EXEMPTed off a thin sample).
    """
    other = "tests/test_dr_endpoints.py::TestDrDrill::test_some_other"
    rotating = detect_rotating_identity([frozenset({ID}), frozenset({other})])
    decision = decide(
        {ID: _f(1, 1, "sg")}, {ID: Rate(3, 5)},
        main_signatures={ID: frozenset({"sg"})},
        rotating=rotating, k_pr=1,
    )

    assert [v.nodeid for v in decision.unattributable] == [ID]
    assert decision.blocked == []
    assert decision.visible_exemptions() == []


def test_5250_a_zero_declared_sample_is_not_an_exemption():
    """`k_pr=0` is not "thin": it is EMPTY, and it must not take the fallback.

    A `k_pr` of 0 would satisfy `< min_runs` while the caller has already been told
    "pr sample empty — treating every failure as PR-side". The two must not
    disagree. MUTATION: `k_pr < min_runs` without the lower bound → this REDs (the
    row is exempted off no PR sample at all).
    """
    decision = decide(
        {ID: _f(1, 1, "sg")}, {ID: Rate(3, 5)},
        main_signatures={ID: frozenset({"sg"})}, k_pr=0,
    )

    assert decision.any_blocked
    assert any("pr sample empty" in n for n in decision.notes)
    assert decision.visible_exemptions() == []


def test_5250_a_thin_pr_sample_exempts_on_attribution_at_a_low_main_rate():
    """The #5250 boundary, stated: below the PR floor the RATE is not consulted.

    The PR is red once (`1/1`) and main is measured red only `1/8`. The rate
    comparison would block (`1.00 > 0.15`) — and did, BY CONSTRUCTION, which is the
    defect this change removes. The exemption rests on the attribution question the
    issue authorizes (id present, signature matching, main's OWN row >= `min_runs`)
    and the verdict says the rate was not measurable. This is the deliberate,
    owner-authorized re-scoping of the E1/E3 classes to `k_pr >= min_runs`; it is
    pinned so the boundary is asserted, not only documented.
    """
    decision = decide(
        {ID: _f(1, 1, "sg")}, {ID: Rate(1, 8)},
        main_signatures={ID: frozenset({"sg"})}, k_pr=1,
    )

    lines = decision.visible_exemptions()
    assert not decision.any_blocked
    assert len(lines) == 1
    assert "NOT measurable" in lines[0], lines[0]


# ── E4 · the exemption must be VISIBLE ────────────────────────────────────


def test_E4_an_exemption_is_recorded_with_both_rates():
    """A green with no exemption line FAILS this test, not passes it."""
    decision = decide(
        {ID: _f(4, 8, "sg")}, {ID: Rate(4, 8)},
        main_signatures={ID: frozenset({"sg"})}, k_pr=8,
    )

    lines = decision.visible_exemptions()
    assert len(lines) == 1, "an exemption must be recorded, never silent"
    assert lines[0].startswith("EXEMPT:")
    assert "4/8" in lines[0], "the exemption must carry the measured rates"
    assert "8 run(s)" in lines[0], "the exemption must carry the main SAMPLE SIZE"
    assert "k_pr=8" in lines[0], "the exemption must carry the PR sample size"
    assert lines[0] in decision.report()


# ── window-boundary · in the ACCEPTANCE, not the threat surface ───────────


def test_window_boundary_is_no_longer_a_distinction():
    """A main-side red at ANY position is exempt — there is no window to miss.

    Previously a red outside the sampled window was invisible BY CONSTRUCTION and
    the failure read as PR-unique. With a re-measurement the position is not an
    input at all: only the measured rate is. This case is in the acceptance
    precisely because it is fixed as a CONSEQUENCE of the effect change.
    """
    decision = decide(
        {ID: _f(4, 10, "sg")}, {ID: Rate(4, 10)},
        main_signatures={ID: frozenset({"sg"})}, k_pr=10,
    )

    assert not decision.any_blocked, "no window exists to be outside of"
    assert "Window" not in decision.report() and "position" not in decision.report()


def test_an_id_main_never_failed_is_always_pr_unique():
    decision = decide(
        {ID: _f(1, 10, "sg")}, {}, k_pr=10,
    )

    assert decision.any_blocked
    assert decision.blocked[0].blocked is True
    assert "absent from main's failure set" in decision.blocked[0].reason


# ── verdict-stability · the ACCEPTANCE test ───────────────────────────────


def test_verdict_stability_same_input_twice_same_verdict():
    """THE acceptance: a verdict that changes on re-evaluation is not a verdict.

    This single test catches every instance of the family found so far — B3's case
    cleared on the rail's retry, and mine blocked three times, with the SAME
    relationship to main in both. Sampling alignment decided the outcome.
    """
    pr = {
        ID: _f(8, 8, "sg"),
        "tests/test_other.py::test_b": _f(4, 8, "sg2"),
    }
    main = {ID: Rate(1, 8), "tests/test_other.py::test_b": Rate(4, 8)}
    sigs = {ID: frozenset({"sg"}), "tests/test_other.py::test_b": frozenset({"sg2"})}

    first = decide(pr, main, main_signatures=sigs, k_pr=8)
    second = decide(pr, main, main_signatures=sigs, k_pr=8)

    assert first.report() == second.report(), "the verdict must not depend on the draw"
    assert [v.nodeid for v in first.blocked] == [v.nodeid for v in second.blocked]


def test_verdict_stability_across_a_wider_sample():
    """More evidence changes the MEASUREMENT, never the RULE for the same data."""
    pr = {ID: _f(8, 8, "sg")}
    sigs = {ID: frozenset({"sg"})}

    # GENUINELY wider: the same RATE (0.125) measured over 8 runs vs 32. The two
    # calls must differ in their SAMPLE and agree in their VERDICT — otherwise this
    # test cannot fail and proves nothing.
    narrow = decide(pr, {ID: Rate(1, 8)}, main_signatures=sigs, k_pr=8)
    wide = decide(pr, {ID: Rate(4, 32)}, main_signatures=sigs, k_pr=8)

    assert narrow.any_blocked == wide.any_blocked, (
        "more evidence must change the measurement, never the rule")
    assert narrow.report() != wide.report(), (
        "the reports MUST differ — otherwise the two calls are the same input and "
        "this test is tautological")


# ── substrate-misfire · the fix must be correct when the substrate lies ───


def test_substrate_misfire_does_not_launder_a_pr_caused_failure():
    """Flaky main AND a genuinely worse PR must still BLOCK.

    The fix must be correct WHEN THE SUBSTRATE LIES, not depend on it being
    healthy. Here main is flaky at 2/10 and the PR is 10/10.
    """
    decision = decide(
        {ID: _f(10, 10, "sg")}, {ID: Rate(2, 10)},
        main_signatures={ID: frozenset({"sg"})}, k_pr=10,
    )

    assert decision.any_blocked


# --------------------------------------------------------------------------
# The consumer: reading `ci-failure-set.sh --main-union-rates` (#3756)
# --------------------------------------------------------------------------


def test_parse_rates_reads_the_emitted_wire_format():
    """`<nodeid>\t<failures>\t<runs>` — exactly what the shell mode writes."""
    wire = "tests/a.py::T::t1\t8\t8\ntests/b.py::T::t2\t1\t8\n"
    r = parse_rates(wire)
    assert r.rejected == []
    assert r.runs == 8
    assert r.rates["tests/a.py::T::t1"] == Rate(8, 8)
    assert r.rates["tests/b.py::T::t2"] == Rate(1, 8)


def test_parse_rates_rejects_a_vacuous_run_count():
    """`0/0` must not read as "main never fails this".

    `Rate(0, 0).rate` is `0.0` — a zero-evidence pass. The line is rejected rather
    than trusted, and the id then has NO rate, which fails closed (no exemption).
    """
    r = parse_rates("tests/a.py::T::t1\t0\t0\n")
    assert r.rates == {}
    assert r.rejected == ["tests/a.py::T::t1\t0\t0"]
    assert r.runs == 0


def test_parse_rates_rejects_malformed_and_impossible_lines():
    r = parse_rates(
        "tests/a.py::T::t1\t3\n"              # too few fields
        "tests/a.py::T::t2\t3\t8\textra\n"  # too many
        "FAILED tests/a.py::T::t3\n"           # a union line, not a rate line
        "tests/a.py::T::t4\tx\t8\n"          # non-numeric
        "tests/a.py::T::t5\t9\t8\n"          # failures > runs
    )
    assert r.rates == {}
    assert len(r.rejected) == 5


def test_E3_via_the_real_wire_format_blocks_a_deterministic_regression():
    """The live case, driven through the format the shell actually emits.

    Main's own table says it failed the id in 1 of 8 runs; the PR fails it 8 of 8
    with the SAME signature. A presence test ("it fails on main too") exempts this.
    The rate comparison must not: an eight-fold jump is a regression the PR
    introduced, and the fix that matters is the one that gets this right.
    """
    main = parse_rates("tests/a.py::T::t1\t1\t8\n")
    pr = {"tests/a.py::T::t1": Failure(rate=Rate(8, 8), signatures=frozenset({"sg"}))}
    decision = decide(
        pr, main.rates,
        main_signatures={"tests/a.py::T::t1": frozenset({"sg"})},
        k_pr=8, rate_tolerance=1.5,
    )
    assert [v.nodeid for v in decision.blocked] == ["tests/a.py::T::t1"]
    assert decision.visible_exemptions() == []
    assert "rates" in decision.report().lower() or "BLOCK" in decision.report()


# ── #3686 · a path-VALUED PARAMETER must survive BOTH doors ────────────────
# `_NODEID_RE` admitted `/` in the `path` group and NOT in the parameter space,
# so `parse_rates` (main's table) silently dropped a row that
# `parse_failure_rows` (the PR's table) accepted. The consequence is not a
# mis-grade, it is a permanent BLOCK: the id has a PR failure and no main rate,
# which is `decide`'s "absent from main's failure set … not exempt" path.
#
# MEASURED 2026-11-07 on tortoise PR #11362 (run 42340742360): six ids blocked,
# every one of this shape, each with a REAL main row printed in the same verdict
# as `NOTE  : rejected main rate row: …[tools/cache_evict.py]\t3\t26`, while the
# same ids were failing on main's own run 42320870743. The chain that matters:
# `tests/test_entry_point_python_guard.py` parametrizes over `tools/**/*.py`, so
# an ENTIRE FILE of the census can never be exempted — and while main is red with
# several independent classes, no repair PR that fixes only some of them can be
# certified. That is a deadlock, not an over-block.


#: Real ids from the suite that REPORTED #3686, copied unchanged from `gh issue
#: view 3686 --comments` (which carries each parameter verbatim): four
#: `tools/**/*.py` census ids — `cache_evict.py`, `gen_placement_table.py`,
#: `batch_open.py`, `test_design_map_check.py` — and one `tests/test_pages_bindings.py`
#: argv id whose parameter is `argv14-at the EDGE`. ⛔ NOT "five `tools/**/*.py`
#: census ids" (review cycle 5, P2): the fifth is an argv census in another FILE,
#: so the old sentence contradicted its own list.
#:
#: The next five are SHAPE VECTORS, and they are here for a shape and one
#: character, not for "characters no shipped id exercises" — that wording was
#: false for four of the five (review cycle 5, P2): an uppercase letter, a `-` and
#: an `_` are already in the attested ids, and `[cache_evict]` adds NOTHING to the
#: class. What they genuinely add is a CLASS SEGMENT (`TestK::test_param`) and
#: `:`, the one parameter character the attested ids do not carry — the rest
#: restate coverage so a narrowing of `rest` still has to face the parameter
#: punctuation #3686 was not reported for.
#:
#: ⛔ TWO OF THE FIVE REAL IDS WERE NOT ATTESTED (review cycle 2, P2).
#: `…[tools/longmem_eval/run.py]` and `tests/test_ci_selection.py::test_surface[…]`
#: appeared in NONE of #3686's measured blocks, and `test_ci_selection.py` defines
#: no `test_surface` at all — so a nodeid naming it is not one any suite can
#: print. They are replaced with two ids the issue record DOES carry, so
#: "copied verbatim" is true of all five.
#:
#: ⛔ INCLUDING SPACE (#3686 second door). `[argv14-at the EDGE]` is a real id
#: from a shipped suite and it was STILL dropped by both Python doors after `/`
#: was fixed; a corpus that only carries `/` would have called that green.
_PARAM_SPACE_CORPUS = (
    "tests/test_entry_point_python_guard.py::test_entry_point_guards_the_interpreter_before_its_imports[tools/cache_evict.py]",
    "tests/test_entry_point_python_guard.py::test_guard_refuses_an_old_interpreter_and_passes_the_floor[tools/gen_placement_table.py]",
    "tests/test_entry_point_python_guard.py::test_entry_point_guards_the_interpreter_before_its_imports[tools/batch_open.py]",
    "tests/test_entry_point_python_guard.py::test_entry_point_guards_the_interpreter_before_its_imports[tools/test_design_map_check.py]",
    "tests/test_pages_bindings.py::test_the_indexnow_gate_fails_for_each_broken_surface[argv14-at the EDGE]",
    "tests/e2e/test_x.py::test_a[chromium-Claude Desktop]",
    "tests/test_a.py::test_param[a/b:c-d.e]",
    "tests/test_a.py::test_param[cache_evict]",
    "tests/test_a.py::TestK::test_param[x]-",
    "tests/test_a.py::TestK::test_param",
)


#: The real id the SECOND door (#3686 follow-up) was measured on: a parameter
#: carrying a SPACE. `parse_rates` could not represent it at all — `_RATES_RE`'s
#: nodeid group was `\S+`, so the row `ci-failure-set.sh` emits never reached
#: :func:`is_failure_key` and read as PR-unique forever.
_SPACE_PARAM_ID = (
    "tests/test_pages_bindings.py::test_the_indexnow_gate_fails_for_each_broken_surface[argv14-at the EDGE]"
)


def test_a_path_PARAMETRIZED_nodeid_survives_BOTH_doors():
    """THE #3686 INVARIANT: the two predicates must agree on this corpus.

    `is_failure_key` gates MAIN's rate table and `is_failure_key_loose` gates the
    PR's failure table. If the strict form rejects what the loose form accepts,
    main's row vanishes and the failure is unexemptible forever — the exact
    asymmetry `is_failure_key`'s docstring forbids.
    """
    disagreements = [k for k in _PARAM_SPACE_CORPUS if not is_failure_key(k)]
    assert not disagreements, (
        "`is_failure_key` rejects id(s) the PR-side parser ACCEPTS, so main's "
        "rate row for them is dropped and every such failure reads as "
        f"PR-unique forever (#3686): {disagreements}"
    )
    # The loose form must also accept this corpus — the point is AGREEMENT, and
    # asserting only the strict side would pass a narrowing of the loose one.
    loose_disagreements = [k for k in _PARAM_SPACE_CORPUS if not is_failure_key_loose(k)]
    assert not loose_disagreements, (
        f"`is_failure_key_loose` rejects corpus id(s): {loose_disagreements}"
    )


def test_the_STRICT_form_stays_NARROWER_than_the_LOOSE_one():
    """⛔ AGREEMENT IS A CLAIM ABOUT A CORPUS, NOT A LICENCE TO COLLAPSE THE SPLIT.

    The obvious way to "close the class completely" is `rest -> [^\t]+`, i.e. make
    `_NODEID_RE` identical to `_NODEID_LOOSE_RE`. Nothing reddened under it (measured
    on this branch AND on `origin/main`, so it is not a gap this change introduced) —
    yet the code states the narrowness as load-bearing twice: the strict form gates
    MAIN's rate table, so a character it admits becomes an id that can PURCHASE AN
    EXEMPTION, and the pytest parameter space is open-ended. That is why the loop above
    covers `/` and space rather than every character, and why the split must survive a
    future lane taking the tempting shortcut named in #3686's own scoping artifact.

    ⛔ THIS PINS THE DIRECTION, NOT A CLOSURE CLAIM. An earlier version of this
    docstring justified the split with "an id carrying parameter punctuation
    neither our suites nor #3686 produce" — FALSE, and measurably so: collecting
    this repo's shipped suites leaves 10 collected ids the strict form rejects and
    the loose one accepts, 3 of them in `scripts/test_pr_doctor.py` (`[+12]`, and
    two carrying `,`) and 7 in
    `test_no_runner_or_hook_wrapper_is_ever_an_identity` (`#` and `'`). Those ids
    are permanently BLOCKed — the deadlock #3686 reported is STILL LIVE for them,
    and #3686 closed only for `/` and space, so the remainder is tracked separately
    as agent-infra#3691. `test_the_OPEN_residual_parameter_punctuation_still_DEADLOCKS`
    pins that consequence so no lane can read this split as the end of the work.

    What the loop below asserts is what the predicates must keep doing: an id
    carrying punctuation the strict form does not admit is rejected by it and
    accepted by the loose one — so deleting the narrowness reddens HERE, by name,
    instead of shipping silently (measured: collapsing `rest` to `[^\t]+` reds
    this test and the residual leg below, which notices that closure) — while the
    characters this change really did add to the strict class are accepted by BOTH
    sides.
    """
    for loose_only in (
        # a comma: pytest allows it, and this repo's own suites really print it
        "tests/test_a.py::t[a,b]",
        # braces: the ONLY shape-only vector here — no suite in this repo emits one
        "tests/test_a.py::t[a{b}]",
        # a quote: produced by the wrapper annotations (…Bash exited with code '1'.)
        "tests/test_a.py::t[a'b]",
    ):
        assert not is_failure_key(loose_only), (
            f"the STRICT form ADMITTED {loose_only!r} — `_NODEID_RE` has been widened "
            "to (or past) the loose form, so main's rate table would now key ids that "
            "can purchase an exemption (#3686)"
        )
        assert is_failure_key_loose(loose_only), loose_only

    # …and the two DO agree on the characters this change added, so the split is
    # narrow where it must be and equal where it must be. That pair is the whole claim.
    for shared in _PARAM_SPACE_CORPUS:
        assert is_failure_key(shared) and is_failure_key_loose(shared), shared


#: ⛔ THE MEASURED **OPEN** REMAINDER OF #3686 — a pin on a HOLE, not a virtue.
#: Tracked as agent-infra#3691 (whose scope is the whole residual class);
#: #3686 itself closed for `/` and space only, and the space class is closed HERE.
#:
#: Every id below was COLLECTED from this repo's shipped suites (``pytest tests/
#: scripts/test_pr_doctor.py --collect-only``), never invented, and every one is
#: accepted by the PR-side predicate and rejected by the strict one. These three
#: plus 7 siblings (the third ``scripts/test_pr_doctor.py`` id above and 6 more
#: wrapper annotations) are the measured 10; 9 further ids live under
#: ``tests/fixtures/``, which no CI job collects.
_STRICT_FORM_RESIDUAL_IDS = (
    # a `+` — and `ci.yml`'s `test` job runs this file
    "scripts/test_pr_doctor.py::test_capacity_rejects_a_bad_value_and_uses_the_default[+12]",
    # a `,` plus spaces in ONE parameter value
    "scripts/test_pr_doctor.py::test_dispatch_returns_promptly_whatever_the_worker_does"
    "[sleeps, then writes to stdout and stderr]",
    # a `#`, a `'`, parentheses and a `.` — a real @pytest.mark.parametrize value
    "tests/test_ci_exemption.py::test_no_runner_or_hook_wrapper_is_ever_an_identity"
    "[##[error]Bash exited with code '1'.]",
)


def test_the_OPEN_residual_parameter_punctuation_still_DEADLOCKS():
    """⛔ THIS LEG PINS A DEFECT THAT IS STILL THERE. DELETE IT WHEN #3691 CLOSES.

    The strict form gates MAIN's rate table and still does not admit `+ , ' # @`,
    so for an id carrying one of them main's row is dropped, the PR-side failure
    reads PR-unique, and `decide` BLOCKS it forever — #3686's reported symptom
    with the operator-facing sentences produced here rather than quoted from the
    issue. The pin exists for ONE reason: the direction leg above used to justify
    the split by asserting our suites produce no such id, which was false and
    would have taught the next lane that the class was closed.

    So this leg reds in BOTH directions it must:

    * a lane WIDENING `rest` to admit one of these characters → the
      `not is_failure_key` assertion below fails, which is agent-infra#3691 being
      CLOSED: delete this test and the "NOT THE WHOLE PARAMETER SPACE" paragraph
      in `_NODEID_RE`'s comment, and record the closure on #3691;
    * a lane NARROWING the strict form further, or re-opening the `_RATES_RE` door
      → `main.rejected` no longer holds the row, so the deadlock these ids pin has
      moved and the measurement here is stale.

    MUTATION: add `+` to `_NODEID_RE`'s `rest` class → the `[+12]` id stops being
    blocked and this leg reds on the `not is_failure_key` assertion (measured:
    `1 failed, 229 passed`).
    """
    for nodeid in _STRICT_FORM_RESIDUAL_IDS:
        assert is_failure_key_loose(nodeid), nodeid
        assert not is_failure_key(nodeid), (
            f"{nodeid!r} is no longer a strict-form residual — `_NODEID_RE` has "
            "been widened. If that was deliberate, DELETE this leg and the "
            "residual paragraph in its comment, and record the closure on #3691"
        )
        row = f"{nodeid}\t3\t26"
        main = parse_rates(f"{row}\n")
        assert main.rejected == [row], (
            "main's row for this id is no longer REJECTED, so the deadlock this "
            f"leg pins has moved: rates={main.rates!r}"
        )
        pr = parse_failure_rows(f"{row}\tsg-residual\n").failures
        assert nodeid in pr, (
            "the PR-side parser dropped the row, so this leg would be vacuous"
        )
        decision = decide(
            pr, main.rates, main_signatures={}, k_pr=26, rate_tolerance=1.5
        )
        assert [v.nodeid for v in decision.blocked] == [nodeid], (
            "the residual is no longer BLOCKED, so #3686 may have closed for "
            f"these ids: exempt={[v.nodeid for v in decision.exempt]}"
        )
        assert decision.blocked[0].line.startswith("BLOCK : "), (
            "the operator-facing sentence changed shape, so the claim this leg "
            "pins — a rejected main rate row beside an absent-from-failure-set "
            "BLOCK — may no longer be what a lane reads: "
            + decision.blocked[0].line
        )


def test_a_path_PARAMETRIZED_main_row_becomes_a_MEASURED_rate():
    """The row must survive `parse_rates`, not merely the shape predicate.

    The shape check is one gate inside the parser; this drives the WIRE format
    the shell emits, so a second rejection on the parse path cannot hide behind a
    green predicate.
    """
    nodeid = _PARAM_SPACE_CORPUS[0]
    r = parse_rates(f"{nodeid}\t3\t26\n")
    assert r.rejected == [], (
        f"parse_rates DROPPED main's row for a path-parametrized id (#3686): {r.rejected}"
    )
    assert r.rates[nodeid] == Rate(3, 26)


def test_a_path_PARAMETRIZED_failure_is_EXEMPT_not_permanently_BLOCKED():
    """End to end: main red 3/26 on the id, the PR red 3/26 with the same sig.

    This is the shape that deadlocked 2026-11-07. With the parameter space
    repaired, `decide` must EXEMPT it — the same verdict any other main-red id
    gets. Asserting only the parser would leave the verdict's own path unpinned.
    """
    nodeid = _PARAM_SPACE_CORPUS[0]
    sig = "sg-3686"
    main = parse_rates(f"{nodeid}\t3\t26\n")
    pr = parse_failure_rows(f"{nodeid}\t3\t26\t{sig}\n").failures
    assert pr, "the PR-side parser dropped the row, so this leg would be vacuous"
    decision = decide(
        pr,
        main.rates,
        main_signatures={nodeid: frozenset({sig})},
        k_pr=26,
        rate_tolerance=1.5,
    )
    assert [v.nodeid for v in decision.blocked] == [], (
        "a path-parametrized id main already fails is still BLOCKED — the "
        f"#3686 deadlock: {[v.line for v in decision.blocked]}"
    )
    assert nodeid in {v.nodeid for v in decision.exempt}, (
        "the id was neither blocked nor exempted, so the verdict never saw it"
    )


def test_a_SPACE_PARAMETRIZED_main_row_becomes_a_MEASURED_rate():
    r"""The SECOND door (#3686): `_RATES_RE`'s `\S+` could not carry a space.

    This is a different gate from the shape predicate: the wire format itself
    rejected the row, so widening `_NODEID_RE` alone left the id dropped. The tab
    is the field delimiter — `_SIG_ROW_RE` already delimits that way — so the
    nodeid group must be `[^\t]+`.

    MUTATION: restore `(?P<nodeid>\S+)` → `parse_rates` rejects the row, so the
    `r.rejected == []` assertion below fails FIRST (measured — `r.rates` is never
    reached), because a dropped main-side row is exactly the permanent-BLOCK
    mechanism this issue names.
    """
    r = parse_rates(f"{_SPACE_PARAM_ID}\t3\t26\n")

    assert r.rejected == [], (
        "parse_rates DROPPED main's row for a space-parametrized id (#3686): "
        f"{r.rejected}"
    )
    assert r.rates[_SPACE_PARAM_ID] == Rate(3, 26)


def test_a_SPACE_PARAMETRIZED_failure_is_EXEMPT_not_permanently_BLOCKED():
    """End to end through `decide` for the space door, mirroring the `/` leg.

    Asserting the parser alone would leave the verdict's own path unpinned, and
    the verdict is the thing that BLOCKS a PR forever.
    """
    sig = "sg-3686-space"
    main = parse_rates(f"{_SPACE_PARAM_ID}\t3\t26\n")
    pr = parse_failure_rows(f"{_SPACE_PARAM_ID}\t3\t26\t{sig}\n").failures
    assert pr, "the PR-side parser dropped the row, so this leg would be vacuous"
    decision = decide(
        pr,
        main.rates,
        main_signatures={_SPACE_PARAM_ID: frozenset({sig})},
        k_pr=26,
        rate_tolerance=1.5,
    )
    assert [v.nodeid for v in decision.blocked] == [], (
        "a space-parametrized id main already fails is still BLOCKED — the "
        f"#3686 deadlock: {[v.line for v in decision.blocked]}"
    )
    assert _SPACE_PARAM_ID in {v.nodeid for v in decision.exempt}, (
        "the id was neither blocked nor exempted, so the verdict never saw it"
    )


def test_a_SPACE_PARAMETRIZED_ROTATING_identity_is_UNATTRIBUTABLE_not_EXEMPT():
    r"""⛔ THE FAIL-OPEN THIS CHANGE COULD HAVE OPENED (#3686 second door, P1).

    Un-blocking a space-parametrized id is only safe if the E5 rotating-identity
    guard can still SEE it. The per-run wire format used to be space-joined, so a
    spacey id was shredded into fragments: the real id appeared in NO run set,
    `detect_rotating_identity` could not see it, and `decide` EXEMPTED an identity
    that provably MOVED between runs — the one class the rail states may never
    merge. Un-blocking without this is a silent exemption, i.e. strictly worse
    than the refusal it replaced.

    MUTATION: restore `raw.split()` in `parse_rotation_runs` → both ids shred into
    fragments, and this test fails at the FIRST assertion below (`any(moved_b in s
    …)`) — the shredding is caught before the verdict is even reached, so the
    message names the reader, not `unattributable`.
    """
    moved_a = "tests/test_x.py::TestK::test_a[argv7-at the EDGE]"
    moved_b = "tests/test_x.py::TestK::test_a[argv14-at the EDGE]"
    stable = "tests/other.py::test_y"

    # The producer's wire format: one line per failing run, ids TAB-joined.
    runs = parse_rotation_runs(f"{stable}\t{moved_a}\n{stable}\t{moved_b}\n")
    assert any(moved_b in s for s in runs), (
        "the per-run reader SHREDDED a space-parametrized id, so E5 is blind to "
        f"it: {runs}"
    )

    rotating = detect_rotating_identity(runs)
    assert moved_b in rotating.get("tests/test_x.py::TestK", frozenset())

    sig = "sg-3686-rotate"
    main = parse_rates(f"{moved_b}\t3\t26\n")
    pr = parse_failure_rows(f"{moved_b}\t3\t26\t{sig}\n").failures
    decision = decide(
        pr,
        main.rates,
        main_signatures={moved_b: frozenset({sig})},
        rotating=rotating,
        k_pr=26,
        rate_tolerance=1.5,
    )

    assert [v.nodeid for v in decision.unattributable] == [moved_b], (
        "a MOVING identity was not classified UNATTRIBUTABLE: "
        f"{decision.report()}"
    )
    assert moved_b not in {v.nodeid for v in decision.exempt}, (
        "a rotating identity on a space-parametrized id was EXEMPTED — the "
        "fail-open #3686's second door opened in the E5 guard"
    )


def test_a_LEGACY_TAB_FREE_rotation_line_cannot_license_a_spacey_EXEMPT():
    r"""⛔ THE FALLBACK'S VERDICT FLIP — the P1 review cycle 6 measured.

    Keeping the tab-free parse was justified as "old input keeps meaning what it
    always meant". It does not: the PARSE is the same, the VERDICT is not. Before
    #3686 a spacey id was BLOCKED — through the #3686 ASYMMETRY (the PR door
    admitted it, MAIN's rate door dropped its row, so it had no rate and `decide`
    refused it), NOT through both doors agreeing — after it the id
    is representable on the rate side, so a tab-free per-run line — which shreds
    the id and leaves E5 structurally blind to it — would EXEMPT an identity that
    may have MOVED, the one class the rail may never merge.

    `RotationRuns.has_legacy_lines` is how the reader says so, and `decide`
    refuses to exempt a whitespace-carrying id on that evidence. The contrast leg
    below is the proof the arm keys on the FORM and not on the id: the SAME id on
    TAB-form evidence is exempted normally.

    MUTATION: drop the `rotation_legacy` arm from `decide` → this id is EXEMPTED
    and the first assertion reddens.
    """
    moved = "tests/test_x.py::TestK::test_a[argv14-at the EDGE]"
    sig = "sg-3686-legacy"
    main = parse_rates(f"{moved}\t3\t26\n")
    pr = parse_failure_rows(f"{moved}\t3\t26\t{sig}\n").failures

    # The pre-#3686 producer's line: no tab, so the spacey id is shredded.
    legacy = parse_rotation_runs("tests/other.py::test_y\n")
    assert legacy.has_legacy_lines and not legacy.tab_lines, (
        "the reader did not record the TAB-FREE form, so `decide` cannot refuse "
        f"to exempt on it: tab={legacy.tab_lines} legacy={legacy.legacy_lines}"
    )
    guarded = decide(
        pr, main.rates,
        main_signatures={moved: frozenset({sig})},
        rotating=detect_rotating_identity(legacy),
        k_pr=26,
        rotation_legacy=legacy.has_legacy_lines,
    )
    assert [v.nodeid for v in guarded.exempt] == [], (
        "an id containing a space was EXEMPTED on TAB-FREE per-run evidence that "
        "cannot represent it — a moving identity is invisible there, which is the "
        f"fail-open this arm exists to refuse:\n{guarded.report()}"
    )
    assert [v.nodeid for v in guarded.unattributable] == [moved], guarded.report()

    # CONTRAST — the same id, TAB-form evidence: exempted, so the arm is not a
    # blanket refusal of spacey ids (which would be the over-block direction).
    tab = parse_rotation_runs("tests/other.py::test_y\t")
    assert not tab.has_legacy_lines and tab.tab_lines == 1
    allowed = decide(
        pr, main.rates,
        main_signatures={moved: frozenset({sig})},
        rotating=detect_rotating_identity(tab),
        k_pr=26,
        rotation_legacy=tab.has_legacy_lines,
    )
    assert [v.nodeid for v in allowed.exempt] == [moved], allowed.report()


def test_the_COMPOSED_path_from_text_to_decide_refuses_a_spacey_id():
    """⛔ THE FORM IS DERIVED, so the obvious composition cannot drop it.

    #3686 review cycle 7, P2. `rotation_legacy` defaults to False — the PERMISSIVE
    value — so a caller who writes the natural
    ``decide(pr, main, rotating=detect_rotating_identity(parse_rotation_runs(text)))``
    silently restores the cycle-6 fail-open, with a green suite. Passing the parsed
    ``RotationRuns`` instead makes the form un-droppable: the object that knows the
    form is the object that supplies it. This pins the composition a NEW caller would
    write, not just `_cmd_decide`'s plumbing.

    MUTATION: ignore `rotation=` in `decide` (back to flags only) → this id is
    EXEMPTED and the first assertion reddens.
    """
    moved = "tests/test_x.py::TestK::test_a[argv14-at the EDGE]"
    sig = "sg-3686-composed"
    main = parse_rates(f"{moved}\t3\t26\n")
    pr = parse_failure_rows(f"{moved}\t3\t26\t{sig}\n").failures

    decision = decide(
        pr, main.rates,
        main_signatures={moved: frozenset({sig})},
        rotation=parse_rotation_runs("tests/other.py::test_y\n"),  # tab-free
        k_pr=26,
    )
    assert [v.nodeid for v in decision.exempt] == [], (
        "composing `parse_rotation_runs` into `decide` via `rotation=` did not carry "
        f"the TAB-FREE form, so a moving identity was EXEMPTED:\n{decision.report()}"
    )
    assert [v.nodeid for v in decision.unattributable] == [moved], decision.report()


def test_an_EMPTY_rotating_map_cannot_SUPPRESS_the_E5_map_derived_from_rotation():
    """⛔ "NO MAP" IS NOT "NO EVIDENCE" (#3686 review cycle 9, P2).

    The cycle-7 fix made the FORM un-droppable, but `if rotating is None` still let a
    caller pass `rotating={}` alongside `rotation=runs` and DROP the E5 map derived from
    the very evidence it was handed — which exempts a TAB-form id that
    `detect_rotating_identity` reports as having MOVED, the one class the rail states
    may never merge. A falsy map is therefore treated as absent and RE-DERIVED; a
    non-empty map is UNIONED with the derived one (review cycle 10), so an incomplete or
    unrelated map can only ADD ids to the E5 signal — never subtract evidence.

    MUTATION: trust the caller's map whenever it is not None (i.e. `if rotating is
    not None: rotating = rotating`) → a falsy map stops being re-derived, this id is
    EXEMPTED and the first assertion reddens. ⛔ The OLD note here named `if not
    rotating:` → `if rotating is None:`; cycle 10 replaced that branch with a per-class
    UNION, so the note had gone stale (the named edit no longer reddened this test).
    """
    moved_a = "tests/test_x.py::TestK::test_a[argv7-at the EDGE]"
    moved_b = "tests/test_x.py::TestK::test_a[argv14-at the EDGE]"
    stable = "tests/other.py::test_y"
    sig = "sg-3686-suppressed"
    runs = parse_rotation_runs(f"{stable}\t{moved_a}\n{stable}\t{moved_b}\n")
    assert detect_rotating_identity(runs), "the fixture must report a MOVING identity"

    main = parse_rates(f"{moved_b}\t3\t26\n")
    pr = parse_failure_rows(f"{moved_b}\t3\t26\t{sig}\n").failures
    decision = decide(
        pr, main.rates,
        main_signatures={moved_b: frozenset({sig})},
        rotating={},          # ⛔ the suppression attempt
        rotation=runs,
        k_pr=26,
    )
    assert [v.nodeid for v in decision.exempt] == [], (
        "an EMPTY `rotating=` map suppressed the E5 map derived from `rotation=`, so "
        f"a MOVING identity was EXEMPTED:\n{decision.report()}"
    )
    assert [v.nodeid for v in decision.unattributable] == [moved_b], decision.report()


def test_an_INCOMPLETE_rotating_map_cannot_SUBTRACT_the_derived_E5_signal():
    """⛔ A SUPPLIED MAP IS UNIONED, NEVER SUBSTITUTED (#3686 review cycle 10, P2).

    Cycle 9 stopped a FALSY map from suppressing the derivation; a TRUTHY one still
    replaced it wholesale, so an unrelated or incomplete map DROPPED the E5 signal the
    same caller handed in beside it. Measured before this fix: on TAB-form evidence
    whose class reports a MOVING identity, `rotating={"Other::cls": …}` EXEMPTED the
    moved id — again the class the rail states may never merge.

    MUTATION: replace the union with `rotating = rotating or derived` (i.e. keep a
    truthy map as-is) → this id is EXEMPTED and the first assertion reddens.
    """
    moved_a = "tests/test_x.py::TestK::test_a[argv7-at the EDGE]"
    moved_b = "tests/test_x.py::TestK::test_a[argv14-at the EDGE]"
    stable = "tests/other.py::test_y"
    sig = "sg-3686-partial"
    runs = parse_rotation_runs(f"{stable}\t{moved_a}\n{stable}\t{moved_b}\n")

    main = parse_rates(f"{moved_b}\t3\t26\n")
    pr = parse_failure_rows(f"{moved_b}\t3\t26\t{sig}\n").failures
    decision = decide(
        pr, main.rates,
        main_signatures={moved_b: frozenset({sig})},
        # ⛔ a TRUTHY map for an UNRELATED class — the substitution trap
        rotating={"tests/other.py::Other": frozenset({stable})},
        rotation=runs,
        k_pr=26,
    )
    assert [v.nodeid for v in decision.exempt] == [], (
        "an unrelated NON-EMPTY `rotating=` map SUBSTITUTED for the E5 map derived "
        f"from `rotation=`, so a MOVING identity was EXEMPTED:\n{decision.report()}"
    )
    assert [v.nodeid for v in decision.unattributable] == [moved_b], decision.report()


def test_the_ROTATION_reader_still_accepts_the_PRE_3686_space_joined_form():
    """The tab-free PARSE must keep working — the FORM is now reported too.

    `ADMIN_MERGE_FAILURE_SET_SH` can point the rail at another producer, and an
    older one space-joins. Parsing its line as ONE giant id would blind E5 a second
    way — quietly, since no assertion would fire. A tab-free line is therefore read
    the old way, which is exactly why the producer emits a tab on EVERY line (even a
    single-id run): "no tab" unambiguously identifies the old form.

    ⛔ AND THE FORM IS PART OF THE ANSWER (#3686 review cycle 6, P1). This docstring
    used to say the fallback keeps old input "meaning what it always meant"; it kept
    the parse and flipped the VERDICT, because a shredded spacey id is invisible to
    E5. The reader therefore counts the lines it read each way, and `decide` refuses
    to exempt a whitespace-carrying id when any line took the tab-free branch — see
    `test_a_LEGACY_TAB_FREE_rotation_line_cannot_license_a_spacey_EXEMPT`.
    """
    runs = parse_rotation_runs("tests/a.py::t1 tests/a.py::t2\n")

    assert runs == [frozenset({"tests/a.py::t1", "tests/a.py::t2"})]
    assert runs.legacy_lines == 1 and runs.tab_lines == 0


def test_the_PRODUCER_and_the_READER_AGREE_on_the_rotation_wire_format(tmp_path):
    """The cross-language half: the SHIPPED producer, executed, not quoted.

    `parse_rotation_runs` is pinned above by behaviour, but nothing there stops
    `ci-failure-set.sh` from reverting to a space join — two languages, one wire
    format, and the Python suite is the part every change runs. So this leg reads
    the producer's own STATEMENTS OUT OF THE SCRIPT and executes them, which pins
    the script's real text with no second copy to drift.

    ⛔ THE WHOLE STATEMENT IS BOUND, NOT THE PIECE THAT LOOKS INTERESTING (review
    cycle 3, P1). The first two versions extracted the `awk …'{…}'` PROGRAM and the
    INNER `$(…)` substitution respectively — so a filter appended AFTER either one
    was outside both the assertion and the execution, and the pin stayed green:
    `| sed 's/\t40$//'` deletes the runs column (every rate row then fails to parse,
    a permanent BLOCK for every PR), and `| sed 's/\t$//'` makes a single spacey id
    emit a TAB-FREE per-run line — which TODAY means the reader counts it as the
    legacy form (`RotationRuns.has_legacy_lines`), so EVERY spacey id comes out
    UNATTRIBUTABLE and #3686's deadlock returns (⛔ it is NOT an exemption any more:
    that was the pre-cycle-6 consequence, and cycle 6 closed it). An
    enforcer that cannot see the edit it advertises is inert, so both statements
    are now bound END TO END and RUN with their own redirection/stream.
    """
    src = (Path(__file__).resolve().parent.parent / "scripts" / "ci-failure-set.sh").read_text()
    lines = src.splitlines()

    # (1) the RATE table: the id must reach the reader byte-for-byte.
    heads = [i for i, ln in enumerate(lines) if 'sort "$tmp_all" | uniq -c' in ln]
    assert len(heads) == 1, (
        "the rate-table pipeline moved (or was duplicated) — update this pin: "
        f"{len(heads)} site(s) found"
    )
    end = heads[0]
    while lines[end].rstrip().endswith("\\"):
        end += 1
    rate_stmt = "\n".join(ln.strip() for ln in lines[heads[0]:end + 1])
    assert '$1 = ""' not in rate_stmt, (
        "field assignment rebuilds $0 and collapses runs of spaces — the #3686 "
        "second door's silent re-keying"
    )
    nodeid = "tests/test_pages_bindings.py::t[a  b]"
    fixture = tmp_path / "ids"
    fixture.write_text(f"{nodeid}\n{nodeid}\n{nodeid}\n")
    rate = subprocess.run(
        ["bash", "-c", 'tmp_all="$1"; tested=40; ' + rate_stmt, "_", str(fixture)],
        capture_output=True, text=True,
    )
    assert rate.returncode == 0, (
        f"the shipped rate-table statement no longer runs: {rate.stderr!r}"
    )
    assert rate.stdout == f"{nodeid}\t3\t40\n", (
        "the rate-table builder RE-KEYED the id (awk rebuilt $0 from its fields, "
        "collapsing interior spacing) or a filter was appended to the statement: "
        f"{rate.stdout!r}"
    )

    # (2) the per-run sets: TAB-joined, never space-joined.
    assert src.count("| tr '\\n' ' '") == 0, (
        "a per-run write is SPACE-joined again — a space-parametrized id would be "
        "shredded and E5 blinded"
    )
    writes = [ln.strip() for ln in lines if "per_run" in ln and "tr '\\n' '\\t'" in ln]
    assert len(writes) == 2, (
        "the two per-run write sites moved — update this pin: "
        f"{len(writes)} site(s) found"
    )
    assert len(set(writes)) == 1, (
        "the two per-run write sites DIVERGED, so one of them is unpinned: "
        f"{sorted(set(writes))!r}"
    )
    stmt = writes[0]
    tail = '>> "$per_run"'
    assert stmt.endswith(tail), (
        "the per-run write no longer ENDS with its redirection, so this pin cannot "
        "bind the whole statement (that is how cycle 2's pin went inert): "
        f"{stmt!r}"
    )
    body = stmt[: -len(tail)].rstrip()
    single = "tests/test_x.py::TestK::t[argv14-at the EDGE]"
    dest = tmp_path / "per-run"
    subprocess.run(
        ["bash", "-c", 'ids="$1"; ' + body + ' > "$2"', "_", single, str(dest)],
        capture_output=True, text=True, check=True,
    )
    emitted = dest.read_text()
    assert emitted == f"{single}\t\n", (
        "a SINGLE-id run no longer emits a TAB-bearing line, so the reader takes its "
        "legacy space-split path and shreds a spacey id — E5 goes blind: "
        f"{emitted!r}"
    )
    assert parse_rotation_runs(emitted) == [frozenset({single})], (
        "the shipped producer's per-run line does not round-trip through the reader: "
        f"{emitted!r}"
    )


def test_the_rate_table_is_still_EXACTLY_three_TAB_fields():
    """`[^\t]+` must not have loosened the fail-closed FIELD check.

    The nodeid group became delimiter-driven, which is what lets a space through;
    the same change must not admit a fourth field, a non-numeric count, or a
    zero run count.

    MUTATION (verified 2026-11-07): drop the trailing `$` from `_RATES_RE` →
    `…[argv14-at the EDGE]\t3\t26\textra` matches its own PREFIX, is accepted as
    3/26, and this test reddens on `rejected == []`. ⛔ A WIDER NODEID GROUP IS
    NOT that mutation: `(?P<nodeid>.+)` still leaves the two numeric tails
    anchored, so the four-field line stays rejected and every assertion here
    passes — the field check is carried by the anchors, not by the group's width.
    """
    for line in (
        f"{_SPACE_PARAM_ID}\t3\t26\textra",
        f"{_SPACE_PARAM_ID}\t3",
        f"{_SPACE_PARAM_ID}\tx\t26",
        f"{_SPACE_PARAM_ID}\t3\t0",
        f"{_SPACE_PARAM_ID}\t27\t26",
        "not a key at all\t3\t26",
    ):
        r = parse_rates(line + "\n")
        assert r.rejected == [line], (
            f"parse_rates ADMITTED a line it must reject: {line!r} -> {r.rates}"
        )


def test_the_total_failure_blocks_through_the_real_wire_format():
    """The closed residual, driven through the table the shell actually emits.

    `main 6/8` vs `PR 8/8` is the case the MULTIPLICATIVE tolerance bridged:
    `1.00 <= 0.75 x 1.5`. It must BLOCK, and the verdict must name the total
    failure rather than a ratio, because the ratio has no information here.

    MUTATION: remove the totality guard -> this EXEMPTs (the measured false PASS)
    and the `visible_exemptions() == []` assertion REDs.
    """
    main = parse_rates("tests/a.py::T::t1\t6\t8\n")
    pr = {"tests/a.py::T::t1": Failure(rate=Rate(8, 8), signatures=frozenset({"sg"}))}
    decision = decide(
        pr, main.rates,
        main_signatures={"tests/a.py::T::t1": frozenset({"sg"})},
        k_pr=8, rate_tolerance=1.5,
    )
    assert [v.nodeid for v in decision.blocked] == ["tests/a.py::T::t1"]
    assert decision.visible_exemptions() == []
    assert "TOTAL" in decision.report()


def test_the_gate_does_not_loosen_as_the_substrate_degrades():
    """#3756's compounding finding, as a single assertion.

    Substrate flakiness puts more ids into main's union. Under presence-based
    subtraction each one becomes an exemption, so the gate's discriminating power
    FALLS as real health falls — confidence inversely coupled to health. Here main
    is BADLY broken (it fails 3 of 8 runs) and the SAME table must still block a PR
    at 8/8 — a 2.7x jump, far outside tolerance. The table cannot be read as
    "everything is excused".
    """
    main = parse_rates("tests/a.py::T::t1\t3\t8\n")
    innocent = {"tests/a.py::T::t1": Failure(rate=Rate(3, 8), signatures=frozenset({"sg"}))}
    d_ok = decide(innocent, main.rates, main_signatures={"tests/a.py::T::t1": frozenset({"sg"})},
                  k_pr=8)
    assert d_ok.visible_exemptions(), "the innocent PR must be exempt, visibly"

    worse = {"tests/a.py::T::t1": Failure(rate=Rate(8, 8), signatures=frozenset({"sg"}))}
    d_no = decide(worse, main.rates, main_signatures={"tests/a.py::T::t1": frozenset({"sg"})},
                  k_pr=8)
    assert not d_no.visible_exemptions(), "a PR worse than a broken main is still a regression"


# --------------------------------------------------------------------------
# Review cycle 1 — the two reproduced in-surface bypasses, as regression tests
# --------------------------------------------------------------------------


def test_E3_zero_main_rate_does_not_buy_the_strongest_exemption():
    """Bypass 1a: `main 0/8` vs `PR 8/8` printed as "rates equivalent".

    The guard was `mr.rate > 0 and ...`, so a ZERO main rate SKIPPED the comparison
    entirely: the weakest possible main evidence bought the strongest exemption. A
    PR failure main never had is a NEW failure, not an equivalent one.
    """
    main = parse_rates("tests/a.py::T::t1\t0\t8\n")
    pr = {"tests/a.py::T::t1": Failure(rate=Rate(8, 8), signatures=frozenset({"sg"}))}
    d = decide(pr, main.rates, main_signatures={"tests/a.py::T::t1": frozenset({"sg"})},
               k_pr=8)
    assert not d.visible_exemptions(), "0% vs 100% is not 'equivalent'"
    assert [v.nodeid for v in d.blocked] == ["tests/a.py::T::t1"]


def test_E3_the_default_call_still_applies_the_min_runs_floor():
    """Bypass 1b: the DEFAULT call had no floor and emitted no note.

    the floor used to be gated on a caller-declared `k_main`, and the block on
    truthiness, so a single-sample main row exempted silently. The declared K must
    come from the table itself when the caller does not state it.
    """
    main = parse_rates("tests/a.py::T::t1\t1\t1\n")  # a SINGLE sample
    pr = {"tests/a.py::T::t1": Failure(rate=Rate(1, 1), signatures=frozenset({"sg"}))}
    d = decide(pr, main.rates, main_signatures={"tests/a.py::T::t1": frozenset({"sg"})})
    assert not d.visible_exemptions(), "a single-sample main row must not exempt"
    assert any("insufficient evidence" in n for n in d.notes), d.notes


def test_E2_a_new_signature_alongside_mains_is_not_exempt():
    """Bypass 2: intersection exempted a PR that ADDED a new failing assertion.

    Intersection only asked "do the two sets share ANY failure", so a PR keeping
    main's assertion while introducing a new one was exempt — masking exactly the
    failure the PR introduced. The PR's signature set must be a SUBSET of main's.
    """
    main = parse_rates("tests/a.py::T::t1\t4\t8\n")
    pr = {"tests/a.py::T::t1": Failure(
        rate=Rate(5, 8), signatures=frozenset({"sg", "a-brand-new-assertion"}))}
    d = decide(pr, main.rates, main_signatures={"tests/a.py::T::t1": frozenset({"sg"})},
               k_pr=8)
    assert not d.visible_exemptions(), "a NEW assertion failure is not exempt"


def test_the_subset_rule_still_exempts_a_genuine_subset():
    """The legitimate form that must STAY green — the complement of bypass 2."""
    main = parse_rates("tests/a.py::T::t1\t4\t8\n")
    pr = {"tests/a.py::T::t1": Failure(rate=Rate(4, 8), signatures=frozenset({"sg"}))}
    d = decide(pr, main.rates, main_signatures={"tests/a.py::T::t1": frozenset({"sg"})},
               k_pr=8)
    assert d.visible_exemptions(), "a genuine subset at an equivalent rate IS exempt"


def test_the_k_main_knob_is_gone_not_silently_ignored():
    """A knob that is accepted but never read must not exist at all.

    `k_main` was a parameter of `decide()` that the body never consulted, while the
    docstring advertised "k_main below min_runs -> BLOCK". An accepted-but-ignored
    knob is the exact shape that produced this family of defects: the caller believes
    they set a floor and the verdict ignores it. The floor is per-id, so there is no
    caller-declared form; passing one must fail LOUDLY rather than be dropped.
    """
    main = parse_rates("tests/test_a.py::test_a11\t4\t8\n")
    pr = {"tests/test_a.py::test_a11": Failure(rate=Rate(4, 8), signatures=frozenset({"sg"}))}
    with pytest.raises(TypeError):
        decide(pr, main.rates, k_main=8)  # type: ignore[call-arg]
def test_min_runs_floor_is_PER_ID_not_table_wide():
    """Cycle-2 SURVIVOR: the floor was `max(runs)` over the WHOLE table.

    A row with `runs=1` was exempted whenever ANY OTHER row in the table had
    `>= min_runs` runs — and with NO insufficient-evidence note, because the global
    looked healthy. That is the permissive direction, and it violates the module's own
    invariant ("one observation cannot establish a rate"), which is a claim about THIS
    id's evidence. The earlier test built a SINGLE-ROW table, so `max(runs)` degenerated
    to that row's runs and the hole was structurally invisible.
    """
    main = parse_rates(
        "tests/test_a.py::test_a11\t1\t1\n"      # the id under test: ONE observation
        "tests/test_b.py::test_b48\t4\t8\n")     # a healthy row ELSEWHERE in the table
    pr = {"tests/test_a.py::test_a11": Failure(rate=Rate(1, 1), signatures=frozenset({"sg"}))}
    d = decide(pr, main.rates,
               main_signatures={"tests/test_a.py::test_a11": frozenset({"sg"})})
    assert not d.visible_exemptions(), (
        "a healthy OTHER row must not license THIS id's exemption")
    assert [v.nodeid for v in d.blocked] == ["tests/test_a.py::test_a11"]
    # The reviewer's required observation is `BLOCK, with the note`: a per-id block
    # that left `notes` empty would report the refusal without its reason. Asserted
    # here because the table-wide derivation must not be able to satisfy it.
    assert any("one observation cannot establish a rate" in n for n in d.notes), d.notes


def test_the_per_id_floor_still_exempts_a_genuinely_well_measured_row():
    """The legitimate form that must STAY green — complement of the survivor."""
    main = parse_rates(
        "tests/test_a.py::test_a11\t4\t8\n"
        "tests/test_b.py::test_b48\t1\t1\n")     # a thin row must not block THIS id
    pr = {"tests/test_a.py::test_a11": Failure(rate=Rate(4, 8), signatures=frozenset({"sg"}))}
    d = decide(pr, main.rates,
               main_signatures={"tests/test_a.py::test_a11": frozenset({"sg"})})
    assert d.visible_exemptions(), "a well-measured row at an equivalent rate IS exempt"


def test_a_duplicate_row_is_rejected_not_resolved_by_order():
    """Latent 2: row order decided the verdict.

    `"A 8 8" then "A 0 8"` yielded `Rate(0,8)` (→ no block) while the REVERSED order
    yielded `Rate(8,8)` (→ block). An order-dependence inside the verdict-stability
    class. A self-contradicting table is not evidence; the id gets NO rate, and no
    rate means not exempt.
    """
    a = parse_rates("tests/test_a.py::test_a11\t8\t8\ntests/test_a.py::test_a11\t0\t8\n")
    b = parse_rates("tests/test_a.py::test_a11\t0\t8\ntests/test_a.py::test_a11\t8\t8\n")
    assert a.rates == {} and b.rates == {}
    assert len(a.rejected) == 1 and len(b.rejected) == 1, (
        "the duplicate is the rejected row — the first is accepted, then withdrawn")
    assert a.rates == b.rates, "order must not decide the verdict"

    pr = {"tests/test_a.py::test_a11": Failure(rate=Rate(1, 8), signatures=frozenset({"sg"}))}
    d = decide(pr, a.rates, main_signatures={"tests/test_a.py::test_a11": frozenset({"sg"})})
    assert not d.visible_exemptions(), "no rate -> not exempt"


def test_a_duplicate_row_set_is_order_invariant_at_any_row_count():
    """#3766: the invariant is the ROW MULTISET, not one sampled shape of it.

    ``test_a_duplicate_row_is_rejected_not_resolved_by_order`` pinned the two-row
    case, and the guard it pinned withdrew an id by POPPING it -- so the
    withdrawal expired after the contradicting row and an ODD duplicate count put
    the id back. Three shards concatenated for one id (``8 8``, ``0 8``, ``1 8``)
    gave ``Rate(1,8)`` in one order and ``Rate(8,8)`` in the reverse: the SAME row
    multiset produced a BLOCK and an EXEMPT. Enumerating EVERY order is the
    assertion the invariant actually makes -- a two-order sample passes while the
    third row silently re-establishes the id, which is exactly the defect.

    **A permutation sweep is only as strong as the shape it permutes.** Permuting
    a single key whose rows are all valid and pairwise distinct pins the invariant
    for that one shape and lets a guard that is order-dependent one boundary away
    ship green. Each fixture below therefore CROSSES a boundary the module's
    claims are about, and each is enumerated in full:

    * the **key** boundary -- a clean second id must keep its rate in EVERY order.
      That is what separates a per-key withdrawal from a table-wide one: a global
      withdrawal refuses the clean id only when it arrives after the withdrawal, so
      the same multiset yields it a rate in one order and none in another. The
      withdrawal must also be keyed on the WHOLE nodeid, so the near-miss ids below
      each differ from the withdrawn id along one NAMED dimension and must survive a
      withdrawal keyed on the grouping their fixture is named for: the same file,
      the same function name across files, the same file BASENAME in another
      directory, the same CLASS (both sides of the pair class-bearing), a case-only
      variant, and a one-character extension. Exclusivity is not claimed -- two ids
      can be fused by more than one grouping at once (a same-file pair is fused by
      the file AND by the basename). A class-nested sibling is a SEPARATE case from
      a case-folding or file-prefix one, because a classless id has no class to
      share. That list is a hand-picked sample of an unbounded family; the
      exhaustive-over-pairs test below does not depend on it.
    * the **equality** boundary -- an EXACT repeat withdraws the id too. The rule
      is a second valid row (agreeing or disagreeing), not a disagreeing one, so a
      guard that refuses only on a *differing* rate is caught here.
    * the **validity** boundary -- a row the guards ABOVE reject (``failures >
      runs``, ``runs <= 0``, malformed) contributes nothing and cannot withdraw the
      id, so a valid sibling keeps its rate in every order. A withdrawal branch
      placed ABOVE those guards reads the same table the other way round -- and a
      rejection branch that CLEARS the withdrawn set is caught only when a later
      row of the SAME id follows the rejected one, so those fixtures carry one.
    * the **multiplicity** boundary -- TWO independently duplicated ids plus a third
      row for the first. One slot holding "the last duplicate" (rather than a set of
      withdrawn ids) passes every single-duplicate fixture above and is still
      order-dependent here.
    """
    key = "tests/test_a.py::test_a11"
    other = "tests/test_b.py::test_b48"
    # Near-miss ids: each differs from `key` along one named dimension.
    same_file = "tests/test_a.py::test_a12"
    same_name = "tests/test_b.py::test_a11"
    # A class-bearing id: `key` has NO class, so a class-sharing fixture needs one
    # that does. `class_key` of each side of this pair is identical (verified), which
    # is the dimension `key` cannot reach.
    cls = "tests/test_a.py::TestX::test_a11"
    cls_sib = "tests/test_a.py::TestX::test_a12"
    # The same dimension for a GUARD-STEP identity, whose class is the step.
    step = "guard-step::build::orphan-4-rows"
    step_sib = "guard-step::build::missing-3-artifact"
    # Same file BASENAME, other directory.
    same_basename = "tests/sub/test_a.py::test_a11"
    # A case-folding key is only split by two ids that differ in NOTHING but case --
    # a producer on a case-insensitive filesystem can emit either spelling.
    case_variant = "tests/TEST_A.py::test_a11"
    extended = "tests/test_a.py::test_a111"
    pr = {key: Failure(rate=Rate(8, 8), signatures=frozenset({"sg"}))}
    sig = {key: frozenset({"sg"})}

    def verdict_of(rates):
        d = decide(pr, rates, main_signatures=sig, k_pr=8)
        return (tuple(v.nodeid for v in d.blocked), tuple(d.visible_exemptions()))

    def as_key(rates):
        return tuple(sorted((k, v.failures, v.runs) for k, v in rates.items()))

    cases = [
        ("a duplicate pair, a clean sibling",
         [f"{key}\t8\t8", f"{key}\t0\t8", f"{other}\t4\t8"],
         {other: Rate(4, 8)}),
        ("an ODD duplicate count, a clean sibling",
         [f"{key}\t8\t8", f"{key}\t0\t8", f"{key}\t1\t8", f"{other}\t4\t8"],
         {other: Rate(4, 8)}),
        ("an EXACT repeat (agreeing, not disagreeing)",
         [f"{key}\t8\t8", f"{key}\t8\t8", f"{other}\t4\t8"],
         {other: Rate(4, 8)}),
        ("a duplicate beside an upper-guard-rejected row, with a LATER row of the "
         "same id (catches a rejection branch that clears the withdrawn set)",
         [f"{key}\t8\t8", f"{key}\t0\t8", f"{key}\t9\t8", f"{key}\t1\t8",
          f"{other}\t4\t8"],
         {other: Rate(4, 8)}),
        ("a malformed row between the pair and a LATER row of the same id "
         "(catches a malformed branch that clears the withdrawn set)",
         [f"{key}\t8\t8", f"{key}\t0\t8", "not a rate row", f"{key}\t1\t8",
          f"{other}\t4\t8"],
         {other: Rate(4, 8)}),
        ("an all-valid four-row duplicate, with a LATER row of the same id "
         "(catches an 'already withdrawn' branch that un-withdraws)",
         [f"{key}\t8\t8", f"{key}\t0\t8", f"{key}\t1\t8", f"{key}\t2\t8",
          f"{other}\t4\t8"],
         {other: Rate(4, 8)}),
        ("a duplicate pair with DIFFERENT RUN COUNTS (the withdrawal is keyed on "
         "the id, not on the id together with the run count)",
         [f"{key}\t8\t8", f"{key}\t0\t4"],
         {}),
        ("an ODD duplicate count with different run counts",
         [f"{key}\t0\t4", f"{key}\t1\t4", f"{key}\t8\t8"],
         {}),
        ("two independently duplicated ids",
         [f"{key}\t8\t8", f"{key}\t0\t8", f"{key}\t1\t8",
          f"{other}\t4\t8", f"{other}\t5\t8"],
         {}),
        ("a clean sibling in the SAME FILE",
         [f"{key}\t8\t8", f"{key}\t0\t8", f"{same_file}\t4\t8"],
         {same_file: Rate(4, 8)}),
        ("a clean sibling with the SAME FUNCTION NAME",
         [f"{key}\t8\t8", f"{key}\t0\t8", f"{same_name}\t4\t8"],
         {same_name: Rate(4, 8)}),
        ("a clean sibling that SHARES A CLASS with the withdrawn id",
         [f"{cls}\t8\t8", f"{cls}\t0\t8", f"{cls_sib}\t4\t8"],
         {cls_sib: Rate(4, 8)}),
        ("the same, for a GUARD-STEP identity (its class is the step)",
         [f"{step}\t8\t8", f"{step}\t0\t8", f"{step_sib}\t4\t8"],
         {step_sib: Rate(4, 8)}),
        ("a class-NESTED sibling of the same file and leaf",
         [f"{key}\t8\t8", f"{key}\t0\t8", f"{cls}\t4\t8"],
         {cls: Rate(4, 8)}),
        ("a clean sibling with the SAME FILE BASENAME, other dir",
         [f"{key}\t8\t8", f"{key}\t0\t8", f"{same_basename}\t4\t8"],
         {same_basename: Rate(4, 8)}),
        ("a clean id differing only in CASE (splits a case-folding key)",
         [f"{key}\t8\t8", f"{key}\t0\t8", f"{case_variant}\t4\t8"],
         {case_variant: Rate(4, 8)}),
        ("a clean id that EXTENDS the withdrawn one by one character",
         [f"{key}\t8\t8", f"{key}\t0\t8", f"{extended}\t4\t8"],
         {extended: Rate(4, 8)}),
        ("a valid row shadowed by an upper-guard rejection",
         [f"{key}\t8\t8", f"{key}\t9\t8"], {key: Rate(8, 8)}),
        ("a valid row shadowed by runs <= 0",
         [f"{key}\t8\t8", f"{key}\t8\t0"], {key: Rate(8, 8)}),
        ("a valid row beside a malformed line",
         [f"{key}\t8\t8", "not a rate row"], {key: Rate(8, 8)}),
    ]
    for label, rows, expected in cases:
        tables, rejected_counts, verdicts = set(), set(), set()
        for order in itertools.permutations(rows):
            main = parse_rates("\n".join(order) + "\n")
            tables.add(as_key(main.rates))
            rejected_counts.add(len(main.rejected))
            verdicts.add(verdict_of(main.rates))

        assert tables == {as_key(expected)}, (
            f"{label}: row order decided the rate table")
        assert len(rejected_counts) == 1, (
            f"{label}: the NUMBER of rejected rows must not depend on row order -- "
            "which rows are reported is the module's reporting policy and may "
            "legitimately differ")
        assert verdicts == {verdict_of(expected)}, (
            f"{label}: every order of one row multiset must yield the SAME verdict -- "
            "row order must never decide whether the PR blocks")

    # A withdrawal must not EXPIRE, and a bounded lifetime does not live on the
    # permutation axis -- it lives on the rows that ARRIVE after it. A bound of N
    # is defeated by a table with MORE rows following the withdrawal, so the sweep
    # grows what follows. The following rows are OTHER keys on purpose: a later row
    # of the WITHDRAWN key is itself refused, so only an ACCEPTED row can expire
    # anything, and a fixture whose only accepted row sits after every row of the
    # withdrawn key cannot see a bound at all. The run counts deliberately DIFFER
    # between the rows of the withdrawn id, so a withdrawal keyed on (id, runs)
    # rather than on the id is not left unpinned by the ladder either.
    #
    # FORWARD (withdrawal first, then n accepted rows, then one more row of the
    # withdrawn key): the ladder itself catches a bound up to 257 accepted rows --
    # measured, with the largest n=256 supplying 256 filler accepts plus the first
    # row of the withdrawn key. REVERSED (a row of the withdrawn key accepted BEFORE
    # the withdrawal): pins that a withdrawal also removes an id already in the
    # table, which no forward order can show.
    #
    # RESIDUAL, stated rather than implied: the suite's reach is 300 accepted rows --
    # the 300-duplicated-id scale test below supplies those, and a bound of 301 or
    # larger still escapes. No finite sweep can exclude one: "permanent" is a
    # universally quantified claim over table sizes and is not provable by black-box
    # sampling. The structural half of the guarantee is the shape of the code, not
    # this test: the withdrawn set is a bare local that is only ever ADDED to, and
    # membership is tested before the accept path.
    for n in (1, 2, 3, 5, 8, 16, 64, 256):
        fillers = [f"tests/test_f{i}.py::test_f1" for i in range(n)]
        rows = ([f"{key}\t8\t8", f"{key}\t0\t4"]
                + [f"{f}\t4\t8" for f in fillers]
                + [f"{key}\t1\t4"])
        for order in (rows, list(reversed(rows))):
            main = parse_rates("\n".join(order) + "\n")
            assert main.rates == {f: Rate(4, 8) for f in fillers}, (
                f"n={n}: a withdrawal must not expire -- no later row, however many "
                "arrive, may re-establish a withdrawn id")

    # The ladder above grows only ACCEPTED rows. A bound on any other counter is
    # invisible to it, so the same shape is repeated with rows that are REJECTED
    # instead. Each rejection KIND gets its own interleaved fixture, because the
    # module refuses them at different places -- a malformed line and a
    # whitespace-only line are refused in their own branches, while ``runs <= 0``,
    # ``failures > runs`` and not-a-failure-key are separate sub-conditions of the
    # ONE validity guard -- so a clear keyed to any single sub-condition must be
    # crossed too.
    rejected_rows = [
        "not a rate row",                             # no tab-separated fields
        "   ",                                        # blank after strip -> skipped
        "tests/test_r.py::test_r1\t8\t0",              # runs <= 0
        "tests/test_r.py::test_r1\t9\t8",              # failures > runs
        "notakey\t1\t8",                              # not a failure key
    ]
    for kind in rejected_rows:
        # Adjacent to the pair, with a LATER row of the same id: this is the shape
        # that exposes a branch which clears the withdrawn set. Run counts differ.
        rows = [f"{key}\t8\t8", f"{key}\t0\t4", kind, f"{key}\t1\t4"]
        for order in itertools.permutations(rows):
            assert parse_rates("\n".join(order) + "\n").rates == {}, (
                f"a rejection of kind {kind!r} expired a withdrawal")
    for n in (1, 2, 8, 64, 256):
        rows = ([f"{key}\t8\t8", f"{key}\t0\t4"]
                + [rejected_rows[i % len(rejected_rows)] for i in range(n)]
                + [f"{key}\t1\t8"])
        for order in (rows, list(reversed(rows))):
            assert parse_rates("\n".join(order) + "\n").rates == {}, (
                f"n={n}: no rejection -- of any kind -- may expire a withdrawal")


#: Structural neighbours of one nodeid: ids that differ from a given id along ONE
#: dimension a key derivation could use (file, directory, file basename, leaf,
#: leaf prefix/suffix, case, class, bracket/parametrize id, step). A withdrawal
#: keyed on ANY of those coarser dimensions fuses two of these ids and is refused
#: by the pairwise sweep below.
_WITHDRAWAL_KEY_POOL = [
    "tests/test_a.py::test_a11",
    "tests/test_a.py::test_a1",
    "tests/test_a.py::test_a111",
    "tests/test_a.py::test_a11.extra",
    "tests/test_a.py::test_a11[x]",
    "tests/test_a.py::test_a11[y]",
    "tests/test_a.py::test_a11[1-2]",
    "tests/test_a.py::TEST_A11",
    "tests/test_a.py::test_a12",
    "tests/test_b.py::test_a11",
    "tests/test_b.py::test_b48",
    "tests/test_a.py::TestX::test_a11",
    "tests/test_a.py::TestX::test_a12",
    "tests/test_a.py::TestX::test_a11[x]",
    "tests/test_a.py::TestY::test_a11",
    "tests/TEST_A.py::test_a11",
    "tests/tests_a.py::test_a11",
    "tests/unit/test_a.py::test_a11",
    "tests/sub/test_a.py::test_a11",
    "tests/test-a.py::test_a11",
    "guard-step::build::orphan-4-rows",
    "guard-step::build::orphan-5-rows",
    "guard-step::build::missing-3-artifact",
    "guard-step::test::orphan-4-rows",
]


def test_the_withdrawal_is_keyed_on_the_whole_nodeid_for_every_pair_of_ids():
    """#3766: EXHAUSTIVE over every PAIR of ids, not over a hand-picked list.

    The sweep in the test above enumerates the dimensions a key derivation might
    use, one fixture per dimension -- which means it can only catch a derivation
    whose dimension somebody thought to write down. The property is really about
    DISTINCTNESS: duplicating one id must not change any OTHER id's rate, and two
    ids the module treats as the same id are by definition not distinct. That is
    decidable by enumeration over the ids themselves.

    So this test takes a pool of structurally adjacent ids -- same file, same
    directory, same file basename, leaf prefix and suffix, case variant, class
    suffix, bracket/parametrize id, step -- and asserts the property for EVERY
    ordered pair of DISTINCT ids in it, over every order of the three rows. A
    withdrawal keyed on any derivation that fuses two pool ids into one is caught
    wherever it lands, without that derivation having been enumerated in advance:
    the pool supplies the colliding pair for the enumeration instead of a fixture
    having to guess it. Checked as a pair invariant, it also refuses a withdrawal
    key that fuses the pair in one direction only.

    What it does NOT reach: a derivation that fuses two ids which are NOT both in
    the pool. That residual is unbounded in principle (any function of the nodeid),
    and it is why the pool is structurally diverse rather than a sample -- but it is
    still a finite pool, and the residual is stated, not closed.
    """
    pool = _WITHDRAWAL_KEY_POOL
    for dup in pool:
        for sibling in pool:
            if sibling == dup:
                continue
            rows = [f"{dup}\t8\t8", f"{dup}\t0\t4", f"{sibling}\t4\t8"]
            for order in itertools.permutations(rows):
                rates = parse_rates("\n".join(order) + "\n").rates
                assert rates == {sibling: Rate(4, 8)}, (
                    f"withdrawing {dup!r} changed the rate of {sibling!r} -- the "
                    "withdrawal is not keyed on the whole nodeid")


def test_a_duplicated_id_leaves_no_rate_for_every_id_in_the_pool():
    """#3766: the shape the pair sweep above CANNOT see.

    The pair sweep always follows a duplicated id with a DIFFERENT id, so it never
    re-checks the withdrawn id itself. That is a structural blind spot, not a
    property of the ids it happens to use: it stays blind even though its pool
    already carries class-bearing and guard-step ids. The slip it cannot see is a
    withdrawal RECORDED under a derived key while membership is TESTED under the
    raw nodeid (or the mirror) -- harmless whenever the derivation is the IDENTITY
    on the duplicated id, because then the third, DIFFERENT id is what gets tested
    and the derived key never has to match the withdrawn id.

    The mismatch bites only when the derivation is non-identity on the duplicated
    id AND a later row IS that same id: the derived key does not match, the id is
    not recognised as withdrawn, and it is accepted with a rate it must not have.

    So every id in the pool also gets a shape whose three rows are the SAME id,
    with BOTH columns pairwise distinct (runs 8/4/2, failures 8/0/1), so a slip
    keyed on the id plus either number is crossed in every order. The pool contains
    class-bearing, guard-step, bracketed and case-variant ids, so at least one of
    them makes the add/check mismatch non-identity and the assertion fails; the
    shipped code leaves no rate in every order.
    """
    for dup in _WITHDRAWAL_KEY_POOL:
        rows = [f"{dup}\t8\t8", f"{dup}\t0\t4", f"{dup}\t1\t2"]
        for order in itertools.permutations(rows):
            rates = parse_rates("\n".join(order) + "\n").rates
            assert rates == {}, (
                f"{dup!r} left a rate behind -- its withdrawal was recorded under a "
                "key its own later rows do not match")


def test_the_withdrawn_set_is_neither_capacity_nor_budget_bounded():
    """#3766: a withdrawn set is a SET, not a fixed-size cache or a budget.

    The fixtures above duplicate at most two ids, so a withdrawal structure that
    keeps only the last N ids (a FIFO / LRU / two-slot cache) is invisible to them,
    and the lifetime ladder grows only ACCEPTED rows, so a bound measured on any
    other counter is invisible too. Both are order-dependent once the table is big
    enough: the id that fell out of the cache is re-established by a later row.

    Scale is the only axis that reaches them, so this test scales: many
    INDEPENDENTLY duplicated ids, followed by a further row of the FIRST and of the
    LAST one. Neither may reappear. The trailing rows are placed last on purpose --
    an evicted id is re-established precisely by a row that arrives after the
    eviction.

    REACH, stated rather than implied: a capacity of 300 or more is NOT reached by
    300 duplicated ids (measured: 299 REDs, 300 does not), for the same reason the
    lifetime ladder cannot exclude an arbitrarily large bound -- "bounded by a
    constant" is not falsifiable by a finite test. What this arm does establish is
    that the reach is set by the TEST's scale and not by any constant in the module,
    which is the direction a regression would move. It also supplies the 300 accepted
    rows that the lifetime residual above refers to.
    """
    n_ids = 300
    ids = [f"tests/test_scale.py::test_s{i}" for i in range(n_ids)]
    rows = []
    for nodeid in ids:
        rows += [f"{nodeid}\t8\t8", f"{nodeid}\t0\t4"]
    rows += [f"{ids[0]}\t1\t4", f"{ids[-1]}\t2\t4", "not a rate row"]
    for order in (rows, list(reversed(rows))):
        assert parse_rates("\n".join(order) + "\n").rates == {}, (
            "an id that fell out of a bounded withdrawal structure was "
            f"re-established -- all {n_ids} duplicated ids must stay withdrawn")

    # The same scale, one id only, to reach a budget measured on the whole table's
    # row count rather than on the withdrawn set: 1024 rows for one id, then one
    # more.
    many = [f"tests/test_scale.py::test_one\t8\t8",
            f"tests/test_scale.py::test_one\t0\t4"]
    many += [f"tests/test_scale.py::test_one\t{k % 8}\t8" for k in range(1024)]
    many += ["tests/test_scale.py::test_one\t1\t4"]
    assert parse_rates("\n".join(many) + "\n").rates == {}, (
        "a budget measured on the table's own size expired a withdrawal")
    assert parse_rates("\n".join(reversed(many)) + "\n").rates == {}


def test_a_pr_failure_with_an_empty_sample_is_not_exempt():
    """Latent 1: `Rate(3, 0)` has `.rate == 0.0` and slipped into EXEMPT while the
    note claimed 'pr sample empty — treating every failure as PR-side', the opposite.
    """
    main = parse_rates("tests/test_a.py::test_a11\t4\t8\n")
    pr = {"tests/test_a.py::test_a11": Failure(rate=Rate(3, 0), signatures=frozenset({"sg"}))}
    d = decide(pr, main.rates, main_signatures={"tests/test_a.py::test_a11": frozenset({"sg"})})
    assert not d.visible_exemptions(), "an unmeasurable PR rate is not an exemption"
    assert [v.nodeid for v in d.blocked] == ["tests/test_a.py::test_a11"]


# --------------------------------------------------------------------------
# REQUIRED CLASS E5 — ROTATING IDENTITY (a changing identity is not novel)
# --------------------------------------------------------------------------

_CLS = "tests/test_dr_endpoints.py::TestDrDrillScheduled"
_A = f"{_CLS}::test_rto_breach_opens_incident"
_B = f"{_CLS}::test_manual_drill_records_measured_time"
_C = f"{_CLS}::test_status_surfaces_last_drill"


def test_E5_a_rotating_id_is_unattributable_neither_blocked_nor_exempt():
    """The measured refusal (B6 on #3577): one class, red in 3 runs, 3 different ids.

    Run 1 failed {A, B}; runs 2-3 failed {C}. The CLASS stayed red; the IDENTITY moved.
    Neither attribution is supported: it is not "unique to this PR" (false-block) and it
    is not exempt (false-PASS) — the verdict must be UNATTRIBUTABLE.
    """
    rotating = detect_rotating_identity([
        frozenset({_A, _B}), frozenset({_C}), frozenset({_C}),
    ])
    assert set(rotating) == {_CLS}
    assert rotating[_CLS] == frozenset({_A, _B, _C})

    main = parse_rates(f"{_C}\t1\t8\n")   # main happens to have seen C — must still not exempt
    pr = {_A: Failure(rate=Rate(1, 1), signatures=frozenset({"sg"}))}
    d = decide(pr, main.rates, main_signatures={_A: frozenset({"sg"})}, rotating=rotating)

    assert [v.nodeid for v in d.unattributable] == [_A]
    assert not d.visible_exemptions(), "a rotating id must NEVER be exempt"
    # it must not be reported as a PR-unique failure
    assert all(v.nodeid != _A for v in d.blocked), (
        "a rotating id must not be attributed to the PR")


def test_E5_a_STABLE_id_is_still_ordinary():
    """The legitimate form: a class red with the SAME id across runs is not rotating,
    so the normal rules apply and a genuine main-side match can still be exempt."""
    rotating = detect_rotating_identity([
        frozenset({_A}), frozenset({_A}), frozenset({_A}),
    ])
    assert rotating == {}, "a stable id is not a rotating identity"

    main = parse_rates(f"{_A}\t4\t8\n")
    pr = {_A: Failure(rate=Rate(4, 8), signatures=frozenset({"sg"}))}
    d = decide(pr, main.rates, main_signatures={_A: frozenset({"sg"})}, rotating=rotating)
    assert d.visible_exemptions(), "a stable, well-measured match is still exempt"
    assert not d.unattributable


def test_E5_a_single_run_cannot_establish_rotation():
    """One sample cannot distinguish 'moved' from 'not yet moved' — fail closed to the
    ordinary rules rather than inventing rotation."""
    assert detect_rotating_identity([frozenset({_A, _B})]) == {}


# ── the suite must load THE RAIL'S OWN FILE, never a copy ─────────────────


def test_tests_load_the_file_the_rail_execs():
    """FROM A SOURCE REPO, ONLY THE CONSUMER'S OWN COPY COUNTS.

    This suite is worth exactly what it is worth against the file the rail runs.
    `scripts/admin-merge.sh` points `EXEMPTION_PY` at `$SELF_DIR/ci_exemption.py`
    and execs it by path (line 256). If this module were ever loaded from
    somewhere else — a vendored `tools/ci_exemption.py`, a fixture, a stale
    checkout — the suite would stay green while the REAL decision module drifted:
    a false-PASS generator, the class #3756 exists to eliminate.

    Pinned as a test so the retarget cannot happen silently: repointing either
    side REDs here.
    """
    repo_root = Path(__file__).resolve().parents[1]
    rail = repo_root / "scripts" / "admin-merge.sh"
    assert rail.is_file(), f"the consumer rail is missing at {rail}"

    # `SELF_DIR` is the rail's own directory, so the module it execs is
    # scripts/ci_exemption.py — the very file loaded above.
    assert 'EXEMPTION_PY="$SELF_DIR/ci_exemption.py"' in rail.read_text(
        encoding="utf-8"
    ), "the rail no longer points EXEMPTION_PY at its own ci_exemption.py"

    assert Path(ci_exemption.__file__).resolve() == (
        repo_root / "scripts" / "ci_exemption.py"
    ).resolve(), f"the suite loaded a DIFFERENT file: {ci_exemption.__file__}"


# ==========================================================================
# #4469 — GUARD-STEP ATTRIBUTION
# ==========================================================================
#
# THE DEFECT. The id universe was pytest nodeids ONLY, so a failing run whose
# failure lived in a non-pytest GUARD STEP yielded NO id. `examined=1 /
# extracted=0` then tripped the rail's fail-closed refusal — "yielded NO
# parseable 'FAILED <nodeid>' line … This is a refusal" — and a green,
# review-clean PR could not be merged through the sanctioned path, although the
# failure was a real, attributable, and FLAKY guard owned by another lane.
#
# THE FIX under test attributes the guard-step failure as an identity in the set,
# so the PR-vs-main comparison runs exactly as it does for a test nodeid. The
# refusal is PRESERVED for a run that carries neither a nodeid nor a substantive
# annotation (the runner's own `Process completed with exit code <N>.` is not
# one — it is emitted for the pytest step too).
#
# GROUNDED IN THE REAL CAPTURE: tortoise PR #4672, run 35785085760
# (`gh run view --log-failed`, 2026-09-23). `pytest` exited rc 0; the failing
# step was the post-suite orphan guard. The echoed script SOURCE is included
# DELIBERATELY: a mid-line search for `::error::` would manufacture a second,
# `$COUNT`-bearing identity for the same run, and this fixture makes that
# regression a RED.
_GUARD_JOB = "test (b)"
_GUARD_STEP = "Assert no redislite orphans (issue"
_GUARD_KEY = (
    "guard-step::Assert-no-redislite-orphans-issue::"
    "redislite-server-leak-N-orphans-after-suite-threshold-N-issue-N-epic-N-E2E--N"
)
_GUARD_SIG = (
    "redislite server leak: <N> orphans after suite, threshold <N> "
    "(issue #<N> / epic #<N> E2E-<N>)"
)
_GUARD_RUNNER_EXIT = "##[error]Process completed with exit code 1."


def _real_capture(orphans: int = 16) -> str:
    """The production `--log-failed` shape, byte-shaped like the measured run."""
    prefix = f"{_GUARD_JOB}\t{_GUARD_STEP}\t"
    echo_source = (
        '2026-09-23T01:19:53.8474165Z \x1b[36;1m    echo "::error::redislite server'
        ' leak: $COUNT orphans after suite, threshold $THRESHOLD (issue #1005 /'
        ' epic #1647 E2E-7)"\x1b[0m'
    )
    lines = [
        # The echoed script source — the annotation marker is MID-LINE here.
        prefix + echo_source,
        prefix
        + "2026-09-23T01:19:53.8634323Z orphaned redislite servers after suite:"
        + f" {orphans} (pytest rc: 0, threshold: 12)",
        prefix
        + f"2026-09-23T01:19:53.8645102Z ##[error]redislite server leak: {orphans}"
        + " orphans after suite, threshold 12 (issue #1005 / epic #1647 E2E-7)",
        prefix + f"2026-09-23T01:19:53.8649910Z {_GUARD_RUNNER_EXIT}",
        # The aggregate gate step: the runner's generic annotation ONLY.
        "python-ci-gate\tAggregate matrix result\t2026-09-23T01:20:00.3040113Z "
        + _GUARD_RUNNER_EXIT,
    ]
    return "\n".join(lines) + "\n"


def test_guard_step_failure_is_attributed_from_the_real_capture():
    """The measured guard step becomes ONE id, with the measured signature.

    MUTATION: drop the guard pass from ``parse_failed_ids`` → ``ids == []`` and
    ``ok is False`` → RED (and the rail refuses the run forever).
    MUTATION: search for the annotation marker anywhere instead of anchoring it
    → the echoed `echo "::error::… $COUNT …"` line adds a SECOND, `$COUNT`-bearing
    id → the exact-key and one-id assertions RED.
    MUTATION: treat the runner's generic exit annotation as attribution → the
    aggregate gate step adds a third id → RED.
    """
    parsed = parse_failed_ids(_real_capture(), raw_log=True)

    assert parsed.ids == [_GUARD_KEY]
    assert parsed.guard_steps == [_GUARD_KEY]
    assert parsed.rejected == []
    assert parsed.ok is True, "an attributed run is no longer an unreadable set"


def test_guard_step_identity_masks_the_run_varying_count():
    """16 orphans and 14 orphans are the SAME guard failure.

    MUTATION: remove the integer mask from ``normalize_guard_error`` → the two
    captures yield two different keys → this REDs, and the same guard on main can
    never match the PR (the failure would read as PR-unique forever).
    """
    a = parse_failed_ids(_real_capture(16), raw_log=True)
    b = parse_failed_ids(_real_capture(14), raw_log=True)

    assert a.ids == b.ids == [_GUARD_KEY]


def test_guard_step_discrimination_is_preserved():
    """Two DIFFERENT guard errors in one step do NOT collapse into one identity.

    The integer mask is the declared trade; this pins its boundary — the error
    TEXT still discriminates, so masking numbers is not a blanket equality.
    """
    other = _real_capture().replace(
        "redislite server leak:", "redislite server leak detected:"
    )
    parsed = parse_failed_ids(other, raw_log=True)

    assert parsed.ids and parsed.ids != [_GUARD_KEY]
    assert _GUARD_KEY not in parsed.ids


def test_guard_step_failure_is_compared_against_the_main_union():
    """THE POINT: the attributed guard id participates in the decision.

    Main's own rate table carries the SAME guard identity (measured over the
    ``min_runs`` floor) with the same error shape; the PR failed it at an
    equivalent rate. Before this change there was no id to compare and the rail
    simply refused; now the decision runs and EXEMPTS it, visibly.
    """
    key = parse_failed_ids(_real_capture(17), raw_log=True).ids[0]
    main_rates = parse_rates(f"{key}\t3\t8\n")

    assert main_rates.rejected == []
    assert main_rates.rates[key] == Rate(3, 8)

    decision = decide(
        {key: Failure(rate=Rate(3, 8), signatures=frozenset({_GUARD_SIG}))},
        main_rates.rates,
        main_signatures={key: frozenset({_GUARD_SIG})},
        k_pr=8,
    )

    assert not decision.any_blocked
    assert decision.visible_exemptions(), "the guard exemption must be RECORDED"
    assert key in decision.visible_exemptions()[0]


def test_guard_step_absent_from_main_still_blocks():
    """The other direction: an id absent from main is NOT exempt — it BLOCKS.

    The change widens what is PARSEABLE, never what is EXCUSED. A guard failure
    main never carried is still a PR-unique failure.
    """
    decision = decide(
        {_GUARD_KEY: Failure(rate=Rate(3, 8), signatures=frozenset({_GUARD_SIG}))},
        {},
        main_signatures={},
        k_pr=8,
    )

    assert decision.blocked[0].blocked is True
    assert "absent from main's failure set" in decision.blocked[0].reason


def test_a_pytest_nodeid_is_never_re_keyed_as_a_guard_step():
    """NO REGRESSION on the existing id class: a FAILED nodeid stays a nodeid.

    MUTATION: route every line through the guard path → the nodeid would leave
    the set (or gain a phantom guard twin) → RED.
    """
    parsed = parse_failed_ids(f"FAILED {ID}\n", raw_log=True)

    assert parsed.ids == [ID]
    assert parsed.guard_steps == [], "a nodeid is not a guard-step identity"


def test_the_two_id_classes_coexist_and_stay_distinct():
    """A run may carry BOTH (failing tests AND a failing guard) — both count."""
    parsed = parse_failed_ids(f"FAILED {ID}\n" + _real_capture(), raw_log=True)

    assert parsed.ids == sorted([ID, _GUARD_KEY])
    assert parsed.guard_steps == [_GUARD_KEY]


def test_the_fail_closed_refusal_survives_the_widening():
    """A run carrying NEITHER a nodeid NOR a substantive annotation is REFUSED.

    This is the exact shape the refusal exists for — "the log format moved" /
    "the run failed outside the test step": pytest rc≠0 with no `FAILED` line.
    The only annotation such a run carries is the runner's own generic exit line,
    which names no failure and must NOT be an identity. Without this test, the
    widening would have silently converted every unparseable run into a
    certificate.
    """
    moved = (
        "test (a)\tRun fast test suite\t2026-09-23T01:00:00.0000000Z "
        + _GUARD_RUNNER_EXIT
        + "\n"
    )
    parsed = parse_failed_ids(moved, raw_log=True)

    assert parsed.ids == [], "the runner's own exit annotation is NOT an identity"
    assert parsed.guard_steps == []
    assert parsed.ok is False, "an unreadable failure set must still read as such"


def test_a_stripped_capture_with_no_step_head_is_not_attributable():
    """No ``<job>\t<step>\t<ts> `` head → no step → NO attribution.

    gh always emits the head, so a head-less capture is hand-made input; the
    module must not found an attribution on a step it cannot name (see
    ``_split_log_line``). Before the root-step rule, this fixture asserted an
    ``unknown``-keyed identity — exactly the step INVENTION that rule removes.

    MUTATION: re-invent the step for a head-less line
    (``guard_step_key('', …)``) → ``ids == []`` REDs.
    """
    parsed = parse_failed_ids(
        "##[error]packaging guard: wheel is missing\n", raw_log=True
    )

    assert parsed.ids == []
    assert parsed.guard_steps == []
    assert parsed.ok is False


def test_an_unparseable_test_failure_is_not_laundered_by_a_sibling_guard():
    """A run's ROOT failure cannot be replaced by a sibling annotation.

    The cycle-3 false certificate step 1c exists for: pytest fails with
    ``ImportError: no module named y`` — no ``FAILED`` line, so the run yields NO
    id — and the SAME run also carries a legitimate guard-step annotation. Under
    an unqualified widening the sibling supplies an id, ``examined > extracted``
    stops firing, and the decision certifies a run whose real failure was never
    classified. (Found by three reviewers on this PR, reproduced against the
    shipped module.)

    The ROOT failing step — the first the runner marked — is the pytest step, and
    it yields nothing, so the run contributes NO identity of any kind.

    MUTATION: drop the ``failing[0] not in evidence`` condition → ``ids == []``
    REDs (and ``guard_steps == []`` with it).
    """
    mixed = (
        "test (a)\tRun fast test suite\t2026-09-23T01:00:00.0000000Z "
        "E   ImportError: no module named y\n"
        "test (a)\tRun fast test suite\t2026-09-23T01:00:01.0000000Z "
        + _GUARD_RUNNER_EXIT
        + "\n"
        + _real_capture()
    )
    parsed = parse_failed_ids(mixed, raw_log=True)

    assert parsed.ids == [], "the root failing step yielded nothing to attribute"
    assert parsed.guard_steps == []
    assert parsed.ok is False, "the rail must still REFUSE this run (step 1c)"


def test_a_same_named_step_in_another_matrix_leg_is_not_evidence():
    """Two matrix legs run same-NAMED steps — the step is (job, step), not a name.

    Cycle-2 review, reproduced: with the bookkeeping keyed on the step NAME alone,
    leg ``a``'s unparseable failure was attested by leg ``b``'s guard annotation
    (same step name, different job), so the run was attributed and leg ``a``'s real
    failure stayed invisible. (The ``E   `` clause also refuses this capture; the
    keying must too — see the non-pytest fixture below, which has no ``E   ``.)

    MUTATION: key ``failing``/``evidence`` on the step name only → ``ids == []``
    REDs.
    """
    collision = (
        "test (a)\tRun fast test suite\t2026-09-23T01:00:00.0000000Z "
        "E   ImportError: no module named y\n"
        "test (a)\tRun fast test suite\t2026-09-23T01:00:01.0000000Z "
        + _GUARD_RUNNER_EXIT
        + "\n"
        "test (b)\tRun fast test suite\t2026-09-23T01:00:02.0000000Z "
        "##[error]packaging guard: wheel is missing\n"
        "test (b)\tRun fast test suite\t2026-09-23T01:00:03.0000000Z "
        + _GUARD_RUNNER_EXIT
        + "\n"
    )
    parsed = parse_failed_ids(collision, raw_log=True)

    assert parsed.ids == [], "a sibling LEG's step name is not the root failure"
    assert parsed.ok is False


def test_a_same_named_step_in_another_matrix_leg_is_not_evidence_without_e_line():
    """The same collision with NO pytest-shaped line: the (job, step) key refuses.

    Isolates the keying clause from the ``E   `` clause — a non-pytest unparseable
    failure in leg ``a`` must not be attested by leg ``b``'s same-named step.
    """
    collision = (
        "test (a)\tRun fast test suite\t2026-09-23T01:00:00.0000000Z "
        "ImportError: no module named y\n"
        "test (a)\tRun fast test suite\t2026-09-23T01:00:01.0000000Z "
        + _GUARD_RUNNER_EXIT
        + "\n"
        "test (b)\tRun fast test suite\t2026-09-23T01:00:02.0000000Z "
        "##[error]packaging guard: wheel is missing\n"
        "test (b)\tRun fast test suite\t2026-09-23T01:00:03.0000000Z "
        + _GUARD_RUNNER_EXIT
        + "\n"
    )
    parsed = parse_failed_ids(collision, raw_log=True)

    assert parsed.ids == [], "the ROOT leg failed and yielded nothing"
    assert parsed.ok is False


def test_a_pytest_failure_line_must_yield_a_nodeid_not_an_annotation():
    """A step showing pytest's own failure output must produce a NODEID.

    Cycle-2 review, reproduced: when the ROOT step both fails unparseably
    (``E   ImportError``) and prints a wrapper annotation, the annotation satisfied
    the root condition and ``decide`` certified the run off a key that never named
    the failure. An annotation is not pytest's classification.

    MUTATION: drop the ``e_line_steps - nodeid_steps`` clause → ``ids == []``
    REDs.
    """
    wrapped = (
        "test (a)\tRun fast test suite\t2026-09-23T01:00:00.0000000Z "
        "E   ImportError: no module named y\n"
        "test (a)\tRun fast test suite\t2026-09-23T01:00:01.0000000Z "
        "##[error]tests failed\n"
        "test (a)\tRun fast test suite\t2026-09-23T01:00:02.0000000Z "
        + _GUARD_RUNNER_EXIT
        + "\n"
    )
    parsed = parse_failed_ids(wrapped, raw_log=True)

    assert parsed.ids == [], "pytest reported a failure the parser did not classify"
    assert parsed.ok is False


def test_an_explained_pytest_failure_line_does_not_refuse_the_run():
    """The ``E   `` clause is bound to the NODEID, not to the shape of any text.

    A parsed nodeid explains pytest's output for its step, so a run carrying both
    a nodeid and ``E   `` lines is fully attributed — the clause must not become a
    blanket refusal of every pytest log.
    """
    parsed = parse_failed_ids(
        f"test (a)\tRun fast test suite\t2026-09-23T01:00:00.0000000Z "
        f"E   AssertionError: 1 != 2\n"
        f"test (a)\tRun fast test suite\t2026-09-23T01:00:01.0000000Z FAILED {ID}\n",
        raw_log=True,
    )

    assert parsed.ids == [ID]


_RUNNER_WRAPPERS = (
    "##[error]Process completed with exit code 1.",
    "##[error]Bash exited with code '1'.",
    "##[error]The process '/usr/bin/bash' failed with exit code 1.",
    "##[error]Docker failed with exit code 1",
    "##[error]Failed to run container step: exec format error",
    "##[error]Failed to initialize containers, pull access denied",
    "##[error]The action 'actions/checkout@v4' has timed out after 10 minutes.",
)


@pytest.mark.parametrize("wrapper", _RUNNER_WRAPPERS)
def test_no_runner_or_hook_wrapper_is_ever_an_identity(wrapper):
    """EVERY harness wrapper is excluded — and the list is pinned in full.

    Cycle-3 review, reproduced on the container hooks: `Docker failed with exit
    code 1` was absent from a three-entry denylist, so a container step that failed
    for a reason the parser did not classify became a
    `guard-step::…Docker-failed-with-exit-code-N` identity, satisfied
    `examined > extracted`, and could then be EXEMPTED off main's own same wrapper —
    a false certificate from a live lane shape. The parameters are the harness's
    measured forms; a missing one costs BOTH roles at once (the exclusion, and the
    "the runner marked this step failed" signal).

    MUTATION: drop a form from `_RUNNER_GENERIC_ANNOTATIONS` → its parameter REDs.
    """
    parsed = parse_failed_ids(
        f"test (a)\tRun tests in container\t2026-09-23T01:00:00.0000000Z {wrapper}\n",
        raw_log=True,
    )

    assert parsed.ids == [], f"{wrapper!r} became a failure identity"
    assert parsed.ok is False


def test_colliding_step_slug_pairs_do_not_attest_each_other():
    """The unit is the RAW (job, step) pair — ``_slug`` is lossy, so it would fuse them.

    Cycle-3 review, reproduced: ``_slug('test (py 3.12)') == _slug('test (py-3.12)')``,
    so slugged units collapsed and one leg's annotation attested the other leg's
    unparseable failure. A PR author edits ``.github/workflows``, so a step named
    ``Run-tests`` beside ``Run tests`` is author-choosable.

    MUTATION: build the unit as ``f"{_slug(job)}::{_slug(step)}"`` → ``ids == []``
    REDs (the colliding leg's annotation gets attributed).
    """
    capture = (
        "test (py 3.12)\tGuard\t2026-09-23T01:00:00.0000000Z "
        "ImportError: no module named y\n"
        "test (py 3.12)\tGuard\t2026-09-23T01:00:01.0000000Z "
        + _GUARD_RUNNER_EXIT
        + "\n"
        "test (py-3.12)\tGuard\t2026-09-23T01:00:02.0000000Z "
        "##[error]redislite server leak: 16 orphans after suite, threshold 12\n"
        "test (py-3.12)\tGuard\t2026-09-23T01:00:03.0000000Z "
        + _GUARD_RUNNER_EXIT
        + "\n"
    )
    parsed = parse_failed_ids(capture, raw_log=True)

    assert parsed.ids == [], "a slug collision fused two different (job, step) pairs"
    assert parsed.ok is False


def test_a_tab_inside_a_step_name_does_not_hide_the_guard_failure():
    """The guard pass recovers the prefix the NODEID pass uses (greedy fallback).

    A tab inside a step name defeated the field split, so the guard pass silently
    skipped every line of that step while the nodeid pass (which uses the greedy
    ``_LOG_PREFIX_RE``) parsed it — the two passes disagreeing about one capture,
    which is the permanent false refusal #4469 exists to remove.
    """
    parsed = parse_failed_ids(
        "test\t(a)\tGuard step\t2026-09-23T01:00:00.0000000Z "
        "##[error]redislite server leak: 16 orphans after suite, threshold 12\n"
        "test\t(a)\tGuard step\t2026-09-23T01:00:01.0000000Z "
        + _GUARD_RUNNER_EXIT
        + "\n",
        raw_log=True,
    )

    assert parsed.ids == [
        "guard-step::a-Guard-step::redislite-server-leak-N-orphans-after-suite-threshold-N"
    ]


def test_every_runner_failure_marker_form_marks_the_step_failed():
    """All three runner forms are recognised, INCLUDING the quoted exit code.

    ``_runner_step_failure`` is both the generator's exclusion list and the only
    detector of "the runner marked this step failed"; a form missing from the list
    costs BOTH, silently refusing a genuine guard run. The runner emits
    ``Bash exited with code '1'.`` for a ``shell: bash`` step — quoted — so the
    quoted code must parse.
    """
    generic = normalize_guard_error("redislite server leak: 16 orphans")
    for marker in (
        "##[error]Process completed with exit code 1.",
        "##[error]Bash exited with code '1'.",
        "##[error]The process '/usr/bin/bash' failed with exit code 1.",
        "##[error]Docker failed with exit code 1",
    ):
        parsed = parse_failed_ids(
            "test (b)\tAssert no redislite orphans (issue\t2026-09-23T01:19:53.8645102Z "
            + "##[error]redislite server leak: 16 orphans\n"
            "test (b)\tAssert no redislite orphans (issue\t2026-09-23T01:19:53.8649910Z "
            + marker
            + "\n",
            raw_log=True,
        )
        assert parsed.ids == [guard_step_key("Assert no redislite orphans (issue", generic)], (
            f"the runner marker {marker!r} did not mark its step failed"
        )


def test_declared_residual_an_unparseable_failure_with_no_pytest_signal():
    """DECLARED RESIDUAL (agent-infra #1366) — pinned, so closing it is a RED.

    An unparseable failure that leaves NO ``E   `` line and sits in a step OTHER
    than the root is invisible: the guard root is attributed first, and nothing
    marks the later step's failure except prose. This is the honest, narrow form
    of the residual — the pytest-shaped and same-named-step variants are refused
    by the ``E   `` and ``(job, step)`` clauses above. Closing the class needs
    per-step conclusions from the run metadata (#1366); a capture alone cannot tell
    a consequence step from an unparseably-failed one.
    """
    residual = _real_capture() + (
        "test (a)\tDeploy preview\t2026-09-23T01:00:02.0000000Z "
        "ImportError: no module named y\n"
        "test (a)\tDeploy preview\t2026-09-23T01:00:03.0000000Z "
        + _GUARD_RUNNER_EXIT
        + "\n"
    )
    parsed = parse_failed_ids(residual, raw_log=True)

    assert parsed.ids == [_GUARD_KEY], (
        "the guard is the ROOT failing step so it is attributed — the residual is "
        "that a LATER unparseable, pytest-signal-free failure is invisible; #1366"
    )


# ── a NON-NODEID failure identity must be COMPARED, not REFUSED (#6798) ────
# MEASURED DEFECT (main @ 4eb27bc0b, run 36806577265; reproduced on a live run):
#
#   `tools/ci-failure-set.sh --commit-rows <sha>` reported
#       examined=1  extracted=0
#     for a run whose ONLY failure evidence was a pytest COLLECTION ERROR:
#       ERROR tests/test_gmm_proofs.py - AttributeError: partially initialized
#       module 'torch' has no attribute 'Tensor' (most likely due to a circular import)
#     and, on the brief's shard, a WATCHDOG KILL with no nodeid at all:
#       ==================== WATCHDOG: pytest killed after 15m
#       (0 passed, 0 failed, 0 errored so far) ====================
#       ==================== pytest exit code: 137 ====================
#
# `admin-merge.sh` step 1c refuses while `extracted < examined`:
#
#     if [ "$pr_extracted" -lt "$pr_examined" ]; then … exit 1
#
# and it has NO exit: a killed leg can never produce a nodeid, so a
# clean-reviewed PR is refused forever. Both causes are ONE defect — a failing
# run that yields no `::nodeid` — and one fix: admit a STABLE, COMPARABLE
# identity from evidence the nodeid pass cannot shape-check, exactly as the
# GUARD-STEP pass (#4469) already does for annotations.
#
# WHY IT IS FAIL-CLOSED: main's union is the EXEMPTION ALLOWLIST, so a PR-side
# identity only excuses a failure main is ALSO red on. A PR that breaks
# collection on a file main collects fine contributes an identity main does not
# carry, so it stays BLOCKED — the comparison is untouched; only its INPUT is
# corrected. (This is the guard-step argument, unchanged.)


# THE KILL BANNER, exactly as the runner's failed-step log carries it. Note the
# `<job>\t<step>\t<ts>Z ` head: that is what makes it a RECORD in a raw log.
_KILL_HEAD = (
    "test (h)\tRun fast test suite (slow files run in the test-slow job)\t"
    "2026-10-01T02:57:36.4464344Z "
)
_KILL_BANNER_137 = (
    "==================== WATCHDOG: pytest killed after 15m "
    "(0 passed, 0 failed, 0 errored so far) — last test lines above "
    "===================="
)
_KILL_BANNER_ZERO_ZERO = (
    "==================== WATCHDOG: pytest killed after 15m "
    "(75 passed, 0 failed, 0 errored so far) — last test lines above "
    "===================="
)
_COLLECT_ERROR = (
    "ERROR tests/test_gmm_proofs.py - AttributeError: partially initialized "
    "module 'torch' has no attribute 'Tensor' (most likely due to a circular import)"
)


def _log(*lines: str) -> str:
    """A raw `gh run view --log-failed` capture: every line carries the head."""
    return "".join(_KILL_HEAD + line + "\n" for line in lines)


def test_6798_a_watchdog_killed_leg_yields_a_comparable_identity():
    """(a) THE UNBLOCK: a killed leg is not an un-measured surface.

    Measured: the kill banner carries NO nodeid, so the nodeid pass yields
    nothing, `extracted` stays 0 against `examined=1`, and step 1c refuses with
    no exit. The kill IS the failure identity — and it must be STABLE, so the
    identity is keyed on the pytest watchdog, not on the shard, the minute
    count, or the tick's passed/failed counters (all of which move run to run
    and would make main's baseline un-matchable — the rotating-identity class).
    """
    parsed = parse_failed_ids(_log(_KILL_BANNER_137), raw_log=True)

    assert parsed.ids == ["watchdog-kill::pytest"], (
        "a watchdog-killed leg must yield a comparable identity, or the rail "
        "refuses it forever (§1c: extracted < examined, exit 1)"
    )
    assert parsed.ok is True, "the set is READ, not empty: the run is attributable"
    assert parsed.rejected == [], "the banner is a RECORD, never a dropped token"
    assert parsed.non_nodeid == ["watchdog-kill::pytest"], (
        "the kill must be reported AS a non-nodeid attribution so the rail can "
        "say WHICH signal it read (a kill is re-runnable; a collection error is "
        "the PR's own breakage — the remedies differ)"
    )


def test_6798_the_kill_identity_does_not_track_the_tick_counters():
    """THE STABILITY REQUIREMENT: 0 passed and 75 passed name the SAME id.

    The banner's passed/failed/errored counters are a snapshot of the tick the
    watchdog fired on. Keying the identity on them would make it rotate between
    runs, so it could never match main's baseline and EVERY killed leg would
    read as "unique to this PR" — the #3756 permanent-false-refusal, rebuilt.
    """
    zero = parse_failed_ids(_log(_KILL_BANNER_137), raw_log=True)
    mid = parse_failed_ids(_log(_KILL_BANNER_ZERO_ZERO), raw_log=True)

    assert zero.ids == mid.ids == ["watchdog-kill::pytest"], (
        "the identity must not vary with the kill tick's counters"
    )


def test_6798_a_killed_leg_with_REPORTED_FAILURES_is_not_a_bare_kill():
    """FAIL-CLOSED: a kill is a bare failure ONLY at zero failures.

    A pytest run killed AFTER failures have been reported has real nodeids, and
    those are the PR's failures. Emitting a bare `watchdog-kill::pytest` there
    would let a genuine assertion failure ride an environmental exemption — the
    one direction this must never open.
    """
    banner_with_failures = (
        "==================== WATCHDOG: pytest killed after 15m "
        "(120 passed, 3 failed, 2 errored so far) — last test lines above "
        "===================="
    )
    parsed = parse_failed_ids(_log(banner_with_failures), raw_log=True)

    assert "watchdog-kill::pytest" not in parsed.ids, (
        "a kill at 3 failed / 2 errored is NOT a bare kill — those failures "
        "must be named by their nodeids, never excused as environmental"
    )


def test_6798_the_echoed_script_source_does_not_emit_a_kill_identity():
    """THE MEASURED TRAP: the workflow ECHOES the banner's own source line.

    `--log-failed` contains the shell source — measured at run 36809707842 line
    85, the letter-for-letter text `echo "==================== WATCHDOG: pytest
    killed after 15m …"`. A substring match fires on EVERY run, green included,
    and would exempt the whole fleet unconditionally. The record must be the
    BANNER (the runner's own output line), never its source echo.
    """
    echoed_source = (
        "\x1b[36;1m  echo \"==================== WATCHDOG: pytest killed after "
        "15m ($passed passed, $failed failed, $errored errored so far) — last "
        "test lines above ====================\"\x1b[0m"
    )
    parsed = parse_failed_ids(_log(echoed_source), raw_log=True)

    assert "watchdog-kill::pytest" not in parsed.ids, (
        "the echoed shell source names unset variables, not a measurement — "
        "emitting an id here exempts every run repo-wide"
    )


def test_6798_a_kill_banner_at_any_budget_is_recognised():
    """The MINUTE COUNT is not fixed — `test-slow` kills at 10m, `test` at 15m.

    MEASURED: run 36811187065's echoed source carries a 10m banner for the
    `test-slow` job while the `test` job's is 15m, so a pattern pinned to one
    budget silently misses every kill on the other leg — a fix that fires on the
    shard that was measured tonight and not on the next one, which is the
    per-shard failure mode (#1266 -> #1371 -> #3395 -> #6145).
    """
    ten_minute = (
        "==================== WATCHDOG: pytest killed after 10m "
        "(40 passed, 0 failed, 0 errored so far) — last test lines above "
        "===================="
    )
    parsed = parse_failed_ids(_log(ten_minute), raw_log=True)

    assert parsed.ids == ["watchdog-kill::pytest"], (
        "the kill identity must not be pinned to one watchdog budget"
    )


def test_6798_a_FAILED_file_level_record_is_NOT_a_collection_error():
    """THE KEYWORD IS LOAD-BEARING: pytest emits collection errors under `ERROR`.

    `FAILED tests/x.py` with no `::` is a malformed/truncated record, and the
    drop accounting exists precisely for it (`FAILED may` is the measured form).
    Admitting any `.py`-suffixed payload would let a truncated nodeid — whose
    module happens to end in `.py` — buy an identity, and the shape check is the
    only thing standing between the set and the #3756 leak.
    """
    parsed = parse_failed_ids(_log("FAILED tests/test_gmm_proofs.py"), raw_log=True)

    assert parsed.ids == [], (
        "only pytest's ERROR-led collection record is an attribution; a "
        "file-level FAILED record stays a DROP"
    )
    assert len(parsed.rejected) == 1, "and it must be COUNTED, as a drop"


def test_6798_b_an_unattributable_run_that_was_NOT_killed_still_blocks():
    """(b) THE REFUSAL THAT MUST SURVIVE — the hole-closer.

    A genuinely unattributable run (prose, no nodeid, no kill banner) must
    yield NOTHING, so `extracted < examined` still refuses it. If this test
    passes with an id in the set, the change has opened the exact hole #6798
    was mis-diagnosed against and is WRONG.
    """
    unattributable = _log(
        "ImportError: no module named y",
        "##[error]Process completed with exit code 1.",
    )
    parsed = parse_failed_ids(unattributable, raw_log=True)

    assert parsed.ids == [], (
        "an unattributable, un-killed run must keep its zero-residual refusal"
    )
    assert parsed.ok is False, "zero ids from no evidence must not read as a valid set"


def test_6798_c_a_parseable_nodeid_is_unchanged_by_the_new_pass():
    """(c) NO REGRESSION: the nodeid path is untouched.

    A leg that fails WITH a nodeid must produce exactly that nodeid — the new
    pass may not add, rename, or swallow it.
    """
    parsed = parse_failed_ids(_log(f"FAILED {ID}"), raw_log=True)

    assert parsed.ids == [ID], "the nodeid path must be byte-for-byte unchanged"


def test_6798_a_collection_error_yields_a_comparable_identity():
    """THE SECOND MEASURED CAUSE — same defect, same fix.

    Reproduced live: a run whose only failure was a collection error produced
    `examined=1 extracted=0`. pytest's record is `ERROR <path> - <reason>` — a
    FILE-level identity the nodeid pass cannot address. The reason string
    VARIES run to run (it is an exception message), so the identity is keyed on
    the FILE, which is stable.
    """
    parsed = parse_failed_ids(_log(_COLLECT_ERROR), raw_log=True)

    assert parsed.ids == ["collect-error::tests/test_gmm_proofs.py"], (
        "a collection error is an attribution, not an unattributable token"
    )
    assert parsed.rejected == [], (
        "it must be EXTRACTED, not dropped — a drop still marks the set CLIPPED"
    )
    assert parsed.non_nodeid == ["collect-error::tests/test_gmm_proofs.py"], (
        "the id must ALSO be recorded per-KIND, or the report prints "
        "`non-nodeid=0` beside an id that came from exactly that pass and the "
        "operator reads which signal it was backwards"
    )


def test_6798_a_collection_error_identity_is_file_scoped_not_reason_scoped():
    """STABILITY: the same file with a different exception is the SAME id."""
    other_reason = "ERROR tests/test_gmm_proofs.py - ModuleNotFoundError: No module named 'x'"
    a = parse_failed_ids(_log(_COLLECT_ERROR), raw_log=True)
    b = parse_failed_ids(_log(other_reason), raw_log=True)

    assert a.ids == b.ids, "an identity that tracks the exception message can never match main"


def test_6798_an_id_file_admits_neither_identity():
    """SCOPE: both passes are RAW-LOG only (as the guard-step pass is).

    An id FILE is the failure set already — an `ERROR <path>` or a banner line
    there is malformed input, not evidence, and must stay REJECTED so a
    hand-written file cannot buy an identity.
    """
    for line in (_COLLECT_ERROR, _KILL_BANNER_137):
        parsed = parse_failed_ids(line + "\n", raw_log=False)
        assert parsed.ids == [], f"id-file mode must not admit {line[:40]!r}"
        assert parsed.rejected == [line], "an id file's bad record is a DROP, not prose"


# ── THE DECISION, not just the parser (verifier-found gap) ────────────────
# The FIRST fix corrected only the `ids` half. The rail reads TWO doors, and
# `decide` compares SIGNATURES with a subset rule (`_signatures_overlap`), which
# returns False when EITHER side is empty. So an id with no signature does not
# "compare" at all — it BLOCKS. Worse, `ci_failure-set.sh:839` runs the
# signature extractor inside `if [ -n "$ids" ]` and treats a non-zero exit as
# FATAL, and `_cmd_signatures` returns non-zero when the capture yields no id —
# so an ids-only fix RELOCATED the per-run refusal into the signature door.
# These tests exercise the decision, which the unit suite had not.


def test_6798_the_signature_door_emits_the_same_non_nodeid_universe():
    """BOTH doors must agree — an id signed by one door only BLOCKS.

    `ci-failure-set.sh` calls `ids` and then, only when ids is non-empty,
    `signatures`. A non-zero exit from that second call is FATAL for the run, so
    "ids only" is not a partial fix: it is the SAME refusal with a new message.
    """
    capture = _log(_COLLECT_ERROR)
    ids_door = parse_failed_ids(capture, raw_log=True)
    sig_door = parse_pr_failure_text(capture)

    assert sig_door.ok is True, (
        "the signatures CLI returns 0 only when ok — False here makes "
        "ci-failure-set.sh abort the run as a fatal extraction failure"
    )
    assert sig_door.ids == ids_door.ids == ["collect-error::tests/test_gmm_proofs.py"]
    assert sig_door.non_nodeid == ["collect-error::tests/test_gmm_proofs.py"]
    assert sig_door.rejected == [], (
        "a non-empty `rejected` marks the set CLIPPED — and the OTHER door "
        "already calls this line extracted, so the two must not disagree"
    )
    assert sig_door.signatures["collect-error::tests/test_gmm_proofs.py"] == frozenset(
        {"collect-error"}
    )


def test_6798_the_signature_door_signs_the_watchdog_kill():
    """The kill must be signed by the same door, and signed STABLY."""
    sig_door = parse_pr_failure_text(_log(_KILL_BANNER_137))

    assert sig_door.ok is True
    assert sig_door.ids == ["watchdog-kill::pytest"]
    assert sig_door.signatures["watchdog-kill::pytest"] == frozenset({"watchdog-kill"})


def test_6798_the_carve_out_banner_is_recognised():
    """A third REACHABLE banner shape (tortoise python-ci.yml:1810).

    `WATCHDOG: carve-out pytest killed after 35m (…)` — a pattern pinned to the
    bare `WATCHDOG: pytest killed after` silently misses it, so a carve-out kill
    stays zero-id: the same permanent refusal, one shape over.
    """
    carve_out = (
        "==================== WATCHDOG: carve-out pytest killed after 35m "
        "(12 passed, 0 failed, 0 errored so far) ===================="
    )
    parsed = parse_failed_ids(_log(carve_out), raw_log=True)

    assert parsed.ids == ["watchdog-kill::pytest"], (
        "the carve-out leg is a reachable kill shape and must be attributed"
    )


def test_6798_a_non_nodeid_identity_is_COMPARED_not_BLOCKED():
    """THE POINT OF THE WHOLE CHANGE, proven at the DECISION.

    With main carrying the same identity, the PR's occurrence is EXEMPT — which
    is what the brief means by "the rail does not permanently refuse". A parser
    result that never reaches this state has fixed nothing.
    """
    capture = _log(_KILL_BANNER_137)
    ids = parse_failed_ids(capture, raw_log=True).ids
    sigs = parse_pr_failure_text(capture).signatures
    assert ids == ["watchdog-kill::pytest"] and "watchdog-kill::pytest" in sigs

    # EQUAL rates: the question here is REFUSAL vs COMPARISON, not severity. The
    # first version of this test used a PR rate 1.5x main's and the decision
    # (correctly) blocked on the RATE — which is the comparison working, not a
    # refusal. Making the rates equal isolates the thing under test.
    pr = {i: Failure(rate=Rate(2, 8), signatures=sigs[i]) for i in ids}
    main_rates = {i: Rate(2, 8) for i in ids}

    d = decide(pr, main_rates, main_signatures={i: sigs[i] for i in ids}, k_pr=8)

    assert not d.any_blocked, (
        f"a non-nodeid identity main is ALSO red on at the same rate must be "
        f"exempt, not blocked; blocked={[(v.nodeid, v.reason) for v in d.blocked]}"
    )


def test_6798_a_non_nodeid_identity_main_never_had_STILL_BLOCKS():
    """FAIL-CLOSED, at the decision: the allowlist direction is unchanged.

    A PR whose collection error main is NOT red on is the PR's own breakage and
    must BLOCK. If this passes as exempt, the change has opened the hole.
    """
    capture = _log(_COLLECT_ERROR)
    ids = parse_failed_ids(capture, raw_log=True).ids
    sigs = parse_pr_failure_text(capture).signatures

    pr = {i: Failure(rate=Rate(3, 8), signatures=sigs[i]) for i in ids}
    # main is GREEN for this file: zero rate, no signature entry.
    d = decide(pr, {}, main_signatures={}, k_pr=8)

    assert d.any_blocked, (
        "an identity main never carried must block — the exemption set is "
        "main's union, and this id is not in it"
    )


def test_6798_a_KILL_does_not_excuse_a_NAMED_test_failure():
    """CRITICAL fail-open check: the kill identity must not launder a nodeid.

    A PR that fails a real test AND was also killed carries BOTH ids. The kill
    being exempt must not exempt the named failure — the subset rule requires
    EVERY PR signature to be on main, and main has no signature for that test.
    """
    # A REAL failure line carries a detail (` - <reason>`); without one the nodeid
    # is UNSIGNED and blocks for a DIFFERENT reason, which would make this test
    # pass or fail for the wrong cause.
    capture = _log(_KILL_BANNER_137, f"FAILED {ID} - AssertionError: boom")
    ids = parse_failed_ids(capture, raw_log=True).ids
    sigs = parse_pr_failure_text(capture).signatures

    assert "watchdog-kill::pytest" in ids and ID in ids, "both must be present"
    assert ID in sigs, "the named failure must be SIGNED, or it blocks unsigned"

    pr = {i: Failure(rate=Rate(2, 8), signatures=sigs[i]) for i in ids}
    # main was killed too, but never failed ID.
    main_rates = {"watchdog-kill::pytest": Rate(1, 8)}
    main_sigs = {"watchdog-kill::pytest": frozenset({"watchdog-kill"})}

    d = decide(pr, main_rates, main_signatures=main_sigs, k_pr=8)

    assert d.any_blocked, (
        "the kill must not clean the sheet for a named test failure — a PR that "
        "asserted false must stay blocked"
    )


# ── THE THIRD LAYER: the ROW / RATE doors (verifier round-2 finding) ───────
# Round 2 found that fixing both PARSERS was still not enough, and that the
# failure mode was WORSE than the refusal it replaced. `is_failure_key_loose`
# gated the row doors and admitted only nodeids and guard-step keys, so the new
# ids were REJECTED: `parse_failure_rows` dropped the PR's OWN row, `decide` saw
# an EMPTY PR set, and the verdict became `CLEAN blocked=0 rejected=1`. A red PR
# certified clean and MERGED — a silent false PASS, strictly worse than the
# permanent refusal. Measured on the real CLI, before and after.
#
# Every unit test above still passed through this, because they build `Failure`
# dicts by hand and never exercise the row parsers. Hence these.








def test_6798_a_kill_only_PR_row_is_NOT_silently_dropped():
    """THE SILENT FALSE PASS ITSELF, at the door that produced it.

    Before the fix this returned `failures == {}` with the row in `rejected`, and
    the rail reads an empty PR set as "clean" — it does NOT read `rejected`.
    """
    rows = "watchdog-kill::pytest\t1\t3\twatchdog-kill\n"
    parsed = parse_failure_rows(rows)

    assert set(parsed.failures) == {"watchdog-kill::pytest"}, (
        f"the PR's own row must not be dropped (rejected={parsed.rejected}) — an "
        f"empty PR set reads as CLEAN to the rail"
    )
    assert parsed.rejected == []
    assert parsed.failures["watchdog-kill::pytest"].signatures == frozenset(
        {"watchdog-kill"}
    )


def test_6798_main_rates_admit_the_non_nodeid_families():
    """F6: main's rate row must survive, or main reads empty and always BLOCKS.

    ⛔ AND EVERY PRODUCED FAMILY IS COVERED (#2648 review). `runner::` and `bash-shard::`
    were both produced by this module and rejected here, so main's row vanished and the PR
    read uniquely red — measured on the real CLI, for a shape this vector already existed
    for.
    """
    parsed = parse_rates(
        "watchdog-kill::pytest\t1\t3\n"
        "runner::python-ci\t3\t8\n"
        "bash-shard::scripts/a.test.sh\t2\t8\n"
    )

    for key in (
        "watchdog-kill::pytest",
        "runner::python-ci",
        "bash-shard::scripts/a.test.sh",
    ):
        assert key in parsed.rates, (
            f"main's rate row was dropped for {key!r} (rejected={parsed.rejected}) — with "
            f"main empty, the COMPARISON half cannot work in either direction"
        )
    assert parsed.rejected == []


def test_6798_a_collection_error_rate_row_survives_main_side():
    """The other family, on main's side, through the strict predicate."""
    parsed = parse_rates("collect-error::tests/test_a.py\t2\t4\n")

    assert "collect-error::tests/test_a.py" in parsed.rates
    assert parsed.rejected == []


def test_6798_main_signature_rows_admit_the_non_nodeid_families():
    """The main-side signature table is a separate door and needs it too."""
    sigs = parse_signature_rows(
        "watchdog-kill::pytest\twatchdog-kill\n"
        "runner::python-ci\trunner-aggregate\n"
        "bash-shard::scripts/a.test.sh\tbash-shard\n"
    )

    assert sigs.get("watchdog-kill::pytest") == frozenset({"watchdog-kill"}), (
        "a dropped main signature fails `_signatures_overlap` closed"
    )
    assert sigs.get("runner::python-ci") == frozenset({"runner-aggregate"}), sigs
    assert sigs.get("bash-shard::scripts/a.test.sh") == frozenset({"bash-shard"}), sigs


# ==========================================================================
# RUNNER AGGREGATES — a JS/TS suite's own failure line (measured 2026-10-19)
# ==========================================================================
#
# WHY. The parser's universe was pytest nodeids, guard-step annotations and the
# collection-error/kill evidence. A JS suite (`extensions/**/test-*.mjs`) has none
# of those: it prints `❌ <case>: …` lines and one aggregate
# `❌ <label>: N passed, M failed, K skipped`. So EVERY PR whose CI carried a
# failing extension test hit "yielded NO parseable failure identity" — a refusal,
# not a comparison — and nothing could merge while main carried one (measured: main's
# own tip was red on `test-discard-gate`, 2026-10-19).
#
# The class is ADDITIVE by construction: a pass that appends identities can make the
# failing set bigger (a PR then fails to certify as "not new") but can never make it
# smaller, so it cannot fail open. These cases pin that direction, the refusal to
# attribute a PASS line, and the declared FILE-COARSE granularity.

_RUNNER_FAIL = "❌ test-discard-gate: 470 passed, 2 failed, 0 skipped"
_RUNNER_PASS = "✅ test-discard-gate: 472 passed, 0 failed, 0 skipped"


def test_runner_aggregate_yields_an_identity():
    """A failing JS runner aggregate IS attributable — the refusal it caused is gone."""
    ids, sigs = ci_exemption.runner_aggregate_failures(_RUNNER_FAIL)
    assert ids == ["runner::test-discard-gate"]
    assert sigs["runner::test-discard-gate"] == frozenset({ci_exemption._RUNNER_AGG_SIG})


def test_runner_pass_line_yields_no_identity():
    """⛔ A GREEN aggregate must never enter the failure set (the false-attribution direction)."""
    ids, sigs = ci_exemption.runner_aggregate_failures(_RUNNER_PASS)
    assert ids == [] and sigs == {}


def test_runner_identity_never_contains_a_count_or_a_case():
    """The identity must be stable across runs — a count changes with the suite's size."""
    a, _ = ci_exemption.runner_aggregate_failures("❌ test-x: 10 passed, 1 failed, 0 skipped")
    b, _ = ci_exemption.runner_aggregate_failures("❌ test-x: 999 passed, 7 failed, 3 skipped")
    assert a == b == ["runner::test-x"]


def test_runner_ids_door_and_signatures_door_agree():
    """§4.6 compares signatures; an id signed by one door only would fail closed and BLOCK."""
    log = "\n".join([_RUNNER_FAIL, "✅ test-other: 5 passed, 0 failed, 0 skipped"])
    parsed_ids = ci_exemption.parse_failed_ids(log, raw_log=True)
    parsed_sigs = ci_exemption.parse_pr_failure_text(log)
    assert parsed_ids.runner == parsed_ids.ids == ["runner::test-discard-gate"]
    assert parsed_sigs.runner == parsed_sigs.ids == ["runner::test-discard-gate"]
    assert parsed_sigs.signatures["runner::test-discard-gate"] == frozenset(
        {ci_exemption._RUNNER_AGG_SIG}
    )


def test_runner_aggregate_is_file_coarse_and_declared():
    """Two failures inside ONE runner collapse to one identity — the declared residual.

    Pinned as a BEHAVIOUR so the coarseness is a decision an operator can see, not an
    accident: the identity is `runner::<label>`, never `runner::<label>::<case>`.
    """
    log = "\n".join([
        "❌ B12b2: a case failed",
        "❌ C1: another case failed",
        _RUNNER_FAIL,
    ])
    parsed = ci_exemption.parse_failed_ids(log, raw_log=True)
    assert parsed.runner == ["runner::test-discard-gate"]
    assert len(parsed.runner) == 1


def test_runner_aggregate_reads_the_real_actions_capture_shape():
    """The capture the rail actually reads: `<job>\\t<step>\\t<ts>Z ` prefix, and the
    runner wraps the label in markdown BOLD (`❌ **label**: …`).

    Both are properties of the LOG, not of the runner: an anchored pattern that ignores
    them matches nothing against the capture it exists for — the "fix that never fires"
    class this module warns about elsewhere. Measured on the 2026-10-19 `verify` run.
    """
    for line in (
        "bash-suites\tExt tests\t2026-10-19T09:31:07.6Z ❌ test-discard-gate: 470 passed, 2 failed, 0 skipped",
        "bash-suites\tExt tests\t2026-10-19T09:31:07.6Z ❌ **test-discard-gate**: 470 passed, 2 failed, 0 skipped",
        # the shape the runner ACTUALLY renders (measured in that log): the emoji and the
        # label are separately bolded, so the pair appears twice with a space between
        "bash-suites\tExt tests\t2026-10-19T09:31:07.6Z ❌ ** **test-discard-gate**: 470 passed, 2 failed, 0 skipped",
    ):
        ids, _ = ci_exemption.runner_aggregate_failures(line)
        assert ids == ["runner::test-discard-gate"], line
    # …and the prefixed GREEN form still yields nothing.
    assert ci_exemption.runner_aggregate_failures(
        "job\tstep\t2026-10-19T09:31:07Z ✅ **test-ok**: 5 passed, 0 failed, 0 skipped"
    ) == ([], {})


# ==========================================================================
# Pass 6 — BASH SHARD attribution (#2643)
#
# `scripts/run-bash-shards.sh` printed only `❌ N bash shard(s) failed`. Four shards were red on main
# on 2026-10-24 and every PR slice printed `❌ 1 bash shard(s) failed`, so the rail refused with
# "yielded NO parseable failure identity" — a red no instrument could name. The runner now emits
# `❌ failed shard: <path>` per failing listed shard; these pin that the rail turns it into an
# identity, through BOTH doors, and that it does NOT turn a passing shard into one.

_BASH_SHARD_FAIL = "❌ failed shard: scripts/orchestrator-harness/worker-terminal.test.sh"


def test_bash_shard_line_yields_an_identity():
    ids, sigs = ci_exemption.bash_shard_failures(_BASH_SHARD_FAIL)
    assert ids == ["bash-shard::scripts/orchestrator-harness/worker-terminal.test.sh"]
    assert sigs[ids[0]] == frozenset({ci_exemption._BASH_SHARD_SIG})


def test_bash_shard_ids_door_and_signatures_door_agree():
    """§4.6 compares signatures; an id signed by one door only would fail closed and BLOCK."""
    log = "\n".join([_BASH_SHARD_FAIL, "  ▸    18s  scripts/other.test.sh"])
    parsed_ids = ci_exemption.parse_failed_ids(log, raw_log=True)
    parsed_sigs = ci_exemption.parse_pr_failure_text(log)
    assert parsed_ids.bash_shard == parsed_ids.ids == [
        "bash-shard::scripts/orchestrator-harness/worker-terminal.test.sh"
    ]
    assert parsed_sigs.bash_shard == parsed_sigs.ids == parsed_ids.ids
    assert parsed_sigs.signatures[parsed_ids.ids[0]] == frozenset(
        {ci_exemption._BASH_SHARD_SIG}
    )


def test_bash_shard_timeline_and_verdict_rows_are_not_identities():
    """⛔ THE FALSE-ATTRIBUTION DIRECTION, and the reason the pattern is anchored on `failed shard:`.

    `shard_note` prints `▸ <secs> <path>` for EVERY listed shard — passing ones included — and the
    verdict block repeats the failing path as an indented bare row. Keying on either would make a
    green shard a "failure identity", inflating the PR's failing set until nothing could certify.
    """
    log = "\n".join([
        "  ▸    55s  scripts/pi-reap-idle.test.sh",
        "  ▸    18s  scripts/orchestrator-harness/worker-terminal.test.sh",
        "❌ 1 bash shard(s) failed",
        "❌ failing shard(s):",
        "❌   scripts/orchestrator-harness/worker-terminal.test.sh",
    ])
    assert ci_exemption.bash_shard_failures(log) == ([], {})
    assert ci_exemption.parse_failed_ids(log, raw_log=True).bash_shard == []


def test_bash_shard_identity_never_contains_the_slice_or_a_count():
    """The identity must be stable: the same shard red in slice 1/8 and in the unsharded lane is
    ONE identity, or main's baseline could never match the PR's."""
    sliced = "bash-suites (1)\tBash shards\t2026-10-24T03:57:16Z " + _BASH_SHARD_FAIL
    unsharded = "script-validate\tUNKNOWN STEP\t2026-10-24T02:00:55Z " + _BASH_SHARD_FAIL
    a, _ = ci_exemption.bash_shard_failures(sliced)
    b, _ = ci_exemption.bash_shard_failures(unsharded)
    assert a == b and len(a) == 1


def test_bash_shard_bold_rendering_matches_its_sibling_parser():
    """⛔ THE RENDERING RULE IS SHARED, and a divergence is silent.

    The measured Actions capture bolds the bullet as ``❌ ** **label**: …`` — each ``**`` pair its
    own token — so `runner_aggregate_failures` strips the pairs WHOLESALE and then matches. This
    parser originally tolerated ONE optional pair, which matches the plain form the runner prints
    today and matches NOTHING against the bold form: the identity would vanish the day the line is
    bolded, and #2643's refusal would come back with no diagnostic. Both `❌`-keyed parsers must
    agree about what a bullet looks like.

    (Latent when written — `run-bash-shards.sh` uses `printf`, not markdown source — which is
    exactly why it needs a vector rather than a comment.)
    """
    bold = "❌** **failed shard: scripts/orchestrator-harness/worker-terminal.test.sh"
    plain_ids, _ = ci_exemption.bash_shard_failures(
        "❌ failed shard: scripts/orchestrator-harness/worker-terminal.test.sh"
    )
    assert ci_exemption.bash_shard_failures(bold)[0] == plain_ids, (
        "the bold rendering stopped matching — the two ❌-keyed parsers now disagree"
    )
    # …and the sibling still agrees with itself on the same capture.
    assert ci_exemption.runner_aggregate_failures(
        "❌** **test-discard-gate**: 470 passed, 1 failed"
    )[0] == ["runner::test-discard-gate"]


# ── THE RECAP SHAPE (#2700) — `❌ failing shard(s): <a>, <b>` ─────────────
#
# A second, independent spelling of the SAME failure set, measured on agent-infra run 40122825361
# (PR #2534, job `bash-suites (6)`) and kept as `tests/fixtures/rail/bash-suites-shard-recap.txt`.
# `ci_exemption.py ids` reads that EXCERPT as `ids=0` on `main` because the tail carries neither the
# per-shard line nor the step-prefixed `##[error]bash shard failed:` annotation — the generic
# `##[error]Process completed with exit code 1.` it DOES carry (its last line) is deliberately never
# an identity. That is an artifact of the excerpt, not of the run: the run's own annotation
# names this shard on `main` — since #3105 `bash_shard_annotation_key` re-homes it onto the shard
# family, and before that the guard-step pass slugged it into a `guard-step::` key — and #2648's
# per-shard `bash-shard::` family — the base of this commit — is a second read of it. The recap arm
# is therefore REDUNDANCY, as the module's `#: THE RUNNER'S RECAP LINE` note states.

_RECAP_FIXTURE = (
    Path(__file__).resolve().parent / "fixtures" / "rail" / "bash-suites-shard-recap.txt"
)


def test_bash_shard_recap_fixture_yields_the_named_shard():
    """THE MEASURED CAPTURE: the recap line alone must produce the shard's identity.

    MUTATION: drop `_BASH_SHARD_RECAP_RE` (keep only the per-shard pattern) → `ids=[]` and
    `ok is False` → RED, and admin-merge.sh is back to "yielded NO parseable failure identity"
    for a log that names its shard in plain text.
    """
    parsed = parse_failed_ids(_RECAP_FIXTURE.read_text(), raw_log=True)

    assert parsed.ids == [
        "bash-shard::scripts/orchestrator-harness/refresh-spend.test.sh"
    ]
    assert parsed.bash_shard == parsed.ids
    assert parsed.ok is True, "a capture that names its shard is not an unreadable one"
    # …and the SIBLING door agrees about the id AND its signature, or §4.6's subset rule
    # fails closed and the identity would BLOCK instead of compare.
    signatures = parse_pr_failure_text(_RECAP_FIXTURE.read_text())
    assert signatures.ids == parsed.ids
    assert signatures.signatures[parsed.ids[0]] == frozenset(
        {ci_exemption._BASH_SHARD_SIG}
    )


def test_bash_shard_recap_lists_every_failing_shard():
    """"If several shards fail, all of them are identities" — not only the first.

    MUTATION: take `group('names')` as one label → a single key encoding BOTH paths, which can
    never match either shard on main; every multi-shard failure blocks forever.
    """
    ids, sigs = ci_exemption.bash_shard_failures(
        "❌ failing shard(s): scripts/orchestrator-harness/refresh-quota.test.sh, "
        "scripts/orchestrator-harness/refresh-spend.test.sh"
    )
    assert ids == [
        "bash-shard::scripts/orchestrator-harness/refresh-quota.test.sh",
        "bash-shard::scripts/orchestrator-harness/refresh-spend.test.sh",
    ]
    assert all(sigs[i] == frozenset({ci_exemption._BASH_SHARD_SIG}) for i in ids)


def test_bash_shard_recap_and_per_shard_line_are_one_identity():
    """The two shapes name the SAME failure, so a capture carrying both yields ONE id each.

    They are printed from the same accumulator (`shard_failed_list`) at different points of the
    step, so both appear in an untruncated log. The cost of NOT collapsing them is a second
    identity for one shard — and an identity main's baseline may carry under only one spelling,
    which is a permanent false BLOCK (the id is absent from main, so it can never be exempted).
    (It is not a `failures > runs` risk: `parse_failed_ids` returns `sorted(set(...))`, so one
    run emits each id at most once, and two DISTINCT ids are two rows at 1/k.)
    """
    log = "\n".join([
        "❌ failed shard: scripts/orchestrator-harness/refresh-spend.test.sh",
        "❌ 1 bash shard(s) failed",
        "❌ failing shard(s): scripts/orchestrator-harness/refresh-spend.test.sh",
    ])
    assert ci_exemption.bash_shard_failures(log)[0] == [
        "bash-shard::scripts/orchestrator-harness/refresh-spend.test.sh"
    ]
    assert parse_failed_ids(log, raw_log=True).ids == [
        "bash-shard::scripts/orchestrator-harness/refresh-spend.test.sh"
    ]


def test_bash_shard_recap_splits_on_comma_space_only():
    """The separator is the emitter's `", "` — so a comma INSIDE a path survives as one id.

    `_shard_token` percent-encodes a comma (`%2C`), which is what keeps the path injective. A
    bare-`,` split would cut every comma-bearing path whether or not a space follows; pinning
    this with a no-space comma is the only form that is unambiguous for both shapes.

    DECLARED RESIDUAL (not pinned as desirable): a path containing `", "` IS ambiguous in the
    recap and yields two phantom ids — a false block on that shard, never a fail-open — which is
    documented at `_BASH_SHARD_RECAP_RE`. The per-shard line is separator-free and authoritative.

    MUTATION: `.split(", ")` → `.split(",")` → this REDs.
    """
    ids, _ = ci_exemption.bash_shard_failures(
        "❌ failing shard(s): scripts/a,b.test.sh, scripts/c.test.sh"
    )
    assert ids == [
        "bash-shard::scripts/a%2Cb.test.sh",
        "bash-shard::scripts/c.test.sh",
    ]


def test_bash_shard_recap_pattern_requires_at_least_one_name():
    r"""Pin the PATTERN, not only the resulting id set — the accumulator form must match NOTHING.

    `❌ failing shard(s):` with an empty accumulator is NOT something this runner prints — the echo
    is gated on a non-empty list (`run-bash-shards.sh`'s `[ -n "$shard_failed_list" ]`) — but a
    partial capture or a future emitter could carry it. A pattern that accepts it turns "no
    failing shard" into a candidate whose names list is empty; today the label filter drops it, but
    a later refactor of that filter must not be able to mint an identity from an empty list.
    Asserting the regex closes the gap the id-set assertion cannot see.

    MUTATION: `(?P<names>\S.*?)` → `(?P<names>.*?)` → REDs here (and would RED the id-set
    assertion only if the label filter were also removed).
    """
    assert ci_exemption._BASH_SHARD_RECAP_RE.match("❌ failing shard(s):") is None
    assert ci_exemption._BASH_SHARD_RECAP_RE.match("❌ failing shard(s):   ") is None
    assert ci_exemption.bash_shard_failures("❌ failing shard(s):") == ([], {})


def test_a_label_that_encodes_to_nothing_is_not_an_identity():
    """⛔ THE PRODUCED-BUT-REJECTED FAIL-OPEN (#2648 review, cycle 1).

    `bash-shard::` (empty token) is admitted by NEITHER door. Emitting it would make the `ids`
    door report an id — so the rail's per-run `examined > extracted` refusal does NOT fire —
    while `parse_failure_rows` drops the row, leaving `decide` an EMPTY failure set and so a
    `CLEAN blocked=0` verdict on a red PR. The emitter is checked for every label it can produce.

    MUTATION: drop the `if not token: continue` (and let `_shard_token` strip `./` unguarded) →
    the `ids` list becomes `['bash-shard::']`, which the ROW door rejects → RED.
    """
    for log in (
        "❌ failing shard(s): ./",
        "❌ FAILED SHARD: .//",
        "❌ failing shard(s): ./ , ./.",
        "❌ failing shard(s): ./, ./scripts/x.sh",
    ):
        ids, _ = ci_exemption.bash_shard_failures(log)
        assert "bash-shard::" not in ids, ids
        # THE PROPERTY THAT MATTERS: every id the producer emits is one the ROW door accepts,
        # so `decide` cannot be handed an empty set by a rejected row.
        for key in ids:
            assert ci_exemption.is_failure_key_loose(key), key
            assert parse_failure_rows(f"{key}\t1\t1\tbash-shard\n").rejected == [], key


def test_shard_token_never_collides_a_relative_path_with_an_absolute_one():
    r"""`.//x` (relative `x`) and `/x` (absolute) are DIFFERENT paths — one token would merge them.

    The leading-`./` strip is lookahead-guarded so it cannot rewrite `.//x` into the absolute
    form. A collision here is the #2648 injectivity class: one identity, two files, so a shard
    that never ran could inherit another's baseline.

    MUTATION: `^(?:\./)+(?=[^/])` → `^(?:\./)+` → the two tokens become equal → RED.
    """
    rel = ci_exemption._shard_token(".//scripts/x.test.sh")
    absolute = ci_exemption._shard_token("/scripts/x.test.sh")
    assert rel != absolute, f"relative {rel!r} collided with absolute {absolute!r}"


def test_bash_shard_recap_is_normalised_to_the_repo_relative_path():
    r"""`./scripts/x.sh` and `scripts/x.sh` are ONE shard, hence ONE identity.

    Both spellings come from the same shell variable but from different capture sources; left
    un-normalised the second can never match the baseline the first measured, which is a
    permanent false block. It cannot merge two DIFFERENT files: they name the same path.

    MUTATION: drop the `^(?:\./)+` strip in `_shard_token` → two ids → RED.
    """
    bare, _ = ci_exemption.bash_shard_failures(
        "❌ failing shard(s): scripts/x/y.test.sh"
    )
    dotted, _ = ci_exemption.bash_shard_failures(
        "❌ failing shard(s): ./scripts/x/y.test.sh"
    )
    assert bare == dotted == ["bash-shard::scripts/x/y.test.sh"]


def test_bash_shard_recap_is_not_credited_with_a_count_or_prose():
    """⛔ THE FALSE-ATTRIBUTION DIRECTION for the new shape.

    A red slice prints several `❌` lines and only some name a shard: `❌ FAILED SHARD: <path>`
    names ONE, the recap names EVERY failing shard at once, and `❌ N bash shard(s) failed` is a
    COUNT while `❌ every failure above is a syntax-sweep failure…` and `❌ no shard is named,
    and …` are prose. Keying on any of the latter would make a count or a sentence a failure
    identity — an id that matches nothing on main, i.e. a permanent false block.

    The bare `❌ failing shard(s):` (no names, the empty-accumulator form) must match NOTHING,
    or a capture with no failing shard would mint an identity.
    """
    log = "\n".join([
        "❌ 1 bash shard(s) failed",
        "❌ failing shard(s):",
        "❌ every failure above is a syntax-sweep failure, named at its own 'bash -n' line",
        "❌ no shard is named, and 1 of the 1 failure(s) is/are NOT a syntax sweep — the",
        "   naming arm is not wired for them. This is a defect in scripts/run-bash-shards.sh,",
    ])
    assert ci_exemption.bash_shard_failures(log) == ([], {})
    assert parse_failed_ids(log, raw_log=True).bash_shard == []


def test_the_runner_exit_annotation_alone_still_refuses():
    """THE NEGATIVE CASE: no identity line still refuses — the new pass widens NOTHING.

    `##[error]Process completed with exit code 1.` is the runner's own wrapper: it names no
    failure, so it is never an identity (#4469). A capture carrying only it must yield an EMPTY
    id set that READS as empty (`ok is False`) — the rail's step-1c `examined > extracted` gate
    is what turns that into the refusal, and an empty-but-OK set would be the vacuous pass.

    MUTATION: make the recap pattern optional / fall back to "unknown" for an unnamed failure
    → `ids` gains a key and the refusal disappears → RED.
    """
    log = (
        "bash-suites (6)\tBash shards — the ONE list both lanes run (#1369)\t"
        "2026-10-24T19:22:55.0894601Z ##[error]Process completed with exit code 1.\n"
    )
    parsed = parse_failed_ids(log, raw_log=True)

    assert parsed.ids == [], "the runner's exit annotation is NOT an identity"
    assert parsed.bash_shard == []
    assert parsed.ok is False, "an unreadable failure set must still read as such"
    assert parse_failed_ids(log, raw_log=True).ok is False


def test_bash_shard_recap_identity_is_compared_not_dropped():
    """END TO END: a recap identity reaches the DECISION and is graded on main's evidence.

    This is the whole point of the shape: a shard that ALSO fails on main at a measured rate is
    EXEMPT (visible), and a shard main never failed still BLOCKS. The failure mode this pins is
    the #6798/#2193 one — an id PRODUCED by a parser and REJECTED by the row/rate door, so
    `decide` sees no failure and reports `CLEAN blocked=0` on a red PR.
    """
    key = ci_exemption.bash_shard_failures(_RECAP_FIXTURE.read_text())[0][0]
    sig = ci_exemption._BASH_SHARD_SIG

    # The producer's own wire row, through the door the rail actually reads it by.
    rows = parse_failure_rows(f"{key}\t1\t1\t{sig}\n")
    assert rows.rejected == [], "a produced id must not be rejected by the row door"
    assert key in rows.failures

    main_rates = parse_rates(f"{key}\t3\t8\n")
    assert main_rates.rejected == []
    assert main_rates.rates[key] == Rate(3, 8)

    decision = decide(
        rows.failures,
        main_rates.rates,
        main_signatures={key: frozenset({sig})},
        k_pr=1,
    )
    assert not decision.any_blocked
    assert decision.visible_exemptions(), "a shard exemption must be RECORDED, never silent"
    assert key in decision.visible_exemptions()[0]

    # …and the other direction: a shard main never failed is NOT exempt.
    blocked = decide(
        rows.failures, {}, main_signatures={}, k_pr=1
    )
    assert blocked.blocked and blocked.blocked[0].nodeid == key


# ── THE PER-RUN TEMP DIRECTORY (#1424) ──────────────────────────────────────
#
# The closed mask list already excluded the run's ADDRESSES, UUIDs, hex run ids,
# tenants (``team_*``) and measured durations. It did NOT exclude the run's TEMP
# DIRECTORY — so a failure whose assertion interpolates ``tmp_path`` (or pytest's
# ``tt_*`` basetemp) carried a per-run path into its signature, and
# ``_signatures_overlap``'s SUBSET rule could never hold for it. An id main itself
# measures red is then BLOCKed on every PR as "a DIFFERENT failure":
#
#   BLOCK : tests/test_pack_state.py::TestBackfillScript::test_apply_writes_to_introspection_read_target
#           signature differs from main's (1/1 (100%) vs 10/10 (100%))
#           — same id, a DIFFERENT failure is not exempt
#
# Both sides are 100% red. They differ ONLY in the random directory name, which no
# run can ever reproduce, so the match is unsatisfiable BY CONSTRUCTION rather than
# by novelty. The fix masks the PER-RUN COMPONENT, never the whole path, because
# over-masking is the fail-OPEN direction (see the normaliser list's own comment).

#: The pair from #1424's body: ``tempfile``/``tmp_path`` shape, 100% red both sides.
_REDIS_SOCKET_A = (
    "Error 111 connecting to /tmp/tmpnnjrgwic/redis.socket. No such file or directory."
)
_REDIS_SOCKET_B = (
    "Error 111 connecting to /tmp/tmpieuczgoo/redis.socket. No such file or directory."
)

#: The pair measured on tortoise #12342 (agent-infra #1424, comment 09:24Z): pytest's
#: ``tt_*`` basetemp AND a ``mkdtemp(prefix=…)`` component, both random per run.
_COLLISION_A = (
    "local checkout: /tmp/tt_s9k6lwdc/collision-preflight-iis0g3yc/repo/.worktrees/asker-3061"
)
_COLLISION_B = (
    "local checkout: /tmp/tt_asj7_8mx/collision-preflight-ps6x5yrr/repo/.worktrees/asker-3061"
)


def test_1424_a_per_run_temp_directory_is_one_signature():
    """RED before the fix: each text normalises to itself, so the SUBSET rule fails."""
    for left, right in [
        (_REDIS_SOCKET_A, _REDIS_SOCKET_B),
        (_COLLISION_A, _COLLISION_B),
        # ``tempfile`` draws from ``[a-z0-9_]``, so ~14% of real runs carry an
        # underscore in the random name. A class of ``[A-Za-z0-9]`` leaves those
        # raw and the block returns intermittently (review round 2, finding 1).
        (
            "/tmp/tmpyhd2_vfw/redis.socket: No such file or directory.",
            "/tmp/tmpkrc_c_8v/redis.socket: No such file or directory.",
        ),
        # An ALL-HEX draw must land on the same mask as an alphanumeric one: when
        # the ``<HEX>`` rule ran first, one run normalised to ``pi-census-<HEX>``
        # and the other to ``pi-census-<TMP>`` and the pair never converged.
        (
            "/tmp/tt_a1b2c3d4/pi-census-a1b2c3d4/repo/pi",
            "/tmp/tt_q2w3e4r5/pi-census-q7w8e9r0/repo/pi",
        ),
        # NESTED roots (a ``tempfile`` dir under pytest's basetemp): masking the
        # parent is what makes the child's anchor true, so the group needs a pass
        # per level.
        (
            "/tmp/tt_a1b2c3d4/tmpXy12Zz9q/repo/x",
            "/tmp/tt_q2w3e4r5/tmpAb34Cd56/repo/x",
        ),
    ]:
        a = ci_exemption.normalize_signature(left)
        b = ci_exemption.normalize_signature(right)

        # The mask is APPLIED, not merely absent from both sides — equality alone
        # would pass on an unfixed tree where both stayed raw.
        assert "<TMP>" in a, a
        assert "tt_" not in a and "tmpn" not in a, a
        assert a == b, (
            "a per-run temp directory must not be part of the signature — "
            f"main's {left!r} and the PR's {right!r} are ONE failure"
        )


def test_1424_a_labelled_directory_under_a_temp_root_stays_SIGNAL():
    """The random TAIL is masked; the test's own LABEL is not.

    ``tempfile`` draws carry no hyphen, so a hyphenated component under a temp
    root is a label unless its tail looks generated (carries a digit). Replacing
    the whole component (review round 2, finding 2) collapsed these pairs — a
    fail-OPEN exemption for a failure main never had.
    """
    for left, right in [
        ("/tmp/tmpabc12345/run-integration failed", "/tmp/tmpabc12345/run-migrations failed"),
        ("/tmp/tmpabc12345/expected-workflow failed", "/tmp/tmpabc12345/rejected-workflow failed"),
    ]:
        a = ci_exemption.normalize_signature(left)
        b = ci_exemption.normalize_signature(right)
        assert a != b, f"two different labels collapsed into one signature: {a!r}"

    # …and the stable PREFIX survives when the tail IS generated, so two
    # different mkdtemp prefixes stay distinguishable across runs.
    one = ci_exemption.normalize_signature("/tmp/tmpabc12345/collision-preflight-iis0g3yc/repo")
    two = ci_exemption.normalize_signature("/tmp/tmpabc12345/pi-census-zz9q8w7e/repo")
    assert one == "/tmp/<TMP>/collision-preflight-<TMP>/repo", one
    assert two == "/tmp/<TMP>/pi-census-<TMP>/repo", two


def test_1424_each_floor_and_anchor_is_pinned():
    """Every live conjunct of the temp rules reddens here when it is removed.

    Review round 2 measured four conjuncts with NO discriminating test: the
    ``tmp`` 8-character floor, the ``tt_`` temp-root anchor, the ``mkdtemp``
    8-character floor and the delimiter lookahead. Each removal widened masking
    without reddening anything, which is the fail-OPEN delta these pin.
    """
    n = ci_exemption.normalize_signature

    # ``tmp`` floor: tempfile's draw is exactly 8, so a short ``tmp…`` token is a
    # stable name (a directory, a prose word), not a generated one.
    assert n("/tmp/tmpfiles/x broken") == "/tmp/tmpfiles/x broken"
    assert n("/tmp/tmpabcd1d2e/x broken") == "/tmp/<TMP>/x broken"

    # ``tt_`` temp-root ANCHOR: the same shape OUTSIDE a temp tree is a label.
    # ⛔ These tokens are 8 characters, digit-bearing and NON-HEX on purpose: an
    # 11-character label is excluded by the WIDTH arm, and an all-hex draw is
    # already masked by the pre-existing ``<HEX>`` rule — either would leave the
    # anchor unpinned (review round 7).
    assert n("api_key=tt_valid_key_v2 rejected") == "api_key=tt_valid_key_v2 rejected"
    assert n("api_key=tt_q9w8e7r6 rejected") == "api_key=tt_q9w8e7r6 rejected"
    assert n("api_key=tt_z2x3c4v5 rejected") == "api_key=tt_z2x3c4v5 rejected"

    # ``mkdtemp`` tail widths: 6 (Node's ``fs.mkdtempSync``) and 8 (Python's
    # ``tempfile``) are generators; 9+ is not a draw at all. Both directions.
    assert n("/tmp/tmpABCD1234/ab-cd1234 broken") == "/tmp/<TMP>/ab-<TMP> broken"
    assert n("/tmp/tmpABCD1234/ab-zx81kq2p broken") == "/tmp/<TMP>/ab-<TMP> broken"
    # …and the FLOOR at 6: a 5-character digit-bearing tail is not a draw, so
    # lowering ``{6,8}`` must red here (round 7 measured it green before this).
    assert n("/tmp/tt_a1b2c3d4/ab-c1234/x") == "/tmp/<TMP>/ab-c1234/x"
    assert n("/tmp/tt_a1b2c3d4/ab-d5679/x") == "/tmp/<TMP>/ab-d5679/x"

    # ``tmp`` EXACT width (round 3): ``_RandomNameSequence`` emits 8, so a longer
    # run is a stable name — masking it collapsed ``/tmp/tmpcache2024`` with
    # ``/tmp/tmpdata2024``. A 7-character name stays raw too.
    assert n("/tmp/tmpcache2024/state.json") == "/tmp/tmpcache2024/state.json"
    assert n("/tmp/tmpabc1d2e/x") == "/tmp/tmpabc1d2e/x"
    assert n("/tmp/tmpabcd1d2e/x") == "/tmp/<TMP>/x"

    # ``mkdtemp`` tail EXACT width, with a NON-HEX tail so the pre-existing
    # ``<HEX>`` mask cannot be what leaves it raw.
    assert n("/tmp/pi-census-zz9q8w7e6/x") == "/tmp/pi-census-zz9q8w7e6/x", (
        "a 9-character tail is not a draw — masking it slides the prefix boundary"
    )

    # ``tt_`` 6-character floor.
    assert n("/tmp/tt_ab1/x") == "/tmp/tt_ab1/x"

    # The mkdtemp TEMP-ROOT ANCHOR (round 3, mutant M5): without it a deploy name
    # outside a temp tree is masked and two environments converge.
    assert (
        n("deploy preview-deploy-zz88qq11 failed")
        == "deploy preview-deploy-zz88qq11 failed"
    )

    # The fixed-point pass at THREE levels: each mask makes the next child's anchor
    # true, and ``re.sub`` never re-scans a replacement.
    assert (
        n("/tmp/tt_a9b0c300/tt_a9b1c300/tt_a9b2c300/repo/x")
        == "/tmp/<TMP>/<TMP>/<TMP>/repo/x"
    )

    # Delimiter lookahead: a FILENAME's stem is not a directory component. The
    # tail here is 8 characters, so the floor cannot be what keeps it raw.
    assert (
        n("/tmp/tmpABCD1234/build-zx81kq2p.yaml missing")
        == "/tmp/<TMP>/build-zx81kq2p.yaml missing"
    )

    # ``tmp`` temp-root anchor (round 2, finding 3): a stable directory that
    # merely starts with ``tmp`` is untouched outside a temp tree, and — the
    # amplification the reviewer measured — it cannot emit a ``<TMP>`` that then
    # satisfies a sibling rule's ``(?<=<TMP>/)`` arm.
    assert n("config /home/user/tmpmanager/x.yml") == "config /home/user/tmpmanager/x.yml"
    assert n("/home/user/tmpmanagers/commit-workflow") == "/home/user/tmpmanagers/commit-workflow"


def test_1424_the_temp_directory_case_is_EXEMPT_end_to_end():
    """#1424's acceptance: the rail's own decision, not just the mask.

    main measured this id red 10/10 with a signature carrying ITS run's temp dir;
    the PR's run carries a different one. Same id, same assertion — the exemption
    must be available, or no PR that touches this surface can land.
    """
    main_sig = ci_exemption.normalize_signature(f"AssertionError: {_REDIS_SOCKET_A}")
    pr_sig = ci_exemption.normalize_signature(f"AssertionError: {_REDIS_SOCKET_B}")

    decision = decide(
        {ID: _f(1, 1, pr_sig)},
        {ID: Rate(10, 10)},
        main_signatures={ID: frozenset({main_sig})},
        k_pr=1,
    )

    assert not decision.any_blocked, (
        "same id + same assertion + main's own 10/10 measurement must EXEMPT; got "
        f"{[b.reason for b in decision.blocked]}"
    )
    assert len(decision.exempt) == 1


def test_1424_a_MEANINGFUL_path_still_BLOCKs():
    """The other direction: the mask is the COMPONENT, not the whole path.

    If it swallowed everything from ``/tmp/`` onward, two genuinely different
    failures that happen to live under a temp root would compare equal and the
    exemption would be handed to a failure main never had — the fail-OPEN
    direction the SUBSET rule exists to close.
    """
    left = f"{_COLLISION_A}/packs/good-is-not-broken"
    right = f"{_COLLISION_B}/packs/broken-is-not-good"
    a = ci_exemption.normalize_signature(left)
    b = ci_exemption.normalize_signature(right)

    assert "good-is-not-broken" in a and "broken-is-not-good" in b
    assert a != b, "a stable path component must stay SIGNAL"

    decision = decide(
        {ID: _f(1, 1, b)},
        {ID: Rate(10, 10)},
        main_signatures={ID: frozenset({a})},
        k_pr=1,
    )
    assert decision.any_blocked, "a different failure must never be exempted"
    assert "signature differs" in decision.blocked[0].reason


def test_1424_the_mask_does_not_swallow_a_short_or_generic_token():
    """The mask list is closed: nothing is masked that the evidence does not demand."""
    for text in (
        "tmpdir",  # generic prose, not a generated id
        "tt_id",
        "assert 3 == 2",  # a COUNT is signal (the <HEX> rule's own guard)
        "tortoise/packs/a.yml != tortoise/packs/b.yml",  # a repo-relative path is signal
        "fix/12266-carve-out",  # a branch slug is not a mkdtemp component
        "/tmp/fixtures/packs/good.yaml",  # a temp path with NO per-run component
    ):
        assert ci_exemption.normalize_signature(text) == text, text


#: Pairs that LOOK like the volatile shapes and are NOT — each one is a real
#: identifier from this fleet. A rule without the fingerprint masks every one of
#: them, which is the fail-OPEN direction: main red in one repo directory would
#: exempt a PR's NEW failure in another. Measured on this repo's own tree, a rule
#: that is BOTH unanchored AND fingerprint-free masks 271 of 430 tracked
#: directories (`docs/epics/917-lean-workflow`, `extensions/loop-enforcer`);
#: unanchored ALONE masks 0 tracked DIRECTORIES today, because the
#: digit/uppercase fingerprint is what excludes `commit-workflow`-style names.
#: (Slug figures must be quoted with their population — round 6 measured 184 of
#: 398 origin-tracking refs for the same shape, and the ref set drifts.) Review
#: rounds 5 and 6 corrected this comment's earlier claims, which were no longer
#: reproducible.
_STABLE_LOOKALIKES = (
    (
        "pnpm pack: /repo/skills/commit-workflow/SKILL.md missing",
        "pnpm pack: /repo/skills/debug-workflow/SKILL.md missing",
    ),
    (
        "unregistered worktree /repo/.worktrees/fix/issue-3429-gh-credential",
        "unregistered worktree /repo/.worktrees/fix/issue-9999-gh-credential",
    ),
    (
        "changed files: modified\\extensions/loop-enforcer/termination.ts",
        "changed files: modified\\extensions/secret-redactor/termination.ts",
    ),
    (
        # ``tt_`` is ALSO the consumer repo's semantic API-key fixture family:
        # masking it by shape alone conflates "valid key rejected" with
        # "rate-limited", two different diagnoses under one id.
        "AssertionError: status 401 for api_key=tt_valid_key expected 200",
        "AssertionError: status 401 for api_key=tt_ratelimited expected 200",
    ),
)


def test_1424_a_stable_lookalike_is_never_temp_masked():
    """The masks are anchored to a TEMP PATH, not to a shape alone."""
    for left, right in _STABLE_LOOKALIKES:
        a = ci_exemption.normalize_signature(left)
        b = ci_exemption.normalize_signature(right)
        assert "<TMP>" not in a, f"a stable identifier was masked: {a!r}"
        assert a != b, f"two genuinely different failures collapsed: {a!r}"

    # …and the same pairs still BLOCK end-to-end, not merely in the string.
    left, right = _STABLE_LOOKALIKES[0]
    decision = decide(
        {ID: _f(1, 1, ci_exemption.normalize_signature(right))},
        {ID: Rate(10, 10)},
        main_signatures={ID: frozenset({ci_exemption.normalize_signature(left)})},
        k_pr=1,
    )
    assert decision.any_blocked, "a different failure must never be exempted"
    assert "signature differs" in decision.blocked[0].reason


def test_1424_no_TRACKED_directory_of_this_repo_is_temp_masked():
    """Breadth invariant, so the next shape rule cannot re-open the hole quietly.

    Reads the INDEX, not the working tree: the name says *tracked*, and a dev or
    fixer checkout legitimately carries transient untracked markers under a
    gitignored ``tmp/`` (``.gitignore`` lists it), which would red this for a
    reason that says nothing about the product (review round 3).
    """
    root = Path(__file__).resolve().parents[1]
    try:
        out = subprocess.run(
            ["git", "-C", str(root), "ls-files", "-z"],
            capture_output=True,
            check=True,
        ).stdout
    except (OSError, subprocess.CalledProcessError):  # not a git checkout → not ours to grade
        pytest.skip("no git index here; the breadth invariant needs the index")
    # EVERY ancestor, not only the immediate parent: an empty directory that holds
    # no file directly is otherwise never graded, and 93 of this repo's 430 were
    # invisible that way (review round 4) — a widened rule inside one would ship
    # green.
    dirs = {
        par.as_posix()
        for p in (q.decode() for q in out.split(b"\0") if q)
        for par in Path(p).parents
        if par.as_posix() != "."
    }
    assert len(dirs) > 50, f"the index scan found {len(dirs)} directories — it is not reading the tree"
    masked = sorted(
        d for d in dirs
        if ci_exemption.normalize_signature(f"/repo/{d}") != f"/repo/{d}"
    )
    assert masked == [], f"stable repo paths must stay SIGNAL: {masked[:5]}"


def test_1424_every_fleet_temp_generator_shape_is_covered():
    """The masks follow the two generators the fleet actually runs (review round 4).

    * pytest's DEFAULT basetemp ``pytest-of-<user>/pytest-<N>`` — ``<user>`` differs
      between a hosted runner and a cell and ``N`` increments per session, so both
      components are volatile. This repo sets no ``--basetemp``, so this is its own
      ``tmp_path`` shape.
    * Node's ``fs.mkdtempSync`` — width 6, MIXED case (libuv), which the
      lowercase-only classes missed entirely even though 85 files here call it.
    * ``mkstemp(prefix=…, suffix=…)`` — a ``.last`` / ``.tmp`` suffix is part of the
      call, not of the draw, so the lookahead must still see it as a component.
    * the ``tt_`` ceiling: an 8-character draw, so two differently-named stable
      directories one character apart must never collapse.
    """
    n = ci_exemption.normalize_signature

    assert (
        n("/tmp/pytest-of-cmux/pytest-2727/test_x0/redis.socket")
        == n("/tmp/pytest-of-cell/pytest-2729/test_x0/redis.socket")
        == "/tmp/<TMP>/test_x0/redis.socket"
    )
    assert (
        n("/tmp/auto-sync-pin-b7vSrb/x") == n("/tmp/auto-sync-pin-pVxkIu/x")
        == "/tmp/auto-sync-pin-<TMP>/x"
    )
    assert (
        n("/tmp/obj-cache-abcdef12.last") == n("/tmp/obj-cache-zzzz9999.last")
        == "/tmp/obj-cache-<TMP>.last"
    )
    assert n("/tmp/tt_bigcache_2024/x") != n("/tmp/tt_bigcache_2025/x")
    assert n("/tmp/tt_valid_key_1/x") != n("/tmp/tt_valid_key_2/x")
    # …and the CEILING lookahead ``(?![0-9A-Za-z_])``, which only bites when the
    # 9th character is part of the same word: without it these two collapse
    # (round 7 measured the suite green with the lookahead deleted).
    assert (
        n("/tmp/tt_z2x3c4v5_shared/x") == "/tmp/tt_z2x3c4v5_shared/x"
    ), "a 9th character means this is not an 8-character draw"
    assert (
        n("/tmp/tt_q9w8e7r6_shared/x") == "/tmp/tt_q9w8e7r6_shared/x"
    )


def test_1424_the_all_letter_draw_residual_is_DECLARED():
    """The digit requirement's cost, pinned so it is declared rather than rediscovered.

    ``tempfile`` draws from 37 characters, 27 of them non-digits, so an 8-character
    draw is all letters ~8% of the time (``(27/37)**8``). Such a draw stays raw and
    the id simply does not exempt — fail-CLOSED, and the price of never collapsing
    two different labels. Dropping the requirement is NOT the fix: it masks
    ``expected-workflow`` / ``build-workflow``-style 8-character FINAL segments.
    """
    a = ci_exemption.normalize_signature(
        "/tmp/tt_a1b2c3d4/collision-preflight-abcdefgh/repo/x"
    )
    b = ci_exemption.normalize_signature(
        "/tmp/tt_a1b2c3d4/collision-preflight-zzzzyyyy/repo/x"
    )

    assert a == "/tmp/<TMP>/collision-preflight-abcdefgh/repo/x", a
    assert b == "/tmp/<TMP>/collision-preflight-zzzzyyyy/repo/x", b
    assert a != b, "a declared residual must not silently become a mask"


def test_1424_a_semantic_tt_label_stays_signal_even_under_a_temp_root():
    """The digit requirement on the ``tt_`` tail is the arm the anchor cannot give.

    ``tt_`` is BOTH a generated basetemp prefix and the consumer repo's API-key
    fixture family. Anchoring to ``/tmp/`` separates the common case, but a
    fixture labelled ``tt_expected`` can also be a directory NAME, so the tail
    must look generated (it must carry a digit) before it is masked.

    ⛔ The labels here are EIGHT characters ON PURPOSE. The first version of this
    test used ``tt_valid_key`` (11) and ``tt_ratelimited`` (13) — both already
    excluded by the width arm — so deleting the fingerprint kept the suite green
    (review round 6 residual 1; the round-5 commit claimed this was fixed and it
    was not, corrected here).
    """
    a = ci_exemption.normalize_signature("/tmp/tt_expected/repo/socket missing")
    b = ci_exemption.normalize_signature("/tmp/tt_rejected/repo/socket missing")

    assert "<TMP>" not in a, f"a semantic label must stay SIGNAL: {a!r}"
    assert a != b, f"two 8-character labels collapsed: {a!r}"

    # …the FINGERPRINT, at the width the mask actually operates on, is what
    # separates an 8-character label from an 8-character draw.
    assert (
        ci_exemption.normalize_signature("/tmp/tt_a1b2c3d4/repo/socket")
        == "/tmp/<TMP>/repo/socket"
    )

    # …and a long-form semantic fixture is excluded by the WIDTH arm, not this one.
    assert (
        ci_exemption.normalize_signature("/tmp/tt_valid_key/repo/x")
        == "/tmp/tt_valid_key/repo/x"
    )


def test_1424_a_temp_mask_before_a_duration_does_not_read_as_a_bound_operator():
    """``<TMP>`` must join ``_MASKED_TOKEN_RE``, or it becomes a phantom ``>`` bound.

    The measurement rule reads the text to the LEFT of a duration and honours a
    comparison operator there. Every mask token ends in ``>``, so an unmasked-in-
    the-alternation token would make the mask's own closing delimiter look like a
    bound and leave the following duration RAW — the #9331 block returning through
    the new mask (the same defect cycles 6 and 9 closed for the other tokens).
    """
    a = ci_exemption.normalize_signature("wrote /tmp/tmpabcd1234 1.21s after start")
    b = ci_exemption.normalize_signature("wrote /tmp/tmpzzzz9999 1.47s after start")

    assert "<MEAS1:s>" in a, a
    assert a == b, f"a duration after a <TMP> mask stayed volatile: {a!r} vs {b!r}"


# ── THE ROW DOOR, DERIVED FROM THE PRODUCERS (#6798, raised in #2648 review) ─
#
# `_NON_NODEID_KEY_RE` is hand-enumerated, and that enumeration went stale TWICE in the
# same way: `runner::` was produced by `runner_aggregate_failures` and rejected by the row
# door, and `bash-shard::` was about to repeat it. The failure mode is NOT a formatting
# bug — a produced-and-rejected id is dropped by `parse_failure_rows` (so `decide` sees an
# EMPTY PR set and reports `CLEAN blocked=0`) and by `parse_rates` (so main's row
# vanishes). Review of #2648 measured both, on the real CLI.
#
# Hand-listing the families in a vector reproduces the bug, because the list is what went
# stale. So the vector DERIVES the set from the module's own producers: every
# `*_KEY_PREFIX` / `_KEY_PREFIX` constant must be admitted. A new producer without an
# admitted key reddens here instead of disappearing one layer down.


def test_6798_the_row_door_admits_the_non_nodeid_families():
    """F5: the predicates that gate the row/rate doors must admit them."""
    for key in ("watchdog-kill::pytest", "collect-error::tests/test_a.py"):
        assert is_failure_key(key), f"parse_rates would DROP main's row for {key}"
        assert is_failure_key_loose(key), f"parse_failure_rows would DROP the PR row for {key}"


# ── the row door must admit a PATH inside the parameter space (tortoise#11365) ──
#
# THE DEFECT. A pytest parameter legitimately carries a PATH —
# `tests/test_entry_point_python_guard.py` is parametrized over `tools/<name>.py`,
# so its ids read `::test_...[tools/cache_evict.py]`. `_NODEID_RE.rest` admitted
# `[`/`]`/`.`/`:`/`-` — the parameter-SYNTAX characters, NOT the whole parameter
# space — but NOT `/`. So `is_failure_key`
# (which gates `parse_rates`, i.e. MAIN's table) rejected every such id, while the
# PR side's `is_failure_key_loose` accepted it.
#
# WHY IT IS NOT COSMETIC. A rejected main-side row is DROPPED, so the id has no
# main rate and is therefore not exempt — the PR's failure reads as PR-unique
# forever. That is the exact asymmetry `is_failure_key`'s own docstring names:
# "a dropped main-side row makes the PR-side failure look unique, which BLOCKS".
#
# MEASURED (tortoise#11365, head 28ea11a4d5ac). `main`'s rate table carried ten
# `test_entry_point_python_guard.py` rows — that table is a UNION over 10 runs
# (five tools × two arms) — and `parse_rates` accepted 0 of the 10 and rejected
# all 10. `VERDICT BLOCK blocked=6` then named SIX of them against a PR whose
# diff touches none of those files, while the eleven
# non-path-parameterized main-reds on the SAME run were correctly EXEMPT. The
# required `python-ci-gate` then reds, which permanently BLOCKs any PR that
# touches none of those files.
#
# ⛔ SIX ARE NAMED, NOT TEN — do not write "ten tests fail on main". Ten is the
# RATE-TABLE row count over the union window; the four rows outside the six are
# carry-over from earlier runs in that window and were not failing on this run.
# `blocked=6` is the same run's own count of what was actually red. Earlier
# revisions of this note said "the same ten tests fail on origin/main itself"
# and cited a `10 failed, 955 passed` worktree run. That citation is deleted
# rather than reworded: `955 passed` is a WHOLE-SUITE total, not this test
# module's count, so quoting it as a per-file measurement was wrong on its face.
# No per-file test count is stated here, because every number written into this
# block is a claim the next reader is entitled to check — and a bare count
# invites the local module's own count to be read as the tortoise file's.
#
# ⛔ NOT the trunk repair — and NOT the "inverse" either. The sentence here used
# to read that this "deadlocks the very PR that repairs the trunk (tortoise#11262 /
# tortoise#11255 is the same class)". That claim is not SUPPORTED by measurement,
# and this note does not replace it with its opposite, because the measurement
# does not reach that far either. What IS measured: tortoise#11262's
# `6c7a15f2a5` carries a `ci-introduced-failure` check-run whose status is
# **queued** and whose conclusion is `null` — it has never completed — while the
# other probed commits carry no such run. A queued run certifies nothing, so the
# predicate has returned NO VERDICT on that PR and its check cannot be cited
# either way. The basis for "can land" is agent-infra#3686's own table
# (`#11262 … can land`, naming #11217 as the one BLOCKED by this defect) — not
# this note, and not any claim about #11262's redness.
#
# (An earlier revision of this paragraph said the check-run was absent "AT ALL"
# and concluded the predicate "never ran" there. That was FALSE: the check-run
# exists and is queued. It was missed because a `filter=all` read taken before
# the job starts has no check-run OBJECT yet, so grepping the response for the
# NAME returns nothing and reads exactly like "it does not exist". Absence of a
# check-run is not absence of a dispatch — a distinction this block exists for.)
#
# ⛔ This note deliberately does NOT say WHICH change landed the corpus guards.
# #3686's table credits #11262 with "all 3 guards"; I could not reconcile that
# with #11262's own diff, so no provenance claim is made here. (An earlier
# revision of this note tried to, and got it wrong in a way worth recording:
# it enumerated #11262's files and then said it "touches no corpus file" — but
# `tools/ci_selection.py` IS a corpus file, because tortoise's
# `CORPUS_DIRS = ("tools", "graph-scripts")`. The enumeration was also already
# stale — #11262 had moved.) Nothing above depends on the answer, and an
# unverified provenance sentence is exactly the defect this block exists to
# prevent — so it is dropped, not restated.

_PATH_PARAM_IDS = (
    "tests/test_entry_point_python_guard.py"
    "::test_entry_point_guards_the_interpreter_before_its_imports[tools/cache_evict.py]",
    "tests/test_entry_point_python_guard.py"
    "::test_guard_refuses_an_old_interpreter_and_passes_the_floor[tools/test_design_map_check.py]",
    # a SIBLING directory parameter at the same depth (graph-scripts/ is a peer of
    # tools/, not a level below it) — the shape is unchanged, the nesting is not.
    "tests/test_entry_point_python_guard.py"
    "::test_entry_point_guards_the_interpreter_before_its_imports"
    "[graph-scripts/2146_e2e_live_orphan_cleanup.py]",
)


def test_11365_the_row_door_admits_a_path_in_the_parameter_space():
    """BOTH doors must admit a path-bearing parameter, or main's row is dropped."""
    for key in _PATH_PARAM_IDS:
        assert is_failure_key(key), (
            f"`parse_rates` DROPS main's row for {key!r}: the id then has no main "
            "rate and is never exempt, so an identical failure reads as PR-unique"
        )
        assert is_failure_key_loose(key), (
            f"`parse_failure_rows` DROPS the PR's own row for {key!r}"
        )


def test_11365_a_main_red_with_a_path_parameter_is_EXEMPT_not_BLOCKED():
    """The VERDICT, not the parse: a main-red must not read as PR-introduced.

    ⛔ EVERY input goes through the real WIRE PARSER (`parse_rates` for main's
    table, `parse_failure_rows` for the PR's). Constructing `main_rates` as a
    dict instead would BYPASS the defect this test exists for — measured: the
    dict-shaped version of this test stayed GREEN with the regex fix reverted,
    because `parse_rates` (the door that drops the row) was never exercised.
    """
    key = _PATH_PARAM_IDS[0]
    sig = (
        "AssertionError: tools/cache_evict.py: the #5128 interpreter guard is not "
        "the first statement after the docstring"
    )
    # main: 3/25 — measurably red, exactly as tortoise#11365's table carries it.
    main_rates = parse_rates(f"{key}\t3\t25").rates
    assert main_rates.get(key), (
        "`parse_rates` DROPPED main's row — that is the whole defect; without a "
        "main rate the id can never be exempt"
    )
    pr_rows = parse_failure_rows(f"{key}\t1\t1\t{sig}").failures
    assert key in pr_rows, "the PR's own row must parse (that door is loose by design)"
    main_signatures = {
        k: frozenset({sig}) for k in parse_signature_rows(f"{key}\t{sig}")
    }
    assert key in main_signatures, "main's signature row must parse for the overlap test"

    decision = decide(
        pr_rows,
        main_rates,
        main_signatures=main_signatures,
        k_pr=1,
    )
    assert not decision.blocked, (
        "a failure main is measurably red for (3/25) was BLOCKED as introduced by "
        f"the PR: {[v.line for v in decision.blocked]}"
    )
    assert any(key in line for line in decision.visible_exemptions()), (
        "the main-red must be visibly EXEMPT, not merely absent from `blocked`"
    )


def test_11365_the_widened_tail_still_fails_closed_on_junk():
    r"""NON-VACUITY: admitting `/` must not turn the rate door into a wildcard.

    ⛔ "Unbalanced bracket" is deliberately NOT asserted: `[` was already in `rest`
    before this change, so `test_x[a` was and remains admitted. Pinning it would pin
    a narrowing the door never had.

    ⛔ TWO DOORS, AND A KNOWN RESIDUAL. `rest` is an allowlist; an id outside it
    is dropped from MAIN's rate table and BLOCKs. The set is open-ended — do not
    enumerate it. The whole discussion (which door, why a whitespace id has three,
    what pytest escapes) lives in `scripts/ci_exemption.py`'s `_NODEID_RE` block;
    it is NOT restated here, because two copies of "measured" prose drift — the
    first draft of this pair already disagreed with itself on the character set.
    """
    # ── genuinely NOT ids — never emitted, so no door should name them ──
    for junk in (
        "tests/test_a.py::",                  # empty tail
        "tests/test_a.py:test_x[a/b]",        # no `::` -> not a nodeid
        "random-string",                      # not a nodeid at all
        # a RAW tab byte: pytest renders a tab param as [a\tb] (backslash + `t`), so
        # the raw byte is not an id and BOTH doors refuse it — `is_failure_key_loose`
        # is False too, which is what makes it junk rather than residual.
        "tests/test_a.py::test_x[a\tb]",
    ):
        assert not is_failure_key(junk), f"{junk!r} must NOT buy a rate row"

    # ── REAL ids the strict door drops: the RESIDUAL.
    # Each class is its OWN entry, asserted on its own, because a single block with
    # one "delete when fixed" message let a space-only fix delete the guards for the
    # other three. All of them are tracked by agent-infra#3691 (scope widened there).
    #
    # ⛔ SPACE WAS HERE AND WAS REMOVED BY #3686's OWN BRANCH (#3687), exactly as the
    # per-entry message below instructs: the space class is CLOSED — `rest` admits a
    # space, `_RATES_RE` delimits on the tab, and the producer no longer re-keys the
    # row through `awk $1=""`. Entry removed ALONE; the three below are separate
    # classes and are still open. `[a b]` is covered on the ACCEPTING side by
    # `test_a_SPACE_PARAMETRIZED_nodeid_survives_BOTH_doors` and
    # `test_a_SPACE_PARAMETRIZED_failure_is_EXEMPT_not_permanently_BLOCKED`.
    for residual in (
        "tests/test_a.py::test_x[a,b]",       # COMMA
        "tests/test_a.py::test_x[a;b]",       # SEMICOLON
        r"tests/test_a.py::test_x[a\tb]",     # ESCAPED TAB (as pytest emits it)
    ):
        assert is_failure_key_loose(residual), (
            f"{residual!r} must be a REAL id (the loose/PR door names it), else it "
            "belongs in the junk loop above, not here"
        )
        assert not is_failure_key(residual), (
            f"RESIDUAL CLOSED for {residual!r}: the strict door now ACCEPTS it. "
            "Remove THIS entry only — the other classes are separate and are not "
            "fixed by closing this one (see agent-infra#3691)."
        )


def test_6798_the_row_door_admits_EVERY_produced_key_prefix():
    """Every family this module PRODUCES must be a key the row/rate doors ACCEPT.

    Derived from the module's own constants, so adding a parser without admitting its key
    reddens HERE rather than silently converting a red PR into `VERDICT CLEAN blocked=0`
    (measured in #2648 review for `bash-shard::`, and live for `runner::` before it).

    ⛔ THE DERIVATION IS "any module constant whose value ENDS IN `::`", not "any constant
    named `*_KEY_PREFIX`". The first version of this vector filtered on the suffix and was
    40% blind, exactly as #2648's second review measured: this module's own producers are
    NOT uniformly named that way — `_COLLECT_ERROR_PREFIX` (`:1006`) is a producer with the
    other naming style, and `watchdog-kill::pytest` is a bare literal. A guard that only
    sees the suffix cannot see the style the module itself used once already.

    Each family's KEY SHAPE is declared, not guessed: `guard-step::` carries TWO parts and a
    one-part key is correctly rejected, so the map is asserted to cover the derived set
    EXACTLY — a new family must state its shape here, which is the point.
    """
    shapes = {
        "guard-step::": "guard-step::tests-a.py::test-x",
        "collect-error::": "collect-error::tests/test_a.py",
        "runner::": "runner::tests-a.test.sh",
        "bash-shard::": "bash-shard::tests/a.test.sh",
        # #1185 — this family is main's; it landed while this branch was open. The guard
        # is this branch's, so the vector must carry it or the merge silently drops a
        # family the row/rate doors already accept.
        "pipeline-compliance::": "pipeline-compliance::c::some-subject",
    }
    producers = {
        v for k, v in vars(ci_exemption).items()
        if isinstance(v, str) and re.fullmatch(r"[a-z][a-z0-9-]*::", v)
    }
    assert producers == set(shapes), (
        "the producer set and this vector disagree — a family was added or renamed without "
        f"admitting its key: only-in-module={sorted(producers - set(shapes))}, "
        f"only-in-vector={sorted(set(shapes) - producers)}"
    )
    for prefix, key in sorted(shapes.items()):
        assert is_failure_key(key), (
            f"`parse_rates` DROPS main's row for {key!r} ({prefix}): main would look green "
            "for a family this module produces, so every such PR failure reads as PR-unique"
        )
        assert is_failure_key_loose(key), (
            f"`parse_failure_rows` DROPS the PR's own row for {key!r} ({prefix}): `decide` "
            "then sees an EMPTY PR set and emits `CLEAN blocked=0` for a RED PR — the #6798 "
            "false PASS"
        )
    # The one family with NO prefix constant at all (a bare literal id), kept explicit and
    # called out so a reader knows it is the residual of the derivation, not an oversight.
    assert is_failure_key("watchdog-kill::pytest"), "watchdog-kill:: is emitted as a literal"
    assert is_failure_key_loose("watchdog-kill::pytest"), "watchdog-kill:: is emitted as a literal"


def test_shard_token_is_in_the_row_doors_alphabet_for_every_hostile_path():
    """⛔ THE PRODUCER'S ALPHABET MUST BE INSIDE THE DOOR'S, or the identity is silently dropped.

    This is the property that keeps a red PR from certifying `CLEAN blocked=0`: `bash_shard_failures`
    emits an id, and `parse_failure_rows`/`parse_rates` REJECT it unless `is_failure_key` admits it —
    a produced-and-rejected id makes `decide` see an EMPTY PR set. Measured twice in #2648 review:
    first for the family itself (cycle 2), then because `quote()` never escapes `~`, so
    `scripts/lib/a~b.sh` emitted `bash-shard::scripts/lib/a~b.sh` which the door rejects (cycle 4).

    The earlier fix named a test that pinned the alphabet equality and then never wrote it — the
    docstring asserted a pin that did not exist (cycle 5). This is that pin, asserted on the
    PROPERTY rather than on two constants, so it holds through any change of encoder.
    """
    hostile = [
        "scripts/lib/a~b.sh",          # `~` — quote()'s always-safe set, the cycle-4 silent drop
        "scripts/a b.test.sh",          # whitespace — outside this family's charset in
                                        # `_NON_NODEID_KEY_RE` (the rate table itself is
                                        # TAB-delimited since #3686, so it is not the reason)
        "scripts/a\tb.sh",              # a tab, which would also break the capture's field split
        "scripts/a%41.sh",             # a literal escape: must be RE-escaped, not passed through
        "scripts/a@b#c.sh",            # characters `_slug` would fold away
        "scripts/ü.sh",                 # multi-byte UTF-8
        "\U0001F600",                    # a non-BMP code point (the cycle-5 collision source)
        "scripts/x/y.sh",               # a plain path — must stay VERBATIM
    ]
    seen = {}
    for label in hostile:
        ids, _sigs = ci_exemption.bash_shard_failures(f"❌ failed shard: {label}")
        assert len(ids) == 1, f"{label!r} produced {ids!r}"
        token = ids[0][len(ci_exemption._BASH_SHARD_KEY_PREFIX):]
        assert ci_exemption._SHARD_TOKEN_RE.match(token), (
            f"{label!r} produced a token outside the encoder's own alphabet: {token!r}"
        )
        assert ci_exemption.is_failure_key(ids[0]), (
            f"{label!r} -> {ids[0]!r} is REJECTED by the row door: the id would be produced, "
            "printed, and silently dropped, so `decide` would see an empty PR set and emit "
            "`CLEAN blocked=0` for a RED PR"
        )
        assert ci_exemption.is_failure_key_loose(ids[0]), label
        seen.setdefault(ids[0], []).append(label)
    collisions = {k: v for k, v in seen.items() if len(v) > 1}
    assert not collisions, f"two different labels share one identity: {collisions}"
    # …and a plain path is still the path, so main and the PR compare on the real shard name.
    assert ci_exemption.bash_shard_failures(
        "❌ failed shard: scripts/x/y.sh"
    )[0] == ["bash-shard::scripts/x/y.sh"]
    # ⛔ THE ENCODER'S EXACT OUTPUT, not merely "inside the alphabet" (#2648 cycle-6): the `%`
    # RE-ESCAPE is what stops a path from FORGING an escape, and it was asserted nowhere — passing
    # `%` through left the suite green while `scripts/a,b.sh` and `scripts/a%2Cb.sh` collapsed onto
    # one identity. Both directions are pinned, by exact token.
    assert ci_exemption.bash_shard_failures(
        "❌ failed shard: scripts/a%41.sh"
    )[0] == ["bash-shard::scripts/a%2541.sh"]
    assert ci_exemption.bash_shard_failures(
        "❌ failed shard: scripts/a,b.sh"
    )[0] == ["bash-shard::scripts/a%2Cb.sh"]
    # …including `**`, which the bold-stripping must NOT touch when it is part of a path: stripping
    # it from the whole line (the sibling parser's rule) made `scripts/a**b.sh` and `scripts/ab.sh`
    # one identity, and a swept filename can carry `**` through `for f in $pattern` literally.
    assert ci_exemption.bash_shard_failures(
        "❌ failed shard: scripts/a**b.sh"
    )[0] == ["bash-shard::scripts/a%2A%2Ab.sh"]
    for a, b in (
        ("scripts/a,b.sh", "scripts/a%2Cb.sh"),   # `%` passthrough would fold these
        ("scripts/a b.sh", "scripts/a-b.sh"),     # a `-` fallback would fold these
        ("scripts/a**b.sh", "scripts/ab.sh"),     # whole-line `**` stripping would fold these
    ):
        ka, _ = ci_exemption.bash_shard_failures(f"❌ failed shard: {a}")
        kb, _ = ci_exemption.bash_shard_failures(f"❌ failed shard: {b}")
        assert ka != kb, f"{a!r} and {b!r} share one identity: {ka!r}"
    # …and the BOLD rendering still parses, since the pairs are consumed in the bullet position.
    assert ci_exemption.bash_shard_failures(
        "❌** **failed shard: scripts/x/y.sh"
    )[0] == ["bash-shard::scripts/x/y.sh"]
    # The two labels that collided under the cycle-5 per-character fallback (`%%%02X` has no fixed
    # width): they must stay distinct.
    a = ci_exemption.bash_shard_failures("❌ failed shard: \U0001F600")[0]
    b = ci_exemption.bash_shard_failures("❌ failed shard: \x1f600")[0]
    assert a != b, f"the encoder is not injective: {a!r} == {b!r}"


def test_bash_shard_identity_is_injective_over_the_listed_shards():
    """⛔ TWO DIFFERENT SHARDS MUST NOT SHARE ONE IDENTITY (#2648 reviews 2 and 3).

    An identity is what the rail compares against main's baseline, so a collision lets a shard
    nobody has ever run be exempted on the strength of an unrelated shard's history — measured:
    with the identity slugged, `scripts/a-b.test.sh` and `scripts/a/b.test.sh` both produced
    `bash-shard::scripts-a-b.test.sh`, and `decide` returned `exempt` for the colliding key.
    The constant `bash-shard` signature cannot save it, because EVERY shard carries it.

    Reads the REAL list (not a fixture), and asserts the token IS the path verbatim — the
    earlier version of this vector fed `path` + its trailing `# comment` (every listed line has
    one), so all 80 took the old slug fallback and the vector stayed green while asserting a
    token nobody would ever compare. Caught in #2648 review cycle 3.
    """
    # ⛔ THE ORACLE IS `--list`, NOT THE RUNNER'S OWN TEXT (#2838). This vector used to parse
    # `run_shard <path>` rows out of `scripts/run-bash-shards.sh` — a SECOND copy of the list, which
    # #2838 deleted: the enumerated rows ran every suite twice beside the derived loop, so the two
    # lists disagreed by construction (`executed 212 of 108 listed`) and this vector asserted against
    # the half that was wrong. Reading `--list` asserts against the list the lanes ACTUALLY execute,
    # and it is also the shape that cannot pass vacuously: a file-text grep decomposes the moment the
    # runner stops enumerating, whereas a broken `--list` fails the rc assertion below by name.
    runner = Path(__file__).resolve().parent.parent / "scripts/run-bash-shards.sh"
    proc = subprocess.run(
        ["bash", str(runner), "--list"], capture_output=True, text=True, timeout=120
    )
    assert proc.returncode == 0, (
        f"`{runner.name} --list` failed (rc {proc.returncode}): {proc.stderr[-2000:]}"
    )
    listed = [ln.strip() for ln in proc.stdout.splitlines() if ln.strip()]
    assert listed, "`--list` printed nothing — this vector would pass vacuously"
    assert len(listed) >= 60, (
        f"`--list` printed only {len(listed)} listed shards — the list shrank below the floor this "
        "vector needs to be more than a coincidence"
    )
    ids = {}
    for path in listed:
        got, _sigs = ci_exemption.bash_shard_failures(f"❌ failed shard: {path}")
        assert len(got) == 1, f"{path!r} produced {got!r}"
        # ⛔ THE ASSERTION THAT MAKES THIS VECTOR LOAD-BEARING: for a listed path the identity
        # is the PATH, not a transformation of it. It fails the moment a slug (or any lossy
        # fold) is re-introduced.
        assert got[0] == "bash-shard::" + path, (
            f"the identity is not the path verbatim for {path!r}: {got[0]!r} — a lossy token "
            "can fold two shards onto one identity"
        )
        ids.setdefault(got[0], []).append(path)
        # …and the key must carry no whitespace: the family's charset in `_NON_NODEID_KEY_RE`
        # is `[A-Za-z0-9_./%\-]`. The rate table is TAB-delimited since #3686, so the table's
        # old `uniq -c | awk` constraint is NOT the reason — this charset is.
        assert re.search(r"\s", got[0]) is None, got[0]
    collisions = {k: v for k, v in ids.items() if len(v) > 1}
    assert not collisions, f"distinct shards share one identity: {collisions}"
    assert len(ids) == len(set(listed)), "the count drifted from the list"

    # ⛔ AND THE PAIRS THAT DO COLLIDE under a lossy token — the reason injectivity is a
    # REQUIREMENT, not a nicety. Each pair is one character apart; a slug, a whitespace fold,
    # or any `_slug`-style fallback collapses one of them.
    for a, b in (
        ("scripts/a-b.test.sh", "scripts/a/b.test.sh"),      # `/` and `-` under `_slug`
        ("scripts/a b.test.sh", "scripts/a_b.test.sh"),      # whitespace fold
        ("scripts/a@b/c.test.sh", "scripts/a-b@c.test.sh"),  # `_slug` charset fold
    ):
        ka, _ = ci_exemption.bash_shard_failures(f"❌ failed shard: {a}")
        kb, _ = ci_exemption.bash_shard_failures(f"❌ failed shard: {b}")
        assert ka != kb, (
            f"two different shards collapsed onto one identity ({ka!r}): the token is lossy, "
            "so a shard main never ran can be exempted on an unrelated shard's baseline"
        )
        assert ci_exemption.is_failure_key(ka[0]), (
            f"{ka[0]!r} is not in the row door's universe — the identity would be dropped"
        )
    assert ci_exemption.bash_shard_failures(
        "❌ failed shard: scripts/a-b.test.sh"
    )[0] == ["bash-shard::scripts/a-b.test.sh"]


def test_6798_the_row_door_still_rejects_junk():
    """FAIL-CLOSED: the widened predicate must not become a wildcard.

    `is_failure_key` gates MAIN's rate table — the exemption allowlist. Admitting
    a loose string there is a false-exemption vector, not a formatting nicety.
    """
    for junk in (
        "random-string",
        "watchdog-kill::OTHER",          # not the one identity we emit
        "collect-error::notapyfile",     # must be a .py path
        "collect-error::",               # empty path
        "collect-error::tests/a.py::x",  # a nodeid is NOT a collect-error key
        "bash-shard::",                  # empty shard path
        "bash-shard::a b",               # whitespace is outside _NON_NODEID_KEY_RE's charset
        "runner::",                      # empty job slug
        "bash-shard::x::y",              # a nodeid is not a shard key
    ):
        assert not is_failure_key_loose(junk), f"{junk!r} must NOT buy a failure key"


# ── #9331 · a MEASURED value is not a different failure ───────────────────
#
# THE DEFECT (tortoise #9331). `normalize_signature` masks addresses, UUIDs, hex
# run ids, `team_*` tenants and `host:port`, but NOT a measured DURATION. A test
# whose assertion message interpolates its own measurement therefore has a
# per-run signature, and `_signatures_overlap`'s SUBSET rule can never hold — an
# id main measures red at 25% is BLOCKed forever as "a DIFFERENT failure":
#
#   BLOCK : tests/test_ep_local_395.py::test_ac5_interactive_latency_zone
#           signature differs from main's (1/1 (100%) vs 1/4 (25%))
#           — same id, a DIFFERENT failure is not exempt
#
# A duration is ENVIRONMENTAL substrate (the machine's load changed), not the
# data the assertion is about — the same axis the mask list already excludes ids
# by. A COMPARISON-OPERATOR bound is the one exception honoured (see the module
# comment); a fractional bound written as a noun phrase is a DECLARED residual,
# pinned below, because this repo also uses those nouns to LABEL measurements
# ("probe exceeded its bound: 1.21s"), so a noun list fails both ways at once.

_EP_LATENCY_MSG_A = "local EP took 1.21s — interactive budget is ≤1s"
_EP_LATENCY_MSG_B = "local EP took 1.47s — interactive budget is ≤1s"


def test_9331_two_measured_durations_of_one_assertion_are_one_signature():
    """RED before the fix: the two texts normalise to themselves and never match."""
    a = ci_exemption.normalize_signature(_EP_LATENCY_MSG_A)
    b = ci_exemption.normalize_signature(_EP_LATENCY_MSG_B)

    # …and the mask is APPLIED, not merely absent from both sides (equality alone
    # would pass on an unfixed tree where both stayed raw).
    assert "<MEAS1:s>" in a and "1.21s" not in a, a
    assert a == b, (
        "a measured duration must not be part of the signature — main's\n"
        f"{_EP_LATENCY_MSG_A!r} and the PR's {_EP_LATENCY_MSG_B!r} are ONE failure"
    )

    # The shapes this repo actually renders, incl. a noun LABEL (which a bound-noun
    # allowlist would have treated as a bound and left volatile — review cycle 4).
    for left, right in [
        ("probe exceeded its bound: 1.21s", "probe exceeded its bound: 1.47s"),
        ("probe overran its bound: 1.21s", "probe overran its bound: 1.99s"),
        ("took 1.21s and the budget is ≤1s", "took 1.47s and the budget is ≤1s"),
        ("assert elapsed < 1.2, took 1.21s", "assert elapsed < 1.2, took 1.47s"),
        ("the budget was exceeded, took 1.21s", "the budget was exceeded, took 1.47s"),
    ]:
        assert ci_exemption.normalize_signature(left) == (
            ci_exemption.normalize_signature(right)
        ), f"a measurement stayed volatile: {left!r} vs {right!r}"


def test_9331_the_measured_duration_case_is_EXEMPT_end_to_end():
    """The acceptance the issue asks for: the rail's own decision, not just the mask.

    main measured this id red 1/4 with a signature carrying ITS run's elapsed
    value; the PR's run carries a different elapsed value. Same id, same
    assertion — the exemption must be available.
    """
    main_sig = ci_exemption.normalize_signature(f"AssertionError: {_EP_LATENCY_MSG_A}")
    pr_sig = ci_exemption.normalize_signature(f"AssertionError: {_EP_LATENCY_MSG_B}")

    decision = decide(
        {ID: _f(1, 1, pr_sig)},
        {ID: Rate(1, 4)},
        main_signatures={ID: frozenset({main_sig})},
        k_pr=1,
    )

    assert not decision.any_blocked, (
        "same id + same assertion + main's own measurement must EXEMPT; got "
        f"{[b.reason for b in decision.blocked]}"
    )
    assert len(decision.exempt) == 1


def test_9331_an_operator_bound_stays_SIGNAL_and_a_moved_one_BLOCKs():
    """A comparison-operator bound is a LIMIT: moving it is a different failure.

    This is the one bound marker honoured, because it is unambiguous — a noun
    phrase cannot be told apart from a measurement label (see the module comment).
    """
    for left, right in [
        ("assert local EP ≤1.5s", "assert local EP ≤9.5s"),
        ("assert elapsed < 0.1s", "assert elapsed < 0.5s"),
        ("assert waited <= 2.5s", "assert waited <= 7.5s"),
        # The other three branches of _BOUND_OPERATOR_RE, each pinned because a moved
        # LOWER bound that stopped being recognised would be MASKED and would then
        # inherit main's exemption — the fail-OPEN direction (review cycle 7), plus
        # the bare `≥` member of the character class that no other case exercises.
        ("assert took >= 2.5s", "assert took >= 7.5s"),
        ("assert took > 2.5s", "assert took > 7.5s"),
        ("assert budget == 1.5s", "assert budget == 9.5s"),
        ("assert waited ≤ 2.5s", "assert waited ≥ 7.5s"),
        # A bound that FOLLOWS an earlier `<`/`<=` in the same message: the masked-token
        # strip must not read that ``<`` … ``>`` span as a mask and free the bound.
        # Cycles 8 and 9 each measured a form of this collapsing into ONE signature
        # (fail-OPEN); the SPACED and the UNSPACED form are both pinned because the
        # first fix ("the inner text starts with a name") only closed the spaced one —
        # ``<b and p99 >`` starts with a letter, so the strip ate the operator.
        ("assert waited <= 2.5s and p99 > 7.5s", "assert waited <= 2.5s and p99 > 9.5s"),
        ("assert elapsed < 1.2 and took >= 2.5s", "assert elapsed < 1.2 and took >= 7.5s"),
        ("assert a<b and p99 >= 2.5s", "assert a<b and p99 >= 9.5s"),
        ("cost<budget: took >= 2.5s", "cost<budget: took >= 9.5s"),
    ]:
        assert ci_exemption.normalize_signature(left) != (
            ci_exemption.normalize_signature(right)
        ), f"an operator bound was masked: {left!r} vs {right!r}"

    main_sig = ci_exemption.normalize_signature("AssertionError: budget is ≤1.5s at 40 claims")
    pr_sig = ci_exemption.normalize_signature("AssertionError: budget is ≤9.5s at 40 claims")
    decision = decide(
        {ID: _f(1, 1, pr_sig)},
        {ID: Rate(1, 4)},
        main_signatures={ID: frozenset({main_sig})},
        k_pr=1,
    )
    assert decision.any_blocked, "a moved operator bound must not inherit the exemption"
    assert "signature differs" in decision.blocked[0].reason


def test_9331_slot_ordinals_are_one_left_to_right_pass():
    """The slot is the duration's ORDINAL among its siblings, on a dense line too.

    The slot table is precomputed in a single pass (review cycle 7: the per-match
    prefix recount was O(n × k), 4.9 s on a 60 KB duration-dense line). The risk of
    that change is an off-by-one in the ordinals, so the ordinals are pinned here
    exactly — including a bound (left RAW) sitting BETWEEN two masked measurements,
    which must still consume its ordinal and must not shift the ones after it.
    """
    dense = "timings " + " ".join(f"{i}.5s" for i in range(1, 41))
    assert ci_exemption.normalize_signature(dense) == "timings " + " ".join(
        f"<MEAS{i}:s>" for i in range(1, 41)
    )

    interleaved = "a 1.5s b >= 2.5s c 3.5s"
    # 1.5s → slot 1; '>= 2.5s' is a BOUND → stays raw but is still ordinal 2;
    # 3.5s → slot 3. A counter that only advanced on MASKED matches would emit
    # <MEAS2:s> here and make two different assertions collide.
    assert ci_exemption.normalize_signature(interleaved) == (
        "a <MEAS1:s> b >= 2.5s c <MEAS3:s>"
    )

    # A bare `=` is an INTERPOLATION, not a bound (``elapsed=1.21s``), so that value
    # is masked like any other measurement — the exclusion of ``=`` from
    # _BOUND_OPERATOR_RE, documented but previously untested.
    assert ci_exemption.normalize_signature("elapsed=1.21s") == "elapsed=<MEAS1:s>"

    # Same message twice must be identical, INCLUDING across an interleaved call on a
    # different text, and the slot table must be BOUND TO THE TEXT it was built from —
    # asserted directly on the cache contract, because "call the pure function twice"
    # cannot fail on a leak (cycle 9).
    ci_exemption._duration_slot_table.cache_clear()
    first = ci_exemption.normalize_signature(dense)
    ci_exemption.normalize_signature("unrelated 2.5s and 3.5s text")
    assert ci_exemption.normalize_signature(dense) == first
    assert ci_exemption._duration_slot_table.cache_info().hits >= 1, (
        "the slot table was rebuilt for the same text — the cache is not keyed on it"
    )
    assert set(
        ci_exemption._duration_slot_table("unrelated 2.5s and 3.5s text").values()
    ) == {1, 2}, "a slot table carries ordinals from a DIFFERENT text"


def test_9331_an_arrow_is_not_a_bound_operator():
    """``->`` / ``=>`` end in an operator character but are not comparisons.

    Cycle 9: ``_BOUND_OPERATOR_RE`` accepted any trailing ``>``/``=``, so
    ``phase collect -> 1.21s`` left the measurement RAW and the #9331 signature
    stayed volatile — and ``this test 9.07s -> 0.73s CPU`` (this repo's own
    wording) masked only the FIRST value, leaving the second volatile forever.
    """
    for left, right in [
        ("phase collect -> 1.21s", "phase collect -> 1.47s"),
        ("this test 9.07s -> 0.73s CPU", "this test 8.11s -> 1.29s CPU"),
        ("took => 2.5s", "took => 7.5s"),
    ]:
        assert ci_exemption.normalize_signature(left) == (
            ci_exemption.normalize_signature(right)
        ), f"an arrow was read as a bound: {left!r} vs {right!r}"


def test_9331_every_declared_unit_masks_and_the_unit_rides_the_token():
    """All 13 declared units mask, and the UNIT stays in the token.

    The unit is load-bearing signal: ``1.21ms`` and ``1.21s`` are different
    measurements. Cycle 9 found that only ``s`` and ``ms`` were exercised, so
    dropping ``µs``/``μs``/``secs``/``mins`` … from the alternation would have
    reddened nothing while silently re-opening #9331 for those units.
    """
    for unit in (
        "ns", "us", "µs", "μs", "ms", "seconds", "second", "secs", "sec",
        "minutes", "minute", "mins", "min", "s",
    ):
        one = ci_exemption.normalize_signature(f"took 1.5{unit} here")
        two = ci_exemption.normalize_signature(f"took 7.5{unit} here")
        assert one == two, f"unit {unit!r} was not masked: {one!r} vs {two!r}"
        assert f"<MEAS1:{unit}>" in one, (
            f"unit {unit!r} did not ride the token: {one!r}"
        )
    # SCALE stays signal: same number, different unit → different signature.
    assert ci_exemption.normalize_signature("took 1.21ms") != (
        ci_exemption.normalize_signature("took 1.21s")
    )


def test_9331_a_duration_before_an_id_stays_a_declared_two_pass_residual():
    """A duration emitted immediately BEFORE an id needs TWO passes — declared, pinned.

    The id masks are anchored on a left non-word boundary, and a duration's unit
    letter is a word character, so ``1.5s746b295c`` masks the duration on pass 1 and
    only then exposes the hex id to the ``\b``-anchored ``<HEX>`` rule. Pytest text
    does not produce this shape, but a producer that stores a RAW signature column
    would read a different signature than the writer wrote (writer≠reader ⇒ the
    subset rule blocks forever), so the two-pass result is pinned here rather than
    left to be rediscovered as a permanent block (review cycle 8 finding 2).
    """
    once = ci_exemption.normalize_signature("took 1.5s746b295c")
    assert once == "took <MEAS1:s>746b295c", once
    assert ci_exemption.normalize_signature(once) == "took <MEAS1:s><HEX>"
    # The other reachable member of the family named in the module comment.
    assert ci_exemption.normalize_signature("took 1.5s0x1f") == "took <MEAS1:s>0x1f"
    assert ci_exemption.normalize_signature(
        "took <MEAS1:s>0x1f"
    ) == "took <MEAS1:s><ADDR>"


def test_9331_a_meaningful_number_stays_SIGNAL():
    """The other direction: numbers that ARE the assertion must never be masked."""
    pairs = [
        ("AssertionError: expected status 403, got 404", "AssertionError: expected status 403, got 403"),
        ("orphaned redislite servers after suite: 16 (threshold: 12)",
         "orphaned redislite servers after suite: 12 (threshold: 12)"),
        ("reach rate 91.2% is below the 95% floor", "reach rate 88.4% is below the 95% floor"),
        ("coverage of the closure was 12/40 nodes", "coverage of the closure was 9/40 nodes"),
        # a written-byte count is data, not substrate
        ("wrote 4096 bytes", "wrote 8192 bytes"),
        # SCALE rides the token: three orders of magnitude must not collapse
        ("local EP took 1.21ms — interactive budget", "local EP took 1.21s — interactive budget"),
        # INTEGER durations are declared bounds in practice (≤1s, after 30s): signal
        ("local EP took 1.21s — interactive budget is ≤1s",
         "local EP took 1.21s — interactive budget is ≤9s"),
        ("the probe overran after 30s", "the probe overran after 300s"),
        ("timeout was 30s not 5s", "timeout was 5s not 30s"),
        ("slept 0s vs 5s", "slept 3s vs 9s"),
    ]
    for left, right in pairs:
        assert ci_exemption.normalize_signature(left) != ci_exemption.normalize_signature(right), (
            f"masking became a fail-OPEN: {left!r} and {right!r} collapsed"
        )


def test_9331_a_fractional_noun_phrase_bound_is_a_declared_residual():
    """DECLARED residual (review cycle 4): a noun-phrase fractional bound is masked.

    Four review cycles proved a bound-NOUN allowlist cannot work: this repo labels
    MEASUREMENTS with the same nouns ("probe exceeded its bound: 1.21s"), so every
    wording added to the list left the #9331 signature volatile for real messages.
    The residual is therefore accepted, and the exemption still has to clear the
    independent backstops (`min_runs`, main-present, rate comparison, #5250).

    If a future cut narrows this, THIS test reds — make the change deliberately.
    """
    for left, right in [
        ("the caller was held for 1.2s on a 0.1s bound", "the caller was held for 1.2s on a 0.5s bound"),
        ("the probe exceeded (budget 3.0s)", "the probe exceeded (budget 30.0s)"),
        ("the leg ran over its 1.50s timeout", "the leg ran over its 2.50s timeout"),
        ("the budget is 3.0s", "the budget is 30.0s"),
        ("a limit of 1.5s", "a limit of 9.5s"),
        ("on a bound of 0.1s", "on a bound of 0.5s"),
        ("with a 0.1s offload bound", "with a 0.05s offload bound"),
        ("an acquisition bounded at 0.05s", "an acquisition bounded at 5.0s"),
    ]:
        assert ci_exemption.normalize_signature(left) == (
            ci_exemption.normalize_signature(right)
        ), f"the residual was narrowed — re-derive it: {left!r} vs {right!r}"


def test_9331_the_two_signature_doors_agree_on_a_measured_duration():
    """`ids` and `signatures` must sign the same id the same way (§4.6 coupling)."""
    log = "\n".join([
        "job\tstep\t2026-10-21T09:45:00.0Z == FAILURES ==",
        "job\tstep\t2026-10-21T09:45:00.0Z ____ test_ac5_interactive_latency_zone ____",
        f"job\tstep\t2026-10-21T09:45:00.0Z E       AssertionError: {_EP_LATENCY_MSG_A}",
        "job\tstep\t2026-10-21T09:45:00.0Z E       assert 1.21 < 1.2",
        "job\tstep\t2026-10-21T09:45:00.0Z FAILED tests/test_ep_local_395.py::test_ac5_interactive_latency_zone",
    ])
    parsed = ci_exemption.parse_pr_failure_text(log)
    sigs = parsed.signatures["tests/test_ep_local_395.py::test_ac5_interactive_latency_zone"]

    (sig,) = sigs
    assert "<MEAS1:s>" in sig and "1.21s" not in sig, (
        f"the door stored the raw measurement instead of masking it: {sig!r}"
    )


def test_9331_the_guard_shape_gets_the_same_mask():
    """The mask feeds guard-step IDENTITIES too — declared, and pinned."""
    shape_a = ci_exemption.normalize_guard_error("the slow leg ran over, 1.50s in total")
    shape_b = ci_exemption.normalize_guard_error("the slow leg ran over, 2.25s in total")
    assert "<MEAS1:s>" in shape_a, f"the guard shape did not get the mask: {shape_a}"
    assert ci_exemption.guard_step_key("Slow leg", shape_a) == ci_exemption.guard_step_key(
        "Slow leg", shape_b
    )
    # …and an INTEGER duration stays SIGNAL in the guard door too — uniformly with
    # the signature door (`_GUARD_INT_RE`'s \b\d+\b does not match `90s`).
    int_a = ci_exemption.normalize_guard_error("the leg exceeded its 90s budget")
    int_b = ci_exemption.normalize_guard_error("the leg exceeded its 900s budget")
    assert int_a == "the leg exceeded its 90s budget", int_a
    assert int_a != int_b, "an integer duration became masked — re-derive the fail-OPEN guard"


def test_9331_the_unitless_assert_expansion_is_a_declared_residual():
    """A message-less elapsed assertion stays volatile — pinned THROUGH the parser."""
    assert ci_exemption.normalize_signature("assert 1.47 < 1.2") != (
        ci_exemption.normalize_signature("assert 1.21 < 1.2")
    ), "if this now matches, the mask was widened — re-derive the fail-OPEN guard"
    log = "\n".join([
        "job\tstep\t2026-10-21T09:45:00.0Z == FAILURES ==",
        "job\tstep\t2026-10-21T09:45:00.0Z ____ test_bare ____",
        "job\tstep\t2026-10-21T09:45:00.0Z E       assert 1.47 < 1.2",
        "job\tstep\t2026-10-21T09:45:00.0Z FAILED tests/test_bare.py::test_bare",
    ])
    sigs = ci_exemption.parse_pr_failure_text(log).signatures["tests/test_bare.py::test_bare"]
    assert sigs == frozenset({"assert 1.47 < 1.2"}), (
        f"the residual changed shape — re-derive the mask: {sigs}"
    )


def test_9331_a_duration_used_as_data_is_a_declared_residual():
    """DECLARED residual: a value in a non-bound DATA slot is still masked."""
    a = ci_exemption.normalize_signature("measured 10.36 s of the control's 10.85 s")
    b = ci_exemption.normalize_signature("measured 12.50 s of the control's 19.75 s")
    assert a == b, "if this now differs, the mask was narrowed — re-derive the residual"
    assert a == "measured <MEAS1:s> of the control's <MEAS2:s>", a


def test_9331_out_of_list_units_stay_volatile():
    """DECLARED residuals: units the mask does not cover stay volatile (fail-CLOSED)."""
    for text in ("took 1.5m", "took 1.5h", "waited 3 days", "took 1.2S"):
        assert ci_exemption.normalize_signature(text) == text, (
            f"{text!r} is now masked — that is a new mask axis, re-derive the residuals"
        )


def test_9331_normalisation_is_idempotent_and_never_empties_a_signature():
    """The row readers re-normalise what the writer normalised (§4.6 writer=reader).

    A non-idempotent step makes writer≠reader, and the subset rule then fails
    CLOSED — a permanent block. And an empty signature is a REJECTION, so the mask
    must never reduce a non-empty text to ``''``.
    """
    for text in [
        "1.5s1.7s", "took 1.21s", "took1.21s", "admin 1.2s", "1.5s max",
        _EP_LATENCY_MSG_A, "probe exceeded its bound: 1.21s", "assert elapsed < 0.1s",
        "<MEAS1:s>", "took <MEAS1:s> and <MEAS2:ms>",
    ]:
        once = ci_exemption.normalize_signature(text)
        assert ci_exemption.normalize_signature(once) == once, f"not idempotent: {text!r}"
        assert once, f"normalisation emptied a non-empty text: {text!r}"
    for text in ("1.5s1.7s", "admin 1.2s"):
        assert "<MEAS1:s>" in ci_exemption.normalize_signature(text), text


def test_9331_a_masked_token_closing_angle_is_not_a_bound_operator():
    """A `<ADDR>`/`<HOSTPORT>` mask ENDS IN `>` — that is not a comparison.

    Review cycle 6: the operator test read the closing `>` of an earlier mask as a
    bound operator, leaving the following measurement RAW — the #9331 block back,
    for any message where a masked id precedes the timer.
    """
    for left, right in [
        ("0x1f 1.21s", "0x1f 1.47s"),
        ("127.0.0.1:8080 1.21s", "127.0.0.1:8080 1.47s"),
        ("team_x 1.21s", "team_x 1.47s"),
    ]:
        assert ci_exemption.normalize_signature(left) == (
            ci_exemption.normalize_signature(right)
        ), f"a mask-closing '>' freed the measurement: {left!r} vs {right!r}"
    # …while a real operator is still a bound, and still raw.
    assert ci_exemption.normalize_signature("≤1.5s") != ci_exemption.normalize_signature("≤9.5s")


def test_a_shard_label_is_never_DROPPED_even_when_it_looks_like_source():
    """⛔ THE DIRECTION THAT MUST NEVER INVERT: this pass only ADDS identities (#2700, cycle 3 P1).

    A filter dropping labels containing `$`/backtick/`<`/`>` was written and REVERTED: those are
    legal POSIX filename characters, so the filter also dropped the per-shard arm's REAL identity
    (`❌ FAILED SHARD: scripts/evil$a.sh` — attributed by the parent commit), and `sweep_file()`
    reaches `shard_named_failure` without the listed-shard gate. With any other id present the run
    still advances `extracted`, so `admin-merge.sh`'s `examined > extracted` refusal never fires
    and `decide` then certifies a red PR with `blocked=[]` — the #6798/#2193 fail-open.

    So a label that merely LOOKS unexpanded is an identity like any other: it encodes to a token
    that cannot be in main's rate table, which BLOCKS (over-block, the safe direction). The
    residual — a capture carrying this file's own source verbatim would block forever on
    `bash-shard::%24shard_failed_list` — is declared in the module; the runner prints the expanded
    value, and the per-shard arm has had the same property on `main`.

    MUTATION: reintroduce any label filter over `labels` → the kept-identity assertions RED.
    """
    # The real-path case that the reverted filter broke, on BOTH shapes.
    real = ["❌ FAILED SHARD: scripts/evil$a.sh", "❌ failing shard(s): scripts/evil$a.sh"]
    for log in real:
        assert ci_exemption.bash_shard_failures(log)[0] == [
            "bash-shard::scripts/evil%24a.sh"
        ], log
        assert parse_failed_ids(log, raw_log=True).ok is True, log
    # …and it survives both doors, so it reaches `decide` and BLOCKS instead of vanishing.
    key = "bash-shard::scripts/evil%24a.sh"
    assert ci_exemption.is_failure_key_loose(key)
    assert ci_exemption.is_failure_key(key)
    # Echoed-source / placeholder labels are ALSO kept — over-blocking is the safe direction — and
    # they can never be exempted, because no rate row can carry them.
    for log in (
        "❌ failing shard(s): $shard_failed_list",
        "❌ FAILED SHARD: <path>",
        "❌ failing shard(s): $(pwd)/x.test.sh",
        "❌ FAILED SHARD: `echo x`.test.sh",
    ):
        ids = ci_exemption.bash_shard_failures(log)[0]
        assert len(ids) == 1 and ids[0].startswith("bash-shard::"), log
        assert parse_failed_ids(log, raw_log=True).ok is True, log
    # …and a normal multi-shard recap is unchanged.
    assert ci_exemption.bash_shard_failures(
        "❌ failing shard(s): scripts/x.test.sh, ./scripts/y.test.sh"
    )[0] == ["bash-shard::scripts/x.test.sh", "bash-shard::scripts/y.test.sh"]


# ==========================================================================
# #3105 — THE SHARD ANNOTATION CARRIES THE SHARD'S OWN IDENTITY
# ==========================================================================
#
# THE DEFECT, MEASURED. `scripts/run-bash-shards.sh`'s `run_shard` announces a failing shard
# TWICE from ONE variable: as its own `❌ failed shard: <path>` line (#2643), and as a GitHub
# annotation `::error::bash shard failed: <path>`. The annotation reaches the GUARD-STEP pass,
# which SLUGS the message into `guard-step::<step>::<shape>`. `_slug` is not injective — `/`,
# `-`, `:` and a space all fold to `-` — so `scripts/a-b.test.sh` and `scripts/a/b.test.sh`
# produced ONE identity. Measured on main's own `script-validate` capture (run 41058049016):
# 12 shards arrived as `guard-step::UNKNOWN-STEP::bash-shard-failed-<slugged path>` BESIDE the
# 12 canonical `bash-shard::<path>` ids for the same shards.
#
# WHY IT IS CATEGORY A AND NOT COSMETIC. An identity is what `decide` compares against the
# base's rate table, so a base red on one colliding path could exempt a NEW red on the other —
# the fail-OPEN direction, and #2648's exact defect, which was closed for the `bash-shard::`
# producer while this second producer of the SAME event was left folding paths.
#
# THE FIX maps the annotation onto the shard family's own injective `_shard_token`, so one
# event has one identity on both trees, and the export the operator reads names the shard.
_SHARD_JOB = "bash-suites (2)"
_SHARD_STEP = "UNKNOWN STEP"   # GitHub's own placeholder for a job-level annotation
_SHARD_EXIT = "##[error]Process completed with exit code 1."


def _shard_capture(*contents: str) -> str:
    """A `--log-failed` capture carrying ``contents`` in one failed step, byte-shaped."""
    prefix = f"{_SHARD_JOB}\t{_SHARD_STEP}\t2026-10-30T10:00:00."
    lines = [f"{prefix}{i:07d}Z {content}" for i, content in enumerate(contents)]
    lines.append(f"{prefix}9000000Z {_SHARD_EXIT}")
    return "\n".join(lines) + "\n"


def test_shard_annotation_carries_the_shard_identity_not_a_slug():
    """The guard-step door emits the SHARD's identity for the shard's own annotation.

    MUTATION: drop the `bash_shard_annotation_key` branch from ``guard_step_failures`` → the
    id becomes `guard-step::<step>::bash-shard-failed-scripts-a-b.test.sh` → RED here, and on
    the real capture the SAME suite is reported twice under two identities, one of which the
    base can never match.
    """
    parsed = parse_failed_ids(
        _shard_capture("##[error]bash shard failed: scripts/a/b.test.sh"), raw_log=True
    )

    assert parsed.ids == ["bash-shard::scripts/a/b.test.sh"]
    assert parsed.bash_shard == ["bash-shard::scripts/a/b.test.sh"], (
        "a shard id must be reported with the SHARD family — the operator's remedy is the "
        "shard, not a guard step"
    )
    assert parsed.guard_steps == [], "the shard event is not a guard-step identity as well"


def test_shard_annotation_identity_is_injective_where_the_guard_key_was_not():
    """⛔ THE CATEGORY-A PROPERTY: two different shards must not share one identity.

    This is the vector the change CLOSES. Before it, both paths folded to the same guard key,
    so `decide` could return `exempt` for a shard nobody had ever run on the base — a false
    PASS, not a false block.

    MUTATION: route the annotation back through `guard_step_key` → the two ids become equal →
    RED with the collision named.
    """
    dash = parse_failed_ids(
        _shard_capture("##[error]bash shard failed: scripts/a-b.test.sh"), raw_log=True
    )
    slash = parse_failed_ids(
        _shard_capture("##[error]bash shard failed: scripts/a/b.test.sh"), raw_log=True
    )

    assert dash.ids and slash.ids
    assert dash.ids != slash.ids, (
        "two DIFFERENT shards still share one identity — a base red on one can exempt a new "
        f"red on the other (both read {dash.ids[0]!r})"
    )
    # …and neither is the lossy key, which is the identity that could not discriminate.
    assert not any("guard-step::" in i for i in dash.ids + slash.ids)


def test_shard_annotation_and_its_sibling_line_are_one_identity():
    """ONE failing shard, ONE id — even when the capture carries both of its shapes.

    The two shapes come from the same shell variable in `run_shard`, so a capture that carries
    both must not report the suite twice: a duplicate id inflates the PR's failing set and
    names the same failure under two names.

    MUTATION: let the annotation keep a guard key while the shard line keeps its own → two ids
    for one suite → RED.
    """
    parsed = parse_failed_ids(
        _shard_capture(
            "❌ failed shard: scripts/selftest.sh",
            "##[error]bash shard failed: scripts/selftest.sh",
        ),
        raw_log=True,
    )

    assert parsed.ids == ["bash-shard::scripts/selftest.sh"]
    assert parsed.bash_shard == ["bash-shard::scripts/selftest.sh"]
    assert parsed.guard_steps == []


def test_shard_annotation_ids_door_and_signatures_door_agree():
    """§4.6 compares signatures; a id signed by one door only fails closed and BLOCKS."""
    log = _shard_capture("##[error]bash shard failed: scripts/worker.test.sh")
    parsed_ids = ci_exemption.parse_failed_ids(log, raw_log=True)
    parsed_sigs = ci_exemption.parse_pr_failure_text(log)

    assert parsed_ids.ids == parsed_sigs.ids == ["bash-shard::scripts/worker.test.sh"]
    assert parsed_sigs.signatures[parsed_ids.ids[0]] == frozenset(
        {ci_exemption._BASH_SHARD_SIG}
    ), "the annotation's id must carry the SHARD family's signature, or the subset rule blocks"


def test_shard_annotation_is_exempted_only_when_the_base_measured_the_same_shard():
    """The exemption fires on the IDENTICAL suite — the whole point of the mapping.

    ⛔ THE IDENTITY ASSERTION IS THE LOAD-BEARING ONE (#3105 review, cycle 1). Asserting only
    "the decision exempts it" is VACUOUS: a `guard-step::` key is admitted by `_GUARD_KEY_RE`
    too, so the pre-change code exempts it identically and the vector stays green with the
    mapping removed. Pinning the IDENTITY is what makes the mutation RED.
    """
    key = parse_failed_ids(
        _shard_capture("##[error]bash shard failed: scripts/a/b.test.sh"), raw_log=True
    ).ids[0]
    assert key == "bash-shard::scripts/a/b.test.sh", (
        f"the annotation did not carry the shard identity: {key!r}"
    )
    main_rates = parse_rates(f"{key}\t3\t8\n")
    assert main_rates.rejected == []

    decision = decide(
        {key: Failure(rate=Rate(3, 8), signatures=frozenset({"bash-shard"}))},
        main_rates.rates,
        main_signatures={key: frozenset({"bash-shard"})},
        k_pr=8,
    )

    assert not decision.any_blocked
    assert decision.visible_exemptions(), "an exemption must be RECORDED, never silent"


def test_shard_annotation_absent_from_main_still_blocks():
    """⛔ THE POLARITY PROOF: a NEW red still refuses. Nothing here widens the exemption.

    A shard the base has never measured yields an id absent from the base's table, and that is
    still a PR-unique failure — the change moves an identity, it does not excuse a shard.
    """
    key = parse_failed_ids(
        _shard_capture("##[error]bash shard failed: scripts/brand-new.test.sh"), raw_log=True
    ).ids[0]
    assert key == "bash-shard::scripts/brand-new.test.sh", (
        f"the PR's id is not the shard identity ({key!r}) — this vector would be vacuous"
    )

    decision = decide(
        {key: Failure(rate=Rate(3, 8), signatures=frozenset({"bash-shard"}))},
        {},                      # the base measured NOTHING
        main_signatures={},
        k_pr=8,
    )

    assert decision.any_blocked
    assert decision.blocked[0].blocked is True
    assert "absent from main's failure set" in decision.blocked[0].reason


def test_a_colliding_path_cannot_be_exempted_by_its_sibling():
    """⛔ THE FAIL-OPEN VECTOR, END TO END: the base is red on `a/b`, the PR breaks `a-b`.

    Under the slugged identity both were `…bash-shard-failed-scripts-a-b.test.sh`, so main's
    measurement of one exempted the other — a false PASS. With the shard token they are
    different ids, and the PR's is unknown to the base, so it BLOCKS.

    ⛔ THE PARAMETERS MATTER, and the first version of this vector had them WRONG (#3105 review,
    cycle 1). The exemption fires on the ATTRIBUTION-ONLY branch — `k_pr < min_runs` (#5250),
    which is the production norm because a PR head carries ONE sample per check. At `k_pr=8` the
    RATE comparison catches the collision first (`1.0 > 0.375 * 1.5`) and the vector passed even
    with the defect present. So it runs at `k_pr=1`, and it pins the identity explicitly: under
    the mutation `pr_key` becomes `guard-step::UNKNOWN-STEP::…`, which still satisfies
    `!= base_key`, so a collision assertion alone would not catch the regression.
    """
    base_key = "bash-shard::scripts/a/b.test.sh"
    pr_key = parse_failed_ids(
        _shard_capture("##[error]bash shard failed: scripts/a-b.test.sh"), raw_log=True
    ).ids[0]
    assert pr_key == "bash-shard::scripts/a-b.test.sh", (
        f"the PR's id is not the shard identity ({pr_key!r}) — a lossy key can collide with a "
        "sibling path"
    )
    assert pr_key != base_key

    decision = decide(
        {pr_key: Failure(rate=Rate(1, 1), signatures=frozenset({"bash-shard"}))},
        {base_key: Rate(3, 8)},          # the base is red on the OTHER path only
        main_signatures={base_key: frozenset({"bash-shard"})},
        k_pr=1,
    )

    assert decision.any_blocked, (
        "a shard the base never measured was exempted on a SIBLING path's history — the "
        "collision that made this change necessary"
    )


def test_shard_annotation_redirect_is_narrow_to_a_path():
    """⛔ NARROWNESS (#3105 review, cycle 1): only a SHARD PATH is redirected.

    Keyed on the phrase alone, ANY failed step's annotation beginning `bash shard failed:`
    became a shard identity (`bash shard failed: see logs` → `bash-shard::see%20logs`) — losing
    that failure's step-scoped guard identity, and moving the declared echoed-source residual
    onto an id that IS in the base's table whenever the base is red on that shard, i.e. turning
    a blocking phantom into an exemptable one. Every shard `run-bash-shards.sh --list` prints is
    repo-relative, so requiring a `/` excludes no real shard.

    MUTATION: drop the `/` requirement → the first two assertions RED.
    """
    assert ci_exemption.bash_shard_annotation_key("bash shard failed: see logs") is None
    assert ci_exemption.bash_shard_annotation_key("bash shard failed: none") is None
    assert ci_exemption.bash_shard_annotation_key("redislite server leak: 16") is None
    assert ci_exemption.bash_shard_annotation_key(
        "bash shard failed: scripts/orchestrator-harness/selftest.sh"
    ) == "bash-shard::scripts/orchestrator-harness/selftest.sh"


def test_shard_annotation_preserves_internal_spacing_so_paths_cannot_collide():
    """⛔ ONE SPACE AND TWO SPACES ARE DIFFERENT FILES (#3105 review, cycle 1).

    `_attributable_annotation` collapses whitespace before the guard SHAPE sees it. Routing that
    collapsed text into `_shard_token` made `scripts/a  b.test.sh` and `scripts/a b.test.sh`
    share ONE identity — the very collision class this change closes — and made one file
    disagree with the prose door, which matches the raw line.

    MUTATION: pass the collapsed message into `bash_shard_annotation_key` → the two ids become
    equal → RED; and the two doors stop agreeing → RED.
    """
    one = parse_failed_ids(
        _shard_capture("##[error]bash shard failed: scripts/a b.test.sh"), raw_log=True
    )
    two = parse_failed_ids(
        _shard_capture("##[error]bash shard failed: scripts/a  b.test.sh"), raw_log=True
    )
    prose_one = parse_failed_ids(
        _shard_capture("❌ failed shard: scripts/a b.test.sh"), raw_log=True
    )
    prose_two = parse_failed_ids(
        _shard_capture("❌ failed shard: scripts/a  b.test.sh"), raw_log=True
    )

    assert one.ids and two.ids
    assert one.ids != two.ids, f"two DIFFERENT paths share one id: {one.ids}"
    assert one.ids == prose_one.ids, (one.ids, prose_one.ids)
    assert two.ids == prose_two.ids, (two.ids, prose_two.ids)


def test_shard_annotation_family_is_reported_identically_by_both_doors():
    """⛔ THE COUNTERS, NOT JUST THE IDS (#3105 review, cycle 1).

    The `ids` door partitioned the redirected key into the shard family while the `signatures`
    door did not, so the second printed `guard-steps=1 … bash-shard=0` and then labelled a
    `bash-shard::` id "guard-step failure ATTRIBUTED" — the wrong-surface reporting both doors
    exist to avoid.
    """
    log = _shard_capture("##[error]bash shard failed: scripts/a/b.test.sh")
    ids_door = ci_exemption.parse_failed_ids(log, raw_log=True)
    sig_door = ci_exemption.parse_pr_failure_text(log)

    assert ids_door.guard_steps == sig_door.guard_steps == []
    assert ids_door.bash_shard == sig_door.bash_shard == [
        "bash-shard::scripts/a/b.test.sh"
    ]


# ==========================================================================
# #3174 — THE PARTIAL RECAP MARKS A CAPTURE UNPROVEN, NOT A SHORTER SET
# ==========================================================================
#
# THE DEFECT. Main's `script-validate` was killed mid-run and a killed shard step printed NO recap,
# so the set of shards red on `main` — the REFERENCE SET every batch verdict subtracts — silently
# SHRANK as the job got slower. Measured over three consecutive main runs: 13 / 11 / 10 failing
# shards named, with nothing fixed in between (run `41217287437` was killed at 111 min). A shard
# genuinely red on main then drops out of the baseline, reappears as "a new failure caused by the
# batch", and gets a constituent dropped or reverted on a false signal.
#
# THE CONTRACT PINNED HERE. The runner prints the partial recap from a TERM/INT trap, prefixed
# `⚠️ RECAP INCOMPLETE (k/n shards ran)`. The parser must treat that marker as "this capture holds a
# TRUNCATED SAMPLE, not a set": NO ids on stdout, exit code 4 (which `scripts/ci-failure-set.sh` maps
# onto its `truncated:` state and reports as UNPROVEN), and the word UNPROVEN on stderr. Emitting the
# truncated list instead is exactly the fold the fix exists to stop.
#
# MUTATION THAT MUST GO RED: delete the `bash_shard_recap_incomplete` refusal from `_cmd_ids` → the
# truncated capture yields `bash-shard::scripts/a.test.sh` and rc 0 → the tests below fail.

_INCOMPLETE_MARKER = "⚠️ RECAP INCOMPLETE (2/3 shards ran)"


def test_recap_incomplete_marker_is_recognised_with_or_without_the_emoji():
    """The marker is the SIGNAL, so a rendering that lost the glyph must still be recognised.

    A capture is not the runner's stdout: ANSI stripping and log rendering can drop the variation
    selector, and an unrecognised marker is a SILENT return to #3174's failure mode. The parser
    matches on the phrase, in a log-prefixed line, with or without the emoji.
    """
    prefix = f"{_SHARD_JOB}\t{_SHARD_STEP}\t2026-10-31T17:57:11.1234567Z "
    for line in (
        f"{prefix}{_INCOMPLETE_MARKER} — terminated",
        f"{prefix}\u26a0 RECAP INCOMPLETE (2/3 shards ran)",  # no variation selector
        f"{prefix}  RECAP INCOMPLETE (2/3 shards ran)",
    ):
        assert ci_exemption.bash_shard_recap_incomplete(line) is not None, line
    # …and a COMPLETE capture — recap plus per-shard lines, no marker — is not truncated. Without
    # this half the predicate could be "always True" and every baseline would be UNPROVEN.
    complete = _shard_capture(
        "❌ FAILED SHARD: scripts/a.test.sh",
        "❌ 1 bash shard(s) failed",
        "❌ failing shard(s): scripts/a.test.sh",
    )
    assert ci_exemption.bash_shard_recap_incomplete(complete) is None


def test_ids_door_refuses_a_truncated_capture_and_names_it_unproven(tmp_path):
    """`ids --log` on a capture carrying the marker: rc 4, NO ids, `UNPROVEN` on stderr.

    Run through the CLI (subprocess), because the EXIT CODE is the wire contract the shell rail
    reads — `scripts/ci-failure-set.sh` maps 4 onto `truncated:` (an excluded, UNPROVEN run) and
    everything else onto a parser failure. A call on the function alone would not pin that.
    """
    log = tmp_path / "truncated.log"
    log.write_text(
        _shard_capture(
            "❌ FAILED SHARD: scripts/a.test.sh",
            _INCOMPLETE_MARKER + " — scripts/run-bash-shards.sh was TERMINATED (TERM)",
            "❌ 1 bash shard(s) had failed when this run was killed",
            "❌ failing shard(s): scripts/a.test.sh",
        )
    )
    proc = subprocess.run(
        [sys.executable, str(_CANONICAL_PATH), "ids", "--log", str(log)],
        capture_output=True,
        text=True,
    )
    assert proc.returncode == 4, (
        f"a truncated capture must answer with the truncated state (4), got {proc.returncode}: "
        f"{proc.stderr[-1500:]}"
    )
    assert proc.stdout.strip() == "", (
        "a truncated capture must emit NO ids (a consumer ignoring the code would subtract a "
        f"partial set as if it were the baseline): {proc.stdout!r}"
    )
    assert "UNPROVEN" in proc.stderr, proc.stderr[-1500:]
    assert "RECAP INCOMPLETE" in proc.stderr, proc.stderr[-1500:]


def test_signatures_door_refuses_a_truncated_capture_too(tmp_path):
    """Both doors, one rule — a truncated capture has no signature TABLE either.

    Refusing only the `ids` door would leave `signatures` as the surviving way to publish a set read
    off a run that never finished (and `scripts/ci-failure-set.sh` calls it per run).
    """
    log = tmp_path / "truncated-sig.log"
    log.write_text(_shard_capture("❌ FAILED SHARD: scripts/a.test.sh", _INCOMPLETE_MARKER))
    proc = subprocess.run(
        [sys.executable, str(_CANONICAL_PATH), "signatures", "--log", str(log)],
        capture_output=True,
        text=True,
    )
    assert proc.returncode == 4, f"{proc.returncode}: {proc.stderr[-1500:]}"
    assert proc.stdout.strip() == "", proc.stdout


def test_complete_capture_still_yields_its_ids(tmp_path):
    """THE CONTROL ARM: a complete recap is NOT truncated, so the refusal cannot be vacuous.

    Without this, a predicate that answered "truncated" for every capture would pass the three tests
    above and disable the whole baseline — a false UNPROVEN is its own outage.
    """
    log = tmp_path / "complete.log"
    log.write_text(
        _shard_capture(
            "❌ FAILED SHARD: scripts/a.test.sh",
            "❌ 1 bash shard(s) failed",
            "❌ failing shard(s): scripts/a.test.sh",
        )
    )
    proc = subprocess.run(
        [sys.executable, str(_CANONICAL_PATH), "ids", "--log", str(log)],
        capture_output=True,
        text=True,
    )
    assert proc.returncode == 0, proc.stderr[-1500:]
    assert proc.stdout.strip().splitlines() == ["bash-shard::scripts/a.test.sh"]


# ─── a long nodeid's failure block must SPLIT from its neighbour ───────────────
# Measured on tortoise #15350 / #15341 (2026-12-05). One
# `tests/test_13036_capstone_v2.py::test_every_live_tool_is_accounted_for` failure —
# byte-identical on both sides — produced `AssertionError: <message>` on the PR and
# `AttributeError: AssertionError: <message>` on main (TWO main runs), so the SUBSET rule
# (`_signatures_overlap`) refused a red the PR inherited and `python-ci-gate` could not go
# green on a diff that touched neither.
#
# The prefix came from the NEXT test's trailer, absorbed because its block header was never
# split: pytest sizes a failure header to the terminal width with `max(1, …)` underscores per
# side, so a long nodeid renders as `_ TestCls.test_x _` (N = 1 or 2), and the rule required 3.
#
# ⛔ THE FIX IS AT THE HEADER, NOT AT THE PAIRING. Re-pairing `cur_e` (first `E`) with the
# FIRST trailer also silences the splice, and was REFUSED: a chained exception is ONE block
# with TWO `E` lines and two trailers, so the later trailer IS the propagated type, and
# dropping it collapses `ValueError: KeyError: '<cause>'` to `KeyError: '<cause>'` — one
# signature for two different failures, which exempts a red that changed (fail-OPEN). The
# third case below is that refusal, kept as a guard.
_SPLICE_CAPTURE = """\
____________________ test_every_live_tool_is_accounted_for _____________________
    def test_every_live_tool_is_accounted_for():
>       assert not unknown, (
E       AssertionError: this file names tool(s) that are not live (retired or never existed)
E       assert not {'some_retired_door'}
tests/test_13036_capstone_v2.py:689: AssertionError
_ TestWritesAreReadableBack.test_ingest_returns_a_batch_receipt_for_a_REAL_bundle _
    def test_ingest_returns_a_batch_receipt_for_a_REAL_bundle(self, seeded):
>       assert out.get("batch_id"), out
E       AttributeError: '_PlainText' object has no attribute 'get'
tests/test_13036_capstone_v2.py:1574: AttributeError
FAILED tests/test_13036_capstone_v2.py::test_every_live_tool_is_accounted_for - AssertionError: this file names tool(s) that are not live (retired or never existed)
FAILED tests/test_13036_capstone_v2.py::TestWritesAreReadableBack::test_ingest_returns_a_batch_receipt_for_a_REAL_bundle - AttributeError: '_PlainText' object has no attribute 'get'
"""

#: ONE block, ONE trailer — the healthy path. The `E` line deliberately does NOT repeat the
#: exception class (`E       assert False`, not `E       AssertionError: …`), so the class can
#: only come from the trailer: a pairing/accumulator change that drops `cur_exc` is VISIBLE
#: here. With a class-repeating `E` line this fixture would pass either way and buy nothing
#: (review cycle 1, P2 — measured: a `cur_exc = None` mutant passed the earlier version).
_SINGLE_BLOCK_CAPTURE = """\
____________________ test_only_one_failure_here _____________________
    def test_only_one_failure_here():
>       assert False, "the stable message"
E       assert False
tests/test_alpha.py:12: AssertionError
FAILED tests/test_alpha.py::test_only_one_failure_here - assert False
"""

#: A CHAINED exception: one block, TWO `E` lines, TWO trailers. `KeyError` is the cause and
#: `ValueError` the propagated type; the signature must carry BOTH, or a PR that changes only
#: the propagated type would match main's row and be exempted.
_CHAINED_CAPTURE = """\
____________________ test_chain _____________________
    def test_chain():
        try:
>           raise KeyError('inner-cause')
E           KeyError: 'inner-cause'
tests/test_chain.py:3: KeyError
During handling of the above exception, another exception occurred:
    def test_chain():
>       raise ValueError('outer-final')
E       ValueError: outer-final
tests/test_chain.py:5: ValueError
FAILED tests/test_chain.py::test_chain - ValueError: outer-final
"""


def _signatures_from(tmp_path, name, text):
    """Run the CLI door, exactly as `scripts/ci-failure-set.sh` does, and return stdout."""
    log = tmp_path / name
    log.write_text(text)
    proc = subprocess.run(
        [sys.executable, str(_CANONICAL_PATH), "signatures", "--log", str(log)],
        capture_output=True,
        text=True,
    )
    assert proc.returncode == 0, proc.stderr[-1500:]
    return proc.stdout


def test_a_long_nodeid_header_splits_from_its_neighbour(tmp_path):
    """The neighbour's exception class must not be prefixed onto this id's assertion.

    The neighbour's header renders with 1–2 underscores per side (`_ TestCls.test_x _`);
    with a `_{3,}` header rule it never splits, the neighbour's body folds into this block,
    and `cur_exc` becomes the neighbour's `AttributeError`. The id's signature is then a
    function of which NEIGHBOUR failed — which main can never be made to match.
    """
    out = _signatures_from(tmp_path, "splice.log", _SPLICE_CAPTURE)
    row = [
        line
        for line in out.splitlines()
        if line.startswith(
            "tests/test_13036_capstone_v2.py::test_every_live_tool_is_accounted_for\t"
        )
    ]
    assert row, f"the id is missing from the signature table entirely: {out!r}"
    signature = row[0].split("\t")[1]
    assert not signature.startswith("AttributeError:"), (
        "the neighbour's exception class was prefixed onto this id's assertion — the block "
        f"did not split: {signature!r}"
    )
    assert signature.startswith("AssertionError: this file names tool(s)"), signature


def test_one_block_one_trailer_keeps_its_exception_class(tmp_path):
    """CONTROL ARM: the healthy single-block path must keep consulting the trailer.

    The `E` line names no exception class, so the signature's type can only come from
    `tests/test_alpha.py:12: AssertionError`. A mutant that drops `cur_exc` (e.g. a
    "pair the first `E` with the first trailer" rewrite that never assigns) loses the type
    and REDs here.
    """
    out = _signatures_from(tmp_path, "single.log", _SINGLE_BLOCK_CAPTURE)
    assert (
        "tests/test_alpha.py::test_only_one_failure_here\tAssertionError: assert False" in out
    ), out


# ── #9331 · timestamps, tracked-file counts and tree-shifted `path:line` cites ──
#
# Measured on tortoise #16985: three `test_10893_pre_handler_parts` rows embed
# `server_code`'s payload, whose `process_started_at`/`baseline_at` timestamps and
# `tracked` file count differ on every run; and `test_deploy_workflow`'s census
# assertion prints `path.ext:LINE` for every site, so a PR that inserts N lines
# above any listed file moves the numbers. Both are the substrate, not the
# failure — without masking them, same id + same assertion + main 11/15 red
# still BLOCKs as "a DIFFERENT failure".
_PR_16985_SERVER_CODE_A = (
    "AssertionError: {'body': {'jsonrpc': '2.0', 'id': 1, 'result': {'_meta': "
    "{'fastmcp': {'wrap_result': True}, 'tortoise': {'server_code': {'stale': False, "
    "'process_started_at': '2026-12-20T10:11:20Z', 'baseline_at': '2026-12-20T10:11:20Z', "
    "'tracked': 186, ...}}}, 'content': [{'text': '[]', 'type': 'text'}], "
    "'isError': False, 'structuredContent': {'result': []}}}}"
)
_PR_16985_SERVER_CODE_B = (
    "AssertionError: {'body': {'jsonrpc': '2.0', 'id': 1, 'result': {'_meta': "
    "{'fastmcp': {'wrap_result': True}, 'tortoise': {'server_code': {'stale': False, "
    "'process_started_at': '2026-12-20T07:59:30Z', 'baseline_at': '2026-12-20T07:59:30Z', "
    "'tracked': 220, ...}}}, 'content': [{'text': '[]', 'type': 'text'}], "
    "'isError': False, 'structuredContent': {'result': []}}}}"
)
_PR_16985_CENSUS_A = (
    "AssertionError: the census note's `app.current_org_id` count is not the 38 "
    "this tree returns (tortoise/record_projection.py:11887, "
    "tortoise/record_projection.py:12151, tools/record_tenant_count.py:12): "
    "a count with no tree pin re-stales on the next main-side edit"
)
_PR_16985_CENSUS_B = (
    "AssertionError: the census note's `app.current_org_id` count is not the 38 "
    "this tree returns (tortoise/record_projection.py:11896, "
    "tortoise/record_projection.py:12160, tools/record_tenant_count.py:21): "
    "a count with no tree pin re-stales on the next main-side edit"
)


def test_9331_timestamps_and_tracked_count_in_server_code_are_one_signature():
    """The `test_10893` payload pair must collapse to one signature AND exempt."""
    a = ci_exemption.normalize_signature(_PR_16985_SERVER_CODE_A)
    b = ci_exemption.normalize_signature(_PR_16985_SERVER_CODE_B)
    assert "<TS>" in a and "2026-12-20" not in a, a
    assert "'tracked': <N>" in a, a
    assert a == b, f"the server_code substrate is still in the signature: {a!r} vs {b!r}"
    # normalisation is idempotent (the writer and the row reader normalise the
    # same text — a second pass must be a no-op)
    assert ci_exemption.normalize_signature(a) == a

    decision = decide(
        {ID: _f(1, 1, b)},
        {ID: Rate(11, 15)},
        main_signatures={ID: frozenset({a})},
        k_pr=1,
    )
    assert not decision.any_blocked, (
        "same id + same server_code payload must EXEMPT; got "
        f"{[v.reason for v in decision.blocked]}"
    )
    assert len(decision.exempt) == 1


def test_9331_a_shifted_path_line_citation_is_one_signature():
    """A PR's inserted lines must not turn main's census red into a new failure."""
    a = ci_exemption.normalize_signature(_PR_16985_CENSUS_A)
    b = ci_exemption.normalize_signature(_PR_16985_CENSUS_B)
    assert "tortoise/record_projection.py:<LINE>" in a, a
    assert "11887" not in a and "12151" not in a, a
    assert a == b, f"the line numbers are still in the signature: {a!r} vs {b!r}"
    assert ci_exemption.normalize_signature(a) == a

    decision = decide(
        {ID: _f(1, 1, b)},
        {ID: Rate(13, 17)},
        main_signatures={ID: frozenset({a})},
        k_pr=1,
    )
    assert not decision.any_blocked, (
        "a tree-shifted path:line citation must EXEMPT; got "
        f"{[v.reason for v in decision.blocked]}"
    )


def test_9331_the_new_masks_stay_CONTEXT_GATED_and_keep_signal():
    """Fail-open controls: only the measured volatiles are masked, never data."""
    n = ci_exemption.normalize_signature
    # a bare date or a bare clock is not a wall-clock reading of the substrate
    for text in (
        "AssertionError: deadline 2026-12-20 missed",
        "AssertionError: expected 12:34:56, got 00:00:00",
    ):
        assert n(text) == text, text
    # a `tracked` key OUTSIDE a server_code payload is data, not the freshness count
    left = "AssertionError: {'tracked': 5} != {'tracked': 6}"
    right = "AssertionError: {'tracked': 9} != {'tracked': 6}"
    assert n(left) == left and n(left) != n(right), (
        "a generic tracked count was masked — that is the fail-OPEN direction"
    )
    # the server_code `stale` flag is the failure's SUBJECT, not substrate
    stale = _PR_16985_SERVER_CODE_A.replace("'stale': False", "'stale': True")
    assert n(stale) != n(_PR_16985_SERVER_CODE_A), (
        "the server_code freshness flag was masked into the same signature"
    )
    # a line number NOT attached to a recognised source path stays signal
    for left, right in (
        ("AssertionError: lines [39922, 39976]", "AssertionError: lines [39931, 39985]"),
        ("AssertionError: at not-a-file:12", "AssertionError: at not-a-file:34"),
        ("AssertionError: v1.2.3:45 differs", "AssertionError: v1.2.3:99 differs"),
    ):
        assert n(left) != n(right), (
            f"line numbers outside a path:line citation collapsed: {left!r} vs {right!r}"
        )


def test_a_chained_exception_keeps_its_propagated_type(tmp_path):
    """GUARD ARM: the propagated exception type is part of the signature.

    This is the REFUSAL behind `_BLOCK_HEADER_RE`'s own comment: re-pairing `cur_e` with the
    FIRST trailer silences the splice above but drops the outer type, so
    `ValueError: KeyError: '<cause>'` and `TypeError: KeyError: '<cause>'` collapse into one
    signature — a PR that changed the failure would be exempted against main's row. Measured
    on this capture: the pairing rewrite answers `KeyError: 'inner-cause'`, the header fix
    answers `ValueError: KeyError: 'inner-cause'`.
    """
    out = _signatures_from(tmp_path, "chained.log", _CHAINED_CAPTURE)
    assert (
        "tests/test_chain.py::test_chain\tValueError: KeyError: 'inner-cause'" in out
    ), out
