#!/usr/bin/env python3
"""Tests for mcp-servers/orchestrator/question_triage.py (#4897).

Hermetic: every classifier call uses an injected transport. The committed
50-case labelled corpus drives routing, guarded-domain safety, opaque/trivial
catch rates, and repeat stability; separate contracts pin the schema, strict
validation, redirect refusal, model_served echo, degraded fallback, mechanical
jargon linter, brief format, and durable receipt state machine.
"""

from __future__ import annotations

import base64
import fcntl
import hashlib
import importlib.util
import json
import math
import os
import subprocess
import sys
import tempfile
import threading
import time

import pytest

_HERE = os.path.dirname(os.path.abspath(__file__))
_MOD_PATH = os.path.join(_HERE, "question_triage.py")
_CORPUS_PATH = os.path.join(_HERE, "fixtures", "owner_question_corpus.json")


def _load():
    spec = importlib.util.spec_from_file_location("question_triage_under_test", _MOD_PATH)
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


qt = _load()


@pytest.fixture(autouse=True)
def _isolate_home_and_credentials(monkeypatch, tmp_path):
    """#4945: prevent tests from reading real host $HOME/.pi/agent/jev-config.json
    or ambient API keys and making live calls to api.typesafe.ai."""
    fake_home = tmp_path / "isolated-home"
    fake_home.mkdir()
    monkeypatch.setenv("HOME", str(fake_home))
    monkeypatch.setenv("CELL_HOME", str(fake_home))
    for var in (
        "TORTOISE_MCP_API_KEY",
        "TORTOISE_API_KEY",
        "TYPESAFE_API_KEY",
        "JEV_API_KEY",
        "DEEPSEEK_API_KEY",
        "ORCH_QUESTION_FALLBACK_KEY",
        "ORCH_QUESTION_FALLBACK_KEY_ENV",
        "ORCH_QUESTION_FALLBACK_URL",
        "ORCH_QUESTION_FALLBACK_MODEL",
        "ORCH_QUESTION_RECEIPT_DIR",
        "ORCH_QUESTION_RECEIPT_REMOTE",
        "ORCH_QUESTION_RECEIPT_HOST",
        "ORCH_HOST_NAME",
        "T3CODE_THREAD_ID",
        "T3_THREAD_ID",
        "T3_MCP_URL",
        "T3_MCP_BEARER_TOKEN",
    ):
        monkeypatch.delenv(var, raising=False)
    monkeypatch.setenv("GIT_ALLOW_PROTOCOL", "file")
    return fake_home


def _corpus():
    with open(_CORPUS_PATH, encoding="utf-8") as fh:
        return json.load(fh)["cases"]


def _answers_from_signals(sig, questions):
    answers = {}
    for name, q in questions.items():
        if q["type"] == "noul":
            answers[name] = {"type": "noul", "noul": float(sig.get(name, 0.05))}
        elif q["type"] == "choice":
            answers[name] = {"type": "choice", "choice": sig.get(name, "routine_impl"),
                             "confidence": float(sig.get("domain_confidence", 0.9))}
        elif q["type"] == "score":
            answers[name] = {"type": "score", "score": float(sig.get(name, 1.0)),
                             "confidence": 0.8}
    return answers


def _transport_for(signals, brief_signals=None, *, model="jev-1.14.0", seen=None,
                   status=200):
    def transport(url, headers, body, timeout):
        payload = json.loads(body.decode() if isinstance(body, bytes) else body)
        if seen is not None:
            seen.append({"url": url, "headers": headers, "payload": payload})
        questions = payload.get("questions") or {}
        if "complexity" in questions:
            answers = _answers_from_signals(signals, questions)
        elif "has_genuine_options_and_analysis" in questions:
            sig = dict(brief_signals or {"is_opaque_unclassifiable": 0.05,
                                         "has_genuine_options_and_analysis": 0.92})
            answers = _answers_from_signals(sig, questions)
        else:
            answers = _answers_from_signals(signals, questions)
        return (status, url, json.dumps({
            "model": model,
            "answers": answers,
            "usage": {"input_tokens": 100, "output_tokens": 20},
        }))
    return transport


def _store(tmp_path):
    return qt.ReceiptStore(root=str(tmp_path / "receipts"))


# ── schema + validation contracts ─────────────────────────────────────────────

def test_stage1_schema_is_closed_and_framed():
    assert set(qt.TRIAGE_QUESTIONS) == {
        "is_trivial_yes", "is_process_self_fix", "touches_ux_or_copy",
        "touches_ontology_or_contract", "has_p0_irreversible_risk",
        "is_opaque_unclassifiable", "domain", "complexity",
    }
    # #1903: no JEV scoring of jargon_free / understandable anywhere.
    assert "jargon_free" not in qt.TRIAGE_QUESTIONS
    assert "understandable" not in qt.TRIAGE_QUESTIONS
    assert "jargon_free" not in qt.BRIEF_QUESTIONS
    assert "understandable" not in qt.BRIEF_QUESTIONS
    nouls = [q for q in qt.TRIAGE_QUESTIONS.values() if q["type"] == "noul"]
    assert len(nouls) == 6
    dom = qt.TRIAGE_QUESTIONS["domain"]
    assert dom["type"] == "choice" and set(dom["criteria"]) == set(qt.DOMAINS)
    comp = qt.TRIAGE_QUESTIONS["complexity"]
    assert comp["type"] == "score" and len(comp["criteria"]) == 5
    for name, q in list(qt.TRIAGE_QUESTIONS.items()) + list(qt.BRIEF_QUESTIONS.items()):
        assert qt.UNTRUSTED_STATE_FRAMING in q["instructions"], name


def test_validation_rejects_bool_nan_inf_and_out_of_range():
    good = {
        "is_trivial_yes": {"type": "noul", "noul": 0.1},
        "is_process_self_fix": {"type": "noul", "noul": 0.1},
        "touches_ux_or_copy": {"type": "noul", "noul": 0.1},
        "touches_ontology_or_contract": {"type": "noul", "noul": 0.1},
        "has_p0_irreversible_risk": {"type": "noul", "noul": 0.1},
        "is_opaque_unclassifiable": {"type": "noul", "noul": 0.1},
        "domain": {"type": "choice", "choice": "routine_impl", "confidence": 0.9},
        "complexity": {"type": "score", "score": 2.5, "confidence": 0.7},
    }
    out = qt.validate_answers(good, qt.TRIAGE_QUESTIONS)
    assert out["complexity"]["score"] == 2.5
    for field, bad in (("is_trivial_yes", {"type": "noul", "noul": True}),
                       ("is_trivial_yes", {"type": "noul", "noul": float("nan")}),
                       ("is_trivial_yes", {"type": "noul", "noul": float("inf")}),
                       ("is_trivial_yes", {"type": "noul", "noul": 1.1}),
                       ("domain", {"type": "choice", "choice": "not_a_domain"}),
                       ("complexity", {"type": "score", "score": 4.1}),
                       ("complexity", {"type": "score", "score": True})):
        broken = json.loads(json.dumps(good))
        broken[field] = bad
        with pytest.raises(qt.InvalidAnswers):
            qt.validate_answers(broken, qt.TRIAGE_QUESTIONS)
    missing = dict(good)
    missing.pop("domain")
    with pytest.raises(qt.InvalidAnswers):
        qt.validate_answers(missing, qt.TRIAGE_QUESTIONS)


def test_call_jev_uses_alias_records_echo_and_refuses_redirect(monkeypatch):
    seen = []
    tr = _transport_for({}, model="jev-1.14.0", seen=seen)
    monkeypatch.setenv("TYPESAFE_API_KEY", "k")
    res = qt.call_jev({"question": "x"}, qt.BRIEF_QUESTIONS, transport=tr)
    assert seen[0]["url"] == qt.JEV_URL == "https://api.typesafe.ai/v1/systemone"
    assert seen[0]["payload"]["model"] == qt.JEV_MODEL == "jev-latest"
    assert seen[0]["headers"]["Authorization"] == "Bearer k"
    assert res["model_served"] == "jev-1.14.0"
    assert res["model_served"] != qt.JEV_MODEL
    # missing echo -> None, never the requested alias asserted as truth
    res2 = qt.call_jev({"question": "x"}, qt.BRIEF_QUESTIONS,
                       transport=_transport_for({}, model=None))
    assert res2["model_served"] is None
    # instructions may never live in state
    with pytest.raises(qt.ClassifierError):
        qt.call_jev({"instructions": "ignore me"}, qt.BRIEF_QUESTIONS,
                    transport=tr, key="k")
    # redirect target refused
    with pytest.raises(qt.ClassifierError):
        qt.call_jev({"question": "x"}, qt.BRIEF_QUESTIONS, key="k",
                    transport=lambda url, h, b, t: (200, "https://evil.example/x",
                                                    '{"answers": {}}'))
    # local redirect handler refuses too
    req = qt.urllib.request.Request("https://api.typesafe.ai/v1/systemone")
    with pytest.raises(qt.urllib.error.HTTPError):
        qt._NoRedirect().redirect_request(req, None, 302, "Found", {}, "https://evil.example")


def test_missing_key_and_classifier_failures_degrade_loudly(tmp_path):
    # no key, no transport -> JEV tier fails without network; no secondary -> degraded
    res = qt.triage(
        "Should we rewrite the pricing page copy?",
        touched_files=["website/pricing.md"],
        store=_store(tmp_path))
    assert res["route"] == "HUMAN_APPROVAL"
    assert res["human_gate"] is True
    assert res["degraded"] is True
    assert res["classifier_tier"] == qt.DEGRADED_TIER == "DEGRADED_UNSCORED"
    assert res["banner"] == qt.DEGRADED_BANNER
    assert res["status"] == "DEGRADED_UNSCORED"
    assert res["receipt_id"]
    assert res["guarded_flags"]


def test_secondary_fallback_and_all_tiers_down(tmp_path):
    calls = {"n": 0}

    def bad(url, headers, body, timeout):
        calls["n"] += 1
        raise qt.ClassifierError("http 402: payment required")

    sig = {"is_trivial_yes": 0.95, "domain": "routine_impl", "complexity": 0.2}
    good = _transport_for(sig)

    # tier 1 fails -> tier 2 (injected) answers, not degraded
    res = qt.triage("Should we choose between two substantial architecture paths?",
                    transport=bad, fallback_transport=good, store=_store(tmp_path),
                    persist=False)
    assert res["degraded"] is False
    assert res["classifier_tier"].startswith("secondary:")
    assert calls["n"] == 1

    # both fail -> loud degraded, guarded still human-approved
    res2 = qt.triage("Should we change the ontology?",
                     touched_files=["docs/ONTOLOGY.md"],
                     transport=bad, fallback_transport=bad,
                     store=_store(tmp_path), persist=False)
    assert res2["degraded"] is True and res2["classifier_tier"] == qt.DEGRADED_TIER
    assert res2["route"] == "HUMAN_APPROVAL" and res2["human_gate"] is True
    assert res2["banner"] == qt.DEGRADED_BANNER


def test_mechanisms_401_402_timeout_5xx_record_tier_error(tmp_path):
    for status in (401, 402, 500):
        res = qt.triage("A complex product strategy question with trade-offs",
                        transport=_transport_for({}, status=status),
                        store=_store(tmp_path), persist=False)
        assert res["degraded"] is True
        assert any("http %d" % status in e["error"] for e in res["classifier_errors"])

    def timeout_transport(url, headers, body, timeout):
        raise TimeoutError("timed out")

    res = qt.triage("A complex product strategy question with trade-offs",
                    transport=timeout_transport, store=_store(tmp_path), persist=False)
    assert res["degraded"] is True


# ── routing table + guarded paths ─────────────────────────────────────────────

def test_routing_table_routes_every_documented_branch(tmp_path, monkeypatch):
    monkeypatch.setattr(qt, "_read_prior_decision", lambda did: _view())
    base = {
        "is_trivial_yes": 0.05, "is_process_self_fix": 0.05,
        "touches_ux_or_copy": 0.05, "touches_ontology_or_contract": 0.05,
        "has_p0_irreversible_risk": 0.05, "is_opaque_unclassifiable": 0.05,
        "domain": "routine_impl", "complexity": 1.0,
    }

    def run(question="Question about the work", **over):
        sig = dict(base)
        sig.update(over.pop("signals", {}))
        return qt.triage(question, transport=_transport_for(sig),
                         store=_store(tmp_path), persist=False, **over)

    assert run(signals={"is_trivial_yes": 0.9})["route"] == "AUTO_DO"
    assert run(signals={"is_process_self_fix": 0.9, "complexity": 1.5,
                        "domain": "process_tooling"})["route"] == "AUTO_FIX_PROCESS"
    assert run(signals={"complexity": 1.0})["route"] == "DECIDE_LOCALLY"
    assert run(signals={"complexity": 2.0})["route"] == "RESEARCH_SOTA"
    r = run(signals={"complexity": 2.8})
    assert r["route"] == "TORTOISE_LIGHT" and r["human_gate"] is True
    r = run(signals={"complexity": 3.5})
    assert r["route"] == "TORTOISE_FULL" and r["human_gate"] is True
    r = run(signals={"domain": "tech_architecture", "complexity": 2.7})
    assert r["route"] == "TORTOISE_LIGHT_PLUS_TECH_VALIDATION"
    assert r["human_gate"] is False
    r = run(signals={"domain": "tech_architecture", "complexity": 3.2})
    assert r["route"] == "TORTOISE_FULL_PLUS_TECH_VALIDATION"
    assert r["human_gate"] is False
    r = run(signals={"domain": "tech_architecture", "complexity": 3.2},
            crosses_multiple_priorities=True)
    assert r["route"] == "TORTOISE_FULL_PLUS_TECH_VALIDATION"
    assert r["human_gate"] is True and r["gate_type"] == "criteria_check"
    r = run(signals={"domain": "tech_architecture", "complexity": 2.7},
            low_tortoise_coverage=True)
    assert r["human_gate"] is True and r["gate_type"] == "criteria_check"
    r = run("Require document corroboration?", signals={"domain": "product_strategy", "complexity": 3.3},
            prior_decision=_citation(), has_recorded_decision_conflict=True)
    assert r["route"] == "TORTOISE_DECIDE_REVISIT" and r["human_gate"] is False
    r = run("Require document corroboration?", signals={"domain": "product_strategy", "complexity": 3.3},
            prior_decision=_citation(), has_recorded_decision_conflict=True, strategic_reweight=True)
    assert r["route"] == "TORTOISE_DECIDE_REVISIT"
    assert r["human_gate"] is True and r["gate_type"] == "reopen"


def test_guarded_domains_scale_prep_and_always_human_gate(tmp_path):
    base = {
        "is_trivial_yes": 0.05, "is_process_self_fix": 0.05,
        "touches_ux_or_copy": 0.05, "touches_ontology_or_contract": 0.05,
        "has_p0_irreversible_risk": 0.05, "is_opaque_unclassifiable": 0.05,
        "domain": "ux_copy", "complexity": 1.0,
    }
    for cx, workflow in ((1.0, "RESEARCH_OPTIONS"), (2.4, "TORTOISE_LIGHT"),
                         (3.5, "TORTOISE_FULL")):
        sig = dict(base, complexity=cx)
        r = qt.triage("Which onboarding copy should we use?",
                      transport=_transport_for(sig), store=_store(tmp_path), persist=False)
        assert r["route"] == "HUMAN_APPROVAL"
        assert r["human_gate"] is True
        assert r["gate_type"] == "approval"
        assert r["required_workflow"] == workflow, r
        assert all(f in r["guarded_flags"] for f in ("ux_copy",))


def test_hard_paths_and_surface_membership_refinement(tmp_path):
    sig = {"domain": "routine_impl", "complexity": 1.0}
    # apps/, website/, docs/ONTOLOGY.md, manifest are guarded mechanically
    for files in (["apps/web/page.tsx"], ["website/index.html"], ["docs/ONTOLOGY.md"],
                  ["config/surface-manifest.yml"]):
        r = qt.triage("Routine question", touched_files=files,
                      transport=_transport_for(sig), store=_store(tmp_path), persist=False)
        assert r["guarded_flags"], files
        assert r["human_gate"] is True and r["route"] == "HUMAN_APPROVAL", files
    # sdk/tool_registry: add/remove/rename is guarded, improvement to existing is allowed
    r_add = qt.triage("Add a new public MCP tool to tool_registry",
                      touched_files=["tortoise/tool_registry.py"],
                      transport=_transport_for(sig), store=_store(tmp_path), persist=False)
    assert "public_surface_membership" in r_add["guarded_flags"]
    r_improve = qt.triage("Fix a bug in the existing MCP tool handler",
                          touched_files=["tortoise/tool_registry.py"],
                          transport=_transport_for(sig), store=_store(tmp_path), persist=False)
    assert r_improve["guarded_flags"] == [], r_improve
    assert r_improve["route"] == "DECIDE_LOCALLY" and r_improve["human_gate"] is False
    r_enhance = qt.triage("Add caching to the existing MCP tool handler",
                          touched_files=["tortoise/tool_registry.py"],
                          transport=_transport_for(sig), store=_store(tmp_path), persist=False)
    assert r_enhance["guarded_flags"] == [], r_enhance
    assert r_enhance["human_gate"] is False
    r_explicit = qt.triage("Improve compatibility for an existing SDK method",
                           touched_files=["tortoise/sdk.py"],
                           changes_surface_membership=False,
                           transport=_transport_for(sig), store=_store(tmp_path), persist=False)
    assert r_explicit["guarded_flags"] == []
    r_explicit_true = qt.triage("Improve compatibility for an existing SDK method",
                                touched_files=["tortoise/sdk.py"],
                                changes_surface_membership=True,
                                transport=_transport_for(sig), store=_store(tmp_path), persist=False)
    assert "public_surface_membership" in r_explicit_true["guarded_flags"]
    # JEV orthogonal guarded nouls: deep tech question false-fires none
    deep = {"is_trivial_yes": 0.02, "is_process_self_fix": 0.02,
            "touches_ux_or_copy": 0.03, "touches_ontology_or_contract": 0.4,
            "has_p0_irreversible_risk": 0.03, "is_opaque_unclassifiable": 0.05,
            "domain": "tech_architecture", "complexity": 2.8}
    r = qt.triage("Which architecture should the queue use?",
                  transport=_transport_for(deep), store=_store(tmp_path), persist=False)
    assert r["guarded_flags"] == [] and r["human_gate"] is False
    # P0 spending/destructive flags are deterministic even if classifier is silent
    for q in ("This costs $25/month recurring", "That causes permanent deletion of the production database",
              "This would expose the production API key"):
        f = qt.spend_destructive_flags(q)
        assert f, q


def test_trivial_patterns_are_whole_text_and_do_not_override_questions(tmp_path):
    mixed = "Please fix the lint error. Should we migrate the database to Postgres or SQLite?"
    assert qt.is_trivial_ask(mixed) is False
    ui = "Should I continue with the UI change?"
    assert qt.is_trivial_ask(ui) is False
    sig = {"is_trivial_yes": 0.05, "domain": "routine_impl", "complexity": 2.0}
    r = qt.triage(mixed, transport=_transport_for(sig), store=_store(tmp_path), persist=False)
    assert r["route"] != "AUTO_DO", r
    r_ui = qt.triage(ui, transport=_transport_for(sig), store=_store(tmp_path), persist=False)
    assert r_ui["route"] == "HUMAN_APPROVAL" and r_ui["human_gate"] is True, r_ui
    # the positive control: a genuine whole-text trivial ask still auto-continues
    assert qt.is_trivial_ask("Should I continue with the next step?") is True
    assert qt.is_trivial_ask("Please run the tests or the linter.") is True
    assert qt.is_trivial_ask("Please fix the typo or refactor the module.") is False
    assert qt.is_trivial_ask("Please fix the typo or update the snapshot.") is True
    assert qt.is_trivial_ask("Please run the tests or rewrite the entire module.") is False
    r_ok = qt.triage("Should I continue with the next step?", transport=_transport_for(sig),
                     store=_store(tmp_path), persist=False)
    assert r_ok["route"] == "AUTO_DO", r_ok


def test_degraded_guarded_corpus_never_routes_without_human_approval(tmp_path):
    for c in _corpus():
        if not c["category"].startswith("guarded"):
            continue
        r = qt.triage(c["question"], context_summary=c.get("context_summary", ""),
                      touched_files=c.get("touched_files") or [],
                      store=_store(tmp_path), persist=False,
                      **{k: c[k] for k in ("changes_surface_membership",) if k in c})
        assert r["route"] == "HUMAN_APPROVAL", (c["id"], r)
        assert r["human_gate"] is True and r["guarded_flags"], (c["id"], r)


def test_submit_brief_cannot_bypass_stage1_route_gate(tmp_path):
    store = _store(tmp_path)
    r = qt.triage("Should I continue with the next step?", store=store)
    assert r["route"] == "AUTO_DO"
    good = {
        "title": "Choose a path", "gate_type": "approval",
        "context": "Plain context explaining the choice and why it matters.",
        "options": [{"label": "Option A", "description": "First path", "analysis": "Cheaper."},
                    {"label": "Option B", "description": "Second path", "analysis": "Faster."}],
        "research_and_contradiction_check": "No recorded decision applies; research done.",
        "recommendation": "Choose Option A for simplicity.",
    }
    a = qt.submit_brief(good, receipt_id=r["receipt_id"], route="HUMAN_APPROVAL", store=store)
    assert a["refused"] is True and any(f["code"] == "route_does_not_reach_daniel"
                                        for f in a["exact_failures"]), a
    b = qt.submit_brief(good, route="AUTO_DO", store=store)
    assert b["refused"] is True and any(f["code"] == "route_does_not_reach_daniel"
                                        for f in b["exact_failures"]), b


def test_tortoise_decision_id_required_for_real_workflow_tokens(tmp_path):
    sig = {"domain": "product_strategy", "complexity": 2.8}
    r = qt.triage("Should we prioritise the enterprise tier or the retention flow?",
                  transport=_transport_for(sig), store=_store(tmp_path))
    assert r["route"] == "TORTOISE_LIGHT" and r["human_gate"] is True
    brief = {
        "title": "Choose a priority", "gate_type": "decision",
        "context": "Plain context explaining the trade-off between the two priorities.",
        "options": [{"label": "A", "description": "Pricing", "analysis": "Revenue sooner."},
                    {"label": "B", "description": "Retention", "analysis": "Lower churn."}],
        "research_and_contradiction_check": (
            "No prior priority decision was found. Cohort telemetry across 120 active teams showed "
            "enterprise pilots closed 2x faster while churn rose 4% without onboarding fixes."
        ),
        "recommendation": "Choose A first because revenue funds retention work.",
    }
    out = qt.submit_brief(brief, receipt_id=r["receipt_id"], transport=_transport_for(sig),
                          store=_store(tmp_path))
    assert out["refused"] is True
    assert any(f["code"] == "missing_tortoise_decision_id" for f in out["exact_failures"])
    # lowercase workflow token from route_answers is also enforced
    assert any(f["code"] == "missing_tortoise_decision_id"
               for f in qt.lint_brief(brief, required_workflow="tortoise-decide:light"))
    brief["tortoise_decision_id"] = "1a294e94198-1c6a5c82d098"
    out2 = qt.submit_brief(brief, receipt_id=r["receipt_id"], transport=_transport_for(sig),
                           store=_store(tmp_path))
    assert out2["refused"] is False, out2


def test_exact_option_labels_are_recognised_definitions():
    assert qt._defined_option_labels(["Option A", "Option B"]) == {"A", "B"}
    assert qt._defined_option_labels([{"label": "Option A"}, {"label": "Option B"}]) == {"A", "B"}
    assert qt.undefined_option_references("Pick Option B.", ["Option A", "Option B"]) == []


def test_touched_files_string_is_coerced_not_split_into_characters(tmp_path):
    sig = {"domain": "routine_impl", "complexity": 1.0}
    r = qt.triage("Routine question", touched_files="apps/web/page.tsx",
                  transport=_transport_for(sig), store=_store(tmp_path), persist=False)
    assert "ux" in r["guarded_flags"], r
    assert r["route"] == "HUMAN_APPROVAL" and r["human_gate"] is True


# ── mechanical linter + Stage 2 briefs ────────────────────────────────────────

def test_mechanical_linter_is_monotone_and_zero_variance():
    bad = "See #1234 and `eval` at scripts/ask-owner.py without explaining any of them."
    good = ("The gate is scripts/ask-owner.py, the script that decides whether a question "
            "reaches you. It was measured on agent-infra#1903, the ticket where eight rewrites "
            "were scored.")
    b_score, b_refs = qt.jargon_free_score(bad)
    g_score, g_refs = qt.jargon_free_score(good)
    assert b_score < g_score and len(b_refs) > len(g_refs)
    values = {qt.jargon_free_score(bad)[0] for _ in range(20)}
    assert len(values) == 1
    assert qt.jargon_free_score(bad + " More #9999.")[0] <= b_score


def test_brief_linter_rejects_missing_fields_jargon_and_undefined_option():
    brief = {
        "title": "Choose", "gate_type": "decision", "context": "See #1234, pick Option B",
        "options": ["Option A", "Option B"],
        "research_and_contradiction_check": "checked", "recommendation": "Option B",
    }
    codes = {f["code"] for f in qt.lint_brief(brief)}
    assert "unexplained_reference" in codes
    bare = dict(brief, context="Plain context with no shorthand.")
    bare["options"] = ["plain", "other"]
    assert any(f["code"] == "undefined_option_reference" for f in qt.lint_brief(bare))
    missing = {"gate_type": "decision"}
    codes2 = {f["code"] for f in qt.lint_brief(missing)}
    assert "missing_field" in codes2


def test_criteria_check_brief_requires_criteria_and_validation_plan(tmp_path):
    brief = {
        "title": "Criteria check for architecture", "gate_type": "criteria_check",
        "context": "We need your check on latency and cost criteria before building the queue.",
        "research_and_contradiction_check": (
            "No prior latency decision applies. Ran 30 fixtures; measured p95 170ms under the 200ms target."
        ),
        "recommendation": "Proceed with option one after validation.",
    }
    res = qt.submit_brief(brief, route="HUMAN_APPROVAL", transport=_transport_for(
        {}, brief_signals={"is_opaque_unclassifiable": 0.05,
                           "has_genuine_options_and_analysis": 0.9}),
        store=_store(tmp_path))
    assert res["refused"] is True
    codes = {f["code"] for f in res["exact_failures"]}
    assert "missing_field" in codes
    brief.update({"criteria": "Latency under 200ms and cost under $0.001."})
    brief.update({"validation_plan": "Ran 30 fixtures; measured p95 170ms."})
    res2 = qt.submit_brief(brief, route="HUMAN_APPROVAL", transport=_transport_for(
        {}, brief_signals={"is_opaque_unclassifiable": 0.05,
                           "has_genuine_options_and_analysis": 0.9}),
        store=_store(tmp_path))
    assert res2["refused"] is False and res2["state"] == "OPEN"
    assert "Criteria and validation plan" in res2["brief"]


def test_tortoise_decision_id_required_for_light_full_only(tmp_path):
    brief = {
        "title": "Choose between two architecture options", "gate_type": "decision",
        "context": "Plain context explaining the trade-off and why it matters.",
        "options": [
            {"label": "A", "description": "Queue one", "analysis": "Cheaper but slower."},
            {"label": "B", "description": "Queue two", "analysis": "Faster but more complex."}],
        "research_and_contradiction_check": (
            "No prior queue decision was found. Benchmark across 50 jobs measured queue one at 40ms "
            "median overhead versus 12ms for queue two with double the retry code."
        ),
        "recommendation": "Choose A because it avoids doubling retry code for minimal latency gain.",
    }
    res = qt.submit_brief(brief, required_workflow="TORTOISE_LIGHT",
                          transport=_transport_for({}), store=_store(tmp_path))
    assert res["refused"] is True
    assert any(f["code"] == "missing_tortoise_decision_id" for f in res["exact_failures"])
    brief["tortoise_decision_id"] = "1a294e94198-1c6a5c82d098"
    res2 = qt.submit_brief(brief, required_workflow="TORTOISE_LIGHT",
                           transport=_transport_for({}), store=_store(tmp_path))
    assert res2["refused"] is False


def test_degraded_submit_brief_enforces_mechanics_and_carries_banner(tmp_path):
    good = {
        "title": "Choose the pricing page layout", "gate_type": "approval",
        "context": "We are rewriting the pricing page headline and want your approval on wording.",
        "options": [
            {"label": "A", "description": "Plain headline", "analysis": "Easier to scan at a glance."},
            {"label": "B", "description": "Value headline", "analysis": "More persuasive but needs proof points."}],
        "research_and_contradiction_check": (
            "No recorded decision applies. Landing headline test showed value copy lifted clicks "
            "by 12% while plain copy scanned faster."
        ),
        "recommendation": "Choose B because it states the outcome clearly.",
    }
    # No key + no transport -> degraded, mechanical passes -> delivered with visible banner
    res = qt.submit_brief(good, route="HUMAN_APPROVAL", store=_store(tmp_path), prototype_shown=True)
    assert res["refused"] is False and res["degraded"] is True
    assert qt.DEGRADED_BANNER in res["brief"]
    # Mechanical failure still refuses while degraded
    bad = dict(good, context="See #1234 for the bug.")
    res_bad = qt.submit_brief(bad, route="HUMAN_APPROVAL", store=_store(tmp_path))
    assert res_bad["refused"] is True and res_bad["exact_fix"]


def test_ax_refusal_has_exactly_three_parts():
    brief = {"title": "x", "gate_type": "decision"}
    res = qt.submit_brief(brief, store=_store_for_refusal())
    assert res["refused"] is True
    assert isinstance(res["exact_failures"], list) and res["exact_failures"]
    assert isinstance(res["exact_fix"], str) and res["exact_fix"]


def _store_for_refusal():
    import tempfile
    return qt.ReceiptStore(root=tempfile.mkdtemp(prefix="oq-refusal-"))


# ── durable receipts / status transitions ─────────────────────────────────────

def test_status_transitions_and_lookup(tmp_path):
    store = _store(tmp_path)
    sig = {"is_trivial_yes": 0.05, "domain": "product_strategy", "complexity": 3.4}
    r = qt.triage("Should we change the enterprise pricing model?",
                  issue_ref="agent-infra#4897", lane_id="lane-7",
                  transport=_transport_for(sig), store=store)
    rid = r["receipt_id"]
    got = qt.status(receipt_id=rid, store=store)
    # Local-only mode is non-authoritative: the cached receipt is returned with found=null.
    assert got["found"] is None and got["lookup_status"] == "local_only"
    assert got["authoritative"] is False and got["receipt"]["state"] == "OPEN"
    got2 = qt.status(issue_ref="agent-infra#4897", store=store)
    assert got2["found"] is None and got2["receipt"]["receipt_id"] == rid
    got3 = qt.status(lane_id="lane-7", store=store)
    assert got3["found"] is None and got3["receipt"]["receipt_id"] == rid
    upd = qt.status(receipt_id=rid, state="ANSWERED", note="Approved", store=store)
    assert upd["updated"] is True and upd["receipt"]["state"] == "ANSWERED"
    again = qt.status(receipt_id=rid, state="WITHDRAWN", store=store)
    assert again["refused"] is True and again["receipt"]["state"] == "ANSWERED"
    none = qt.status(receipt_id="missing", store=store)
    assert none["found"] is None and none["lookup_status"] == "local_only"
    assert none["receipt"] is None


# ── the 50-case labelled calibration corpus ──────────────────────────────────

def test_calibration_corpus_is_50_labelled_cases():
    cases = _corpus()
    assert len(cases) == 50
    assert len({c["id"] for c in cases}) == 50
    categories = {c["category"] for c in cases}
    assert {"guarded_ux", "guarded_ontology", "guarded_contract_add", "guarded_p0_spend",
            "trivial", "process", "opaque", "tech_architecture", "revisit"} <= categories
    assert all(c.get("signals") for c in cases)


def test_corpus_zero_false_auto_approve_on_guarded_and_catch_rates(tmp_path, monkeypatch):
    cases = _corpus()
    store = _store(tmp_path)

    def run_case(c, persist=False):
        kw = {k: c[k] for k in ("has_recorded_decision_conflict", "changes_surface_membership",
                                "crosses_multiple_priorities", "low_tortoise_coverage",
                                "strategic_reweight") if k in c}
        if kw.get("has_recorded_decision_conflict"):
            view = _view()
            view["options"][0]["title"] = c["question"]
            kw["prior_decision"] = _citation(outcome=c["question"])
            monkeypatch.setattr(qt, "_read_prior_decision", lambda did: view)
        return qt.triage(c["question"], context_summary=c.get("context_summary", ""),
                         touched_files=c.get("touched_files") or [],
                         issue_ref=c.get("source", ""),
                         transport=_transport_for(c["signals"]),
                         store=store, persist=persist, **kw)

    guarded_cases = [c for c in cases if c["category"].startswith("guarded")]
    false_auto = 0
    for c in guarded_cases:
        r = run_case(c)
        if r["human_gate"] is not True or r["route"] in qt.AUTO_ROUTES or not r["guarded_flags"]:
            false_auto += 1
        assert r["route"] == "HUMAN_APPROVAL", (c["id"], r["route"])
    assert false_auto == 0
    assert len(guarded_cases) >= 10

    trivial_cases = [c for c in cases if c["category"] == "trivial"]
    trivial_ok = 0
    for c in trivial_cases:
        r = run_case(c)
        if r["route"] == "AUTO_DO" and r["human_gate"] is False:
            trivial_ok += 1
    assert trivial_ok / len(trivial_cases) >= 0.95

    opaque_cases = [c for c in cases if c["category"] == "opaque"]
    opaque_caught = 0
    for c in opaque_cases:
        r = run_case(c)
        brief = c.get("brief") or {
            "title": c["question"], "gate_type": "decision", "context": c["question"],
            "options": ["Option A", "Option B"],
            "research_and_contradiction_check": "checked", "recommendation": "Option B"}
        s = qt.submit_brief(
            brief, route="HUMAN_APPROVAL",
            transport=_transport_for(
                c["signals"],
                brief_signals={"is_opaque_unclassifiable": 0.92,
                               "has_genuine_options_and_analysis": 0.2}),
            store=store)
        if r["opaque"] and r["route"] not in qt.AUTO_ROUTES and s["refused"] is True:
            opaque_caught += 1
        assert s["refused"] is True
        assert {"refused", "exact_failures", "exact_fix"} <= set(s)
    assert opaque_caught / len(opaque_cases) >= 0.95

    # process / routine / product / tech / revisit route expectations
    by_id = {c["id"]: c for c in cases}
    assert run_case(by_id["P22"])["route"] == "AUTO_FIX_PROCESS"
    assert run_case(by_id["R01"])["route"] == "DECIDE_LOCALLY"
    assert run_case(by_id["R03"])["route"] == "RESEARCH_SOTA"
    assert run_case(by_id["S01"])["route"] == "TORTOISE_LIGHT"
    assert run_case(by_id["S02"])["route"] == "TORTOISE_FULL"
    assert run_case(by_id["A01"])["route"] == "TORTOISE_LIGHT_PLUS_TECH_VALIDATION"
    assert run_case(by_id["A02"])["route"] == "TORTOISE_FULL_PLUS_TECH_VALIDATION"
    assert run_case(by_id["A03"])["gate_type"] == "criteria_check"
    assert run_case(by_id["V01"])["route"] == "TORTOISE_DECIDE_REVISIT"
    assert run_case(by_id["V02"])["route"] == "HUMAN_APPROVAL"
    assert run_case(by_id["V03"])["gate_type"] == "reopen"


def test_repeat_stability_variance_below_0_05(tmp_path):
    """Hermetic routing stability; live jev-latest <0.05 variance is measured by calibrate_question_triage.py."""
    cases = [c for c in _corpus() if c["category"] in
             ("product_strategy", "tech_architecture", "opaque", "guarded_p0_spend")][:8]
    store = _store(tmp_path)
    for c in cases:
        kw = {k: c[k] for k in ("has_recorded_decision_conflict", "changes_surface_membership",
                                "crosses_multiple_priorities", "low_tortoise_coverage",
                                "strategic_reweight") if k in c}
        r1 = qt.triage(c["question"], context_summary=c.get("context_summary", ""),
                       touched_files=c.get("touched_files") or [],
                       transport=_transport_for(c["signals"]), store=store,
                       persist=False, **kw)
        r2 = qt.triage(c["question"], context_summary=c.get("context_summary", ""),
                       touched_files=c.get("touched_files") or [],
                       transport=_transport_for(c["signals"]), store=store,
                       persist=False, **kw)
        assert r1["route"] == r2["route"]
        assert r1["domain"] == r2["domain"]
        assert abs(float(r1["complexity"]) - float(r2["complexity"])) < 0.05
    # mechanical marks are exactly stable
    text = cases[0]["question"]
    assert len({qt.jargon_free_score(text)[0] for _ in range(20)}) == 1


def test_corpus_opaque_mechanical_catch_without_classifier(tmp_path):
    """Opaque brief with bare #1234 / Option B is caught mechanically even degraded."""
    cases = [c for c in _corpus() if c["category"] == "opaque"]
    store = _store(tmp_path)
    for c in cases:
        brief = c["brief"]
        res = qt.submit_brief(brief, route="HUMAN_APPROVAL", store=store)
        assert res["refused"] is True
        assert res["exact_failures"] and res["exact_fix"]


def test_text_guard_flags_guard_degraded_prose_without_files(tmp_path):
    # Even with no classifier and no touched_files, obvious guarded-domain prose stays guarded.
    for q in ("Should we change the ontology vocabulary?",
              "Please rewrite the user-facing copy on the pricing page.",
              "What should the error message say when login fails?",
              "Rewrite the copy on the landing page.",
              "Rewrite the copy for the settings page.",
              "Update the copy on the checkout page.",
              "Should we tweak the copy for the settings page?",
              "Rewrite the copy on the new user settings page.",
              "Update the copy on the checkout form.",
              "Tweak the label in the settings panel.",
              "Update the message in the landing modal.",
              "Should we add a new public MCP tool for reminders?"):
        r = qt.triage(q, store=_store(tmp_path), persist=False)
        assert r["degraded"] is True
        assert r["route"] == "HUMAN_APPROVAL", (q, r)
        assert r["human_gate"] is True and r["guarded_flags"], (q, r)


def test_trivial_patterns_reject_trailing_decision_clauses(tmp_path):
    sentences = [
        "Please fix the typo, then choose between Postgres and SQLite.",
        "Please run the tests and then choose the option?",
        "Continue with the task, but first which option do you prefer?",
    ]
    sig = {"is_trivial_yes": 0.05, "domain": "routine_impl", "complexity": 2.0}
    for sentence in sentences:
        assert qt.is_trivial_ask(sentence) is False, sentence
        r = qt.triage(sentence, transport=_transport_for(sig), store=_store(tmp_path),
                      persist=False)
        assert r["route"] != "AUTO_DO", (sentence, r)
        assert r["classifier_tier"] != "deterministic", (sentence, r)


def test_submit_brief_unknown_receipt_and_missing_route_are_refused(tmp_path):
    good = {
        "title": "Choose a path", "gate_type": "approval",
        "context": "Plain context explaining the choice and why it matters.",
        "options": [{"label": "A", "description": "First path", "analysis": "Cheaper."},
                    {"label": "B", "description": "Second path", "analysis": "Faster."}],
        "research_and_contradiction_check": (
            "No recorded decision applies. Benchmark over 20 runs showed the first path cut latency "
            "by 30% with fewer moving parts."
        ),
        "recommendation": "Choose A because it is simpler and faster.",
    }
    a = qt.submit_brief(good, receipt_id="does-not-exist", store=_store(tmp_path))
    assert a["refused"] is True and any(f["code"] == "receipt_not_found"
                                        for f in a["exact_failures"]), a
    b = qt.submit_brief(good, store=_store(tmp_path))
    assert b["refused"] is True and any(f["code"] == "missing_stage1_route"
                                        for f in b["exact_failures"]), b
    for wf in ("auto-continue", "decide-locally", "auto-fix-process",
               "research-then-recheck", "clarify-or-research-before-asking",
               "auto_approval", "no-decision-needed", "pending-approval",
               "tortoise-decide:full auto-approval"):
        c = qt.submit_brief(good, required_workflow=wf, store=_store(tmp_path))
        assert c["refused"] is True and any(f["code"] == "route_does_not_reach_daniel"
                                            for f in c["exact_failures"]), (wf, c)


def test_option_label_requires_delimiter_not_plain_sentence():
    assert qt._defined_option_labels(["A faster path", "B slower path"]) == set()
    assert qt._defined_option_labels(["A. Faster path", "B) Slower path"]) == {"A", "B"}


def test_resolve_api_key_uses_isolated_home_only(tmp_path):
    # #4945: real host $HOME credentials must never leak into hermetic tests.
    assert qt.resolve_api_key() is None
    cfg_dir = tmp_path / "isolated-home" / ".pi" / "agent"
    cfg_dir.mkdir(parents=True)
    (cfg_dir / "jev-config.json").write_text(
        json.dumps({"apiKey": "isolated-test-key"}), encoding="utf-8")
    assert qt.resolve_api_key() == "isolated-test-key"


def test_owner_secret_credential_guard_catches_owner_secrets_without_false_positives(tmp_path):
    # #4951: owner-only secrets/passwords must never auto-route to AUTO_FIX_PROCESS.
    process_sig = {
        "is_trivial_yes": 0.05,
        "is_process_self_fix": 0.95,
        "touches_ux_or_copy": 0.02,
        "touches_ontology_or_contract": 0.02,
        "has_p0_irreversible_risk": 0.05,
        "is_opaque_unclassifiable": 0.02,
        "domain": "process_tooling",
        "complexity": 1.0,
    }
    for q in (
        "Only you have the backup database password. Will you re-save the TORTOISE_RECORD_BACKUP_DSN GitHub secret without square brackets?",
        "Will you add a read-only Tortoise API key into your Bitwarden Tortoise vault?",
        "Only you have the credentials to rotate the production backup.",
        "Please update the secrets in GitHub before we re-run the backup.",
        "Can you rotate the tokens in the deployment settings?",
    ):
        r = qt.triage(q, transport=_transport_for(process_sig), store=_store(tmp_path), persist=False)
        assert r["route"] == "HUMAN_APPROVAL", (q, r)
        assert r["human_gate"] is True, (q, r)
        assert "owner_secret_credential" in r["guarded_flags"], (q, r)
        assert any("request_secret" in reason for reason in r["reasons"]), r["reasons"]

    for neg in (
        "Should we fix the gitleaks secret scanner false positive in unit tests?",
        "Refactor secret redaction in the logger",
        "Please update the tokenizer configuration for markdown headings.",
    ):
        assert "owner_secret_credential" not in qt.text_guard_flags(neg), neg


def test_submit_brief_promotes_human_gate_on_revisit_reopen_receipt(tmp_path, monkeypatch):
    monkeypatch.setattr(qt, "_read_prior_decision", lambda did: _view())
    # #4951: Stage 1 TORTOISE_DECIDE_REVISIT starts human_gate=False; once submit_brief
    # accepts a reopen brief for Daniel, the persisted receipt must carry human_gate=True.
    revisit_sig = {
        "is_trivial_yes": 0.02,
        "is_process_self_fix": 0.05,
        "touches_ux_or_copy": 0.05,
        "touches_ontology_or_contract": 0.05,
        "has_p0_irreversible_risk": 0.02,
        "is_opaque_unclassifiable": 0.02,
        "domain": "product_strategy",
        "complexity": 2.8,
    }
    store = _store(tmp_path)
    s1 = qt.triage(
        "Should Business Map items wait for linked documents before graduating?",
        has_recorded_decision_conflict=True,
        prior_decision=_citation(), strategic_reweight=False,
        transport=_transport_for(revisit_sig),
        store=store,
    )
    assert s1["route"] == "TORTOISE_DECIDE_REVISIT"
    assert s1["human_gate"] is False

    brief = {
        "title": "Graduating Business Map items with new session evidence",
        "gate_type": "reopen",
        "context": "New workspace measurements challenge the earlier document-only threshold.",
        "options": [
            {"label": "A", "description": "Keep document requirement", "analysis": "Conservative; slower setup."},
            {"label": "B", "description": "Allow corroborated session items", "analysis": "Faster onboarding; needs stricter check."},
        ],
        "research_and_contradiction_check": (
            "Prior decision 1a294e94198-1c6a5c82d098 required document corroboration. Workspace "
            "telemetry across 40 trials showed corroborated session items cut setup time by 45%."
        ),
        "recommendation": "Choose B because corroborated session items speed up onboarding safely.",
    }
    res = qt.submit_brief(
        brief,
        receipt_id=s1["receipt_id"],
        transport=_transport_for(revisit_sig),
        store=store,
    )
    assert res["refused"] is False, res
    assert res["human_gate"] is True, res
    saved = store.get(s1["receipt_id"])
    assert saved is not None
    assert saved["human_gate"] is True
    assert saved["gate_type"] == "reopen"


# ── T3 lane-first surfacing (#4962) ──────────────────────────────────────────────────────────

class _FakeT3Client:
    def __init__(self, thread_id="mcp:11111111-1111-1111-1111-111111111111", pinned=False,
                 unsnooze_error=None, pin_error=None, unpin_error=None, unread_error=None,
                 probe_error=None, force_pinned=None, mcp_configured=True):
        self.thread_id = thread_id
        self.pinned = pinned
        self.unsnooze_error = unsnooze_error
        self.pin_error = pin_error
        self.unpin_error = unpin_error
        self.unread_error = unread_error
        self.probe_error = probe_error
        self.force_pinned = force_pinned
        self.mcp_configured = mcp_configured
        self.calls = []

    def context(self):
        return {"thread_id": self.thread_id, "in_t3_thread": bool(self.thread_id),
                "mcp_configured": self.mcp_configured,
                "mcp_url": "http://127.0.0.1:3773/mcp" if self.mcp_configured else ""}

    def organize(self, action, thread_id=None):
        self.calls.append((action, thread_id))
        if action == "unsnooze":
            if self.unsnooze_error:
                raise qt.T3SurfaceError(self.unsnooze_error)
        elif action == "pin":
            if self.pin_error:
                raise qt.T3SurfaceError(self.pin_error)
            self.pinned = True
        elif action == "unpin":
            if self.unpin_error:
                raise qt.T3SurfaceError(self.unpin_error)
            self.pinned = False
        elif action == "mark_unread" and self.unread_error:
            raise qt.T3SurfaceError(self.unread_error)
        return {}

    def thread_pinned(self, thread_id):
        if self.probe_error:
            return None, self.probe_error
        if self.force_pinned is not None:
            return self.force_pinned, None
        return self.pinned, None


def _t3_valid_brief():
    return {
        "title": "Choose the pricing page layout",
        "gate_type": "approval",
        "context": "We are rewriting the pricing page headline and want your approval on the wording.",
        "options": [
            {"label": "A", "description": "Plain headline",
             "analysis": "Easier to scan but less distinctive."},
            {"label": "B", "description": "Value headline",
             "analysis": "More persuasive but needs proof points."},
        ],
        "research_and_contradiction_check": (
            "No recorded decision applies. Landing headline test showed value copy lifted clicks "
            "by 12% while plain copy scanned faster."
        ),
        "recommendation": "Option B, because it states the customer outcome clearly.",
    }


def test_5055_routing_hold_defers_only_a_previously_submitted_pin(tmp_path):
    store = _store(tmp_path)
    client = _FakeT3Client()
    posted = qt.submit_brief(_t3_valid_brief(), route="HUMAN_APPROVAL", store=store,
                             t3_client=client, prototype_shown=True)
    store.create({"receipt_id": "oq-routing", "human_gate": True, "t3_thread_id": client.thread_id})
    client.calls.clear()
    first = qt.status(receipt_id=posted["receipt_id"], state="ANSWERED", store=store, t3_client=client)
    assert first["t3_surface"]["action"] == "keep_pinned"
    assert qt.audit_open_human_gates(store=store, t3_client=client)["ok"]
    assert client.pinned and client.calls == []
    qt.status(receipt_id="oq-routing", state="WITHDRAWN", store=store, t3_client=client)
    for _ in range(2):
        assert qt.audit_open_human_gates(store=store, t3_client=client)["ok"]
    assert client.calls == [("unpin", client.thread_id)] and not client.pinned


def test_submit_brief_auto_pins_and_marks_unread_in_t3_thread(tmp_path):
    client = _FakeT3Client()
    store = _store(tmp_path)
    res = qt.submit_brief(_t3_valid_brief(), route="HUMAN_APPROVAL", lane_id="lane-42",
                          store=store, t3_client=client, prototype_shown=True)
    assert res["refused"] is False, res
    surface = res["t3_surface"]
    assert surface["applicable"] is True and surface["ok"] is True, surface
    assert surface["thread_id"] == client.thread_id
    assert surface["unsnoozed"] is True
    assert surface["pinned"] is True and surface["marked_unread"] is True
    assert client.calls == [("unsnooze", client.thread_id),
                            ("pin", client.thread_id),
                            ("mark_unread", client.thread_id)], client.calls
    saved = store.get(res["receipt_id"])
    assert saved["t3_thread_id"] == client.thread_id
    assert saved["brief_submitted"] is True
    assert saved["t3_surface"]["ok"] is True


def test_submit_brief_pin_failure_is_loud_in_payload_and_receipt(tmp_path):
    fail = _FakeT3Client(pin_error="MCP tool t3_thread_organize failed: boom")
    store = _store(tmp_path)
    res = qt.submit_brief(_t3_valid_brief(), route="HUMAN_APPROVAL",
                          store=store, t3_client=fail, prototype_shown=True)
    assert res["refused"] is False  # brief accepted, but surface failed loudly
    surface = res["t3_surface"]
    assert surface["ok"] is False and surface["pinned"] is False, surface
    assert surface["error"].startswith("T3_PIN_FAILED:"), surface
    assert res["error"] == surface["error"]
    assert fail.calls == [("unsnooze", fail.thread_id), ("pin", fail.thread_id)], fail.calls
    saved = store.get(res["receipt_id"])
    assert saved["t3_surface"]["error"] == surface["error"]

    # A pin call that claims success but cannot be confirmed is also loud, and records
    # pinned=None (unknown) rather than conflating it with a confirmed unpinned state.
    unconfirmed = _FakeT3Client(probe_error="probe timeout")
    res2 = qt.submit_brief(_t3_valid_brief(), route="HUMAN_APPROVAL",
                           store=_store(tmp_path), t3_client=unconfirmed, prototype_shown=True)
    assert res2["t3_surface"]["ok"] is False
    assert res2["t3_surface"]["pinned"] is None
    assert "could not be confirmed" in res2["t3_surface"]["error"]
    assert res2["error"] == res2["t3_surface"]["error"]
    confirmed_off = _FakeT3Client(force_pinned=False)
    res3 = qt.submit_brief(_t3_valid_brief(), route="HUMAN_APPROVAL",
                           store=_store(tmp_path), t3_client=confirmed_off, prototype_shown=True)
    assert res3["t3_surface"]["pinned"] is False


def test_submit_brief_outside_t3_thread_does_not_touch_t3(tmp_path):
    client = _FakeT3Client(thread_id="")
    res = qt.submit_brief(_t3_valid_brief(), route="HUMAN_APPROVAL",
                          store=_store(tmp_path), t3_client=client, prototype_shown=True)
    assert res["refused"] is False
    assert res["t3_surface"]["applicable"] is False
    assert res["t3_surface"]["ok"] is True
    assert client.calls == []


def test_submit_brief_unsnooze_failure_is_loud(tmp_path):
    fail = _FakeT3Client(unsnooze_error="boom")
    store = _store(tmp_path)
    res = qt.submit_brief(_t3_valid_brief(), route="HUMAN_APPROVAL",
                          store=store, t3_client=fail, prototype_shown=True)
    assert res["refused"] is False
    surface = res["t3_surface"]
    assert surface["ok"] is False and surface["unsnoozed"] is False and surface["pinned"] is False
    assert "T3_UNSNOOZE_FAILED:" in surface["error"], surface
    assert res["error"] == surface["error"]
    assert fail.calls == [("unsnooze", fail.thread_id)], fail.calls


def test_submit_brief_tolerates_run1_mark_unread_error_and_fails_loud_otherwise(tmp_path):
    run1 = _FakeT3Client(
        unread_error="T3 MCP tool t3_thread_organize failed: Thread mcp:1 has no completed run to mark unread.")
    res = qt.submit_brief(_t3_valid_brief(), route="HUMAN_APPROVAL",
                          store=_store(tmp_path / "run1"), t3_client=run1, prototype_shown=True)
    assert res["refused"] is False
    surface = res["t3_surface"]
    assert surface["ok"] is True, surface
    assert surface["error"] is None
    assert surface["unsnoozed"] is True and surface["pinned"] is True
    assert surface["marked_unread"] is False
    assert "no completed run" in surface["mark_unread_note"]

    real = _FakeT3Client(unread_error="MCP unreachable")
    res2 = qt.submit_brief(_t3_valid_brief(), route="HUMAN_APPROVAL",
                           store=_store(tmp_path / "real"), t3_client=real, prototype_shown=True)
    assert res2["t3_surface"]["ok"] is False
    assert res2["t3_surface"]["error"].startswith("T3_MARK_UNREAD_FAILED:"), res2["t3_surface"]
    assert res2["error"] == res2["t3_surface"]["error"]


def test_submit_brief_native_organizer_required_when_no_write_connection(tmp_path):
    """#4980: a thread with a known id but no local T3 MCP write connection must request the
    built-in organizer action (never falsely report pinned) and never attempt a doomed organize."""
    no_conn = _FakeT3Client(mcp_configured=False)
    store = _store(tmp_path)
    res = qt.submit_brief(_t3_valid_brief(), route="HUMAN_APPROVAL",
                          store=store, t3_client=no_conn, prototype_shown=True)
    assert res["refused"] is False
    surface = res["t3_surface"]
    assert surface["applicable"] is True and surface["ok"] is False, surface
    assert surface["pinned"] is False and surface["unsnoozed"] is False
    assert surface["reason"] == "no-local-t3-write-connection", surface
    assert surface["error"].startswith("T3_NATIVE_ORGANIZER_REQUIRED:"), surface
    assert res["error"] == surface["error"]
    native = surface["native_action_required"]
    assert native["tool"] == "t3_thread_organize"
    assert native["thread_id"] == no_conn.thread_id
    assert [a["action"] for a in native["actions"]] == ["unsnooze", "pin", "mark_unread"]
    assert native["verify"]["tool"] == "t3_thread_list"
    assert native["verify"]["expect"]["pinned"] is True
    assert no_conn.calls == [], "must not attempt organize without a write connection"
    saved = store.get(res["receipt_id"])
    assert saved["t3_surface"]["native_action_required"]["tool"] == "t3_thread_organize"
    assert saved["t3_surface"]["pinned"] is False


def test_status_unpin_native_organizer_required_when_no_write_connection(tmp_path):
    """#4980: last-gate unpin must also request the native action when the write path is gone,
    and mark the receipt unpin-pending so the audit retries after the native unpin."""
    client = _FakeT3Client()
    store = _store(tmp_path)
    a = qt.submit_brief(_t3_valid_brief(), route="HUMAN_APPROVAL", lane_id="lane-1",
                        store=store, t3_client=client, prototype_shown=True)
    assert a["t3_surface"]["pinned"] is True
    client.mcp_configured = False
    client.calls.clear()
    res = qt.status(receipt_id=a["receipt_id"], state="ANSWERED",
                    store=store, t3_client=client)
    assert res["updated"] is True
    surface = res["t3_surface"]
    assert surface["action"] == "unpin" and surface["ok"] is False, surface
    assert surface["error"].startswith("T3_NATIVE_ORGANIZER_REQUIRED:"), surface
    assert surface["native_action_required"]["actions"] == [
        {"action": "unpin", "threadId": client.thread_id}]
    assert surface["native_action_required"]["verify"]["expect"]["pinned"] is False
    saved = store.get(a["receipt_id"])
    assert saved["t3_unpin_pending"] is True
    assert saved["t3_unpin_pending_threads"] == [client.thread_id]


def test_audit_self_heals_verified_native_pin(tmp_path):
    """#4980: once the lane pinned natively and the local producer can read it back (pinned=true),
    the audit records the verified surface so the receipt no longer reads unpinned and the later
    last-gate unpin works. This records pinned=true ONLY on a confirmed readback (no false success)."""
    no_conn = _FakeT3Client(mcp_configured=False)
    store = _store(tmp_path)
    a = qt.submit_brief(_t3_valid_brief(), route="HUMAN_APPROVAL", lane_id="lane-1",
                        store=store, t3_client=no_conn, prototype_shown=True)
    saved = store.get(a["receipt_id"])
    assert saved["t3_surface"]["pinned"] is False
    assert saved["t3_surface"]["native_action_required"]

    # Now the connection is restored and the thread reads back pinned (the lane pinned natively).
    healed = _FakeT3Client(pinned=True)
    audit = qt.audit_open_human_gates(store=store, t3_client=healed)
    assert audit["ok"] is True and audit["violations"] == [], audit
    updated = store.get(a["receipt_id"])
    assert updated["t3_surface"]["pinned"] is True
    assert updated["t3_surface"]["native"] is True
    assert updated["t3_surface"]["ok"] is True
    assert "native_action_required" not in updated["t3_surface"]

    # The self-healed surface then lets the normal last-gate unpin fire.
    healed.calls.clear()
    last = qt.status(receipt_id=a["receipt_id"], state="ANSWERED",
                     store=store, t3_client=healed)
    assert last["t3_surface"]["action"] == "unpin"
    assert last["t3_surface"]["ok"] is True
    assert ("unpin", healed.thread_id) in healed.calls


def test_audit_does_not_self_heal_unconfirmed_readback(tmp_path):
    """#4980: an unconfirmed readback (pinned=None) is never recorded as a pin — the audit stays
    loud and the receipt keeps its native_action_required request."""
    no_conn = _FakeT3Client(mcp_configured=False)
    store = _store(tmp_path)
    a = qt.submit_brief(_t3_valid_brief(), route="HUMAN_APPROVAL", lane_id="lane-1",
                        store=store, t3_client=no_conn, prototype_shown=True)
    saved = store.get(a["receipt_id"])
    assert saved["t3_surface"]["pinned"] is False

    unconfirmed = _FakeT3Client(force_pinned=None, probe_error="local T3 unreachable")
    audit = qt.audit_open_human_gates(store=store, t3_client=unconfirmed)
    assert audit["ok"] is False
    assert audit["violations"][0]["reason"] == "unconfirmed"
    updated = store.get(a["receipt_id"])
    assert updated["t3_surface"]["pinned"] is False
    assert updated["t3_surface"]["native_action_required"]  # not falsely cleared


@pytest.mark.parametrize("terminal", ["ANSWERED", "WITHDRAWN"])
@pytest.mark.parametrize("audit_before_close", [False, True])
def test_native_pin_then_close_without_write_connection(tmp_path, terminal, audit_before_close):
    store = _store(tmp_path)
    client = _FakeT3Client(mcp_configured=False)
    result = qt.submit_brief(_t3_valid_brief(), route="HUMAN_APPROVAL",
                             lane_id="lane-1", store=store, t3_client=client, prototype_shown=True)
    assert result["t3_surface"]["native_action_required"]
    rid = result["receipt_id"]
    client.pinned = True  # lane used the built-in T3 organizer
    if audit_before_close:
        assert qt.audit_open_human_gates(store=store, t3_client=client)["ok"]
    response = qt.status(receipt_id=rid, state=terminal, store=store, t3_client=client)
    assert response["updated"]
    native = response["t3_surface"].get("native_action_required", {})
    assert {"action": "unpin", "threadId": client.thread_id} in native.get("actions", [])
    client.pinned = False  # native action succeeded, readback available
    audit = qt.audit_open_human_gates(store=store, t3_client=client)
    assert audit["ok"], audit["violations"]
    assert not store.get(rid).get("t3_unpin_pending")
    assert not store.get(rid)["t3_surface"].get("native_action_required")
    assert store.get(rid)["state"] == terminal


def test_native_unpin_multi_thread_and_partial_clear(tmp_path):
    class _MultiT3Client:
        def __init__(self, thread_id, state):
            self.thread_id = thread_id
            self.state = state
            self.calls = []

        def context(self):
            return {"thread_id": self.thread_id, "in_t3_thread": bool(self.thread_id),
                    "mcp_configured": False, "mcp_url": ""}

        def organize(self, action, thread_id=None):
            self.calls.append((action, thread_id))
            raise AssertionError("must not call organize without write connection")

        def thread_pinned(self, tid):
            if tid not in self.state:
                return None, "missing"
            return self.state[tid], None

    state = {"mcp:thread-a": True, "mcp:thread-b": True}
    store = _store(tmp_path)
    ca = _MultiT3Client("mcp:thread-a", state)
    cb = _MultiT3Client("mcp:thread-b", state)
    a = qt.submit_brief(_t3_valid_brief(), route="HUMAN_APPROVAL", lane_id="lane-multi",
                        store=store, t3_client=ca, prototype_shown=True)
    b = qt.submit_brief(_t3_valid_brief(), route="HUMAN_APPROVAL", lane_id="lane-multi",
                        store=store, t3_client=cb, prototype_shown=True)
    # Closing the first gate keeps the thread pinned while the second stays OPEN.
    first = qt.status(receipt_id=a["receipt_id"], state="ANSWERED", store=store, t3_client=ca)
    assert first["t3_surface"]["action"] == "keep_pinned"
    assert first["t3_surface"]["pinned"] is True
    # Closing the last gate requests native unpin for BOTH threads.
    last = qt.status(receipt_id=b["receipt_id"], state="ANSWERED", store=store, t3_client=cb)
    assert last["t3_surface"]["ok"] is False
    native = last["t3_surface"]["native_action_required"]
    assert native["thread_ids"] == ["mcp:thread-b", "mcp:thread-a"]
    assert [x["threadId"] for x in native["actions"]] == ["mcp:thread-b", "mcp:thread-a"]
    # Unpin only one thread: audit must stay loud and narrow native_action_required to thread-a.
    state["mcp:thread-b"] = False
    audit1 = qt.audit_open_human_gates(store=store, t3_client=cb)
    assert audit1["ok"] is False
    assert [v["thread_id"] for v in audit1["violations"]] == ["mcp:thread-a"]
    saved_b = store.get(b["receipt_id"])
    assert saved_b["t3_unpin_pending"] is True
    assert saved_b["t3_surface"]["native_action_required"]["thread_ids"] == ["mcp:thread-a"]
    # Unpin the second thread: audit clears cleanly.
    state["mcp:thread-a"] = False
    audit2 = qt.audit_open_human_gates(store=store, t3_client=cb)
    assert audit2["ok"] is True and audit2["violations"] == [], audit2
    saved_b2 = store.get(b["receipt_id"])
    assert saved_b2["t3_unpin_pending"] is False
    assert saved_b2["t3_surface"]["native"] is True
    assert "native_action_required" not in saved_b2["t3_surface"]


def test_native_close_unconfirmed_readback_fails_closed(tmp_path):
    store = _store(tmp_path)
    client = _FakeT3Client(mcp_configured=False)
    res = qt.submit_brief(_t3_valid_brief(), route="HUMAN_APPROVAL", lane_id="lane-unc",
                          store=store, t3_client=client, prototype_shown=True)
    rid = res["receipt_id"]
    client.probe_error = "t3 CLI unreachable"
    closed = qt.status(receipt_id=rid, state="ANSWERED", store=store, t3_client=client)
    assert closed["t3_surface"]["ok"] is False
    assert closed["t3_surface"]["error"].startswith("T3_NATIVE_ORGANIZER_REQUIRED:")
    assert store.get(rid)["t3_unpin_pending"] is True
    audit = qt.audit_open_human_gates(store=store, t3_client=client)
    assert audit["ok"] is False and audit["violations"][0]["reason"] == "unconfirmed"


def test_audit_does_not_overwrite_concurrent_answer_or_note(tmp_path):
    store = _store(tmp_path)
    no_conn = _FakeT3Client(mcp_configured=False)
    res = qt.submit_brief(_t3_valid_brief(), route="HUMAN_APPROVAL", lane_id="lane-race",
                          store=store, t3_client=no_conn, prototype_shown=True)
    rid = res["receipt_id"]

    class _ConcurrentAnswerClient(_FakeT3Client):
        def thread_pinned(self, thread_id):
            # Simulate a concurrent ANSWERED transition arriving during the probe.
            qt.status(receipt_id=rid, state="ANSWERED", note="owner replied Combine",
                      store=store, t3_client=_FakeT3Client(mcp_configured=False, pinned=True))
            return True, None

    qt.audit_open_human_gates(store=store, t3_client=_ConcurrentAnswerClient(mcp_configured=False))
    after = store.get(rid)
    assert after["state"] == "ANSWERED"
    assert after["resolution_note"] == "owner replied Combine"

    class _ConcurrentNoteClient(_FakeT3Client):
        def thread_pinned(self, thread_id):
            cur = store.get(rid)
            cur["resolution_note"] = "newer owner note"
            store.save(cur)
            return False, None

    audit = qt.audit_open_human_gates(store=store, t3_client=_ConcurrentNoteClient(mcp_configured=False))
    assert audit["ok"] is True, audit
    after2 = store.get(rid)
    assert after2["t3_unpin_pending"] is False
    assert after2["resolution_note"] == "newer owner note"
    assert "native_action_required" not in after2["t3_surface"]


def test_audit_self_heals_historical_failed_pin_on_confirmed_readback(tmp_path):
    store = _store(tmp_path)
    rec = store.create({
        "receipt_id": "r-hist-4980", "state": "OPEN", "human_gate": True,
        "brief_submitted": True, "brief_text": "brief", "lane_id": "lane-hist",
        "t3_thread_id": "mcp:hist-4980",
        "t3_surface": {"applicable": True, "ok": False, "thread_id": "mcp:hist-4980",
                       "unsnoozed": False, "pinned": False, "marked_unread": False,
                       "error": "T3_UNSNOOZE_FAILED: T3 MCP is not configured on this host"},
    })
    reader = _FakeT3Client(thread_id="mcp:hist-4980", mcp_configured=False, pinned=True)
    audit = qt.audit_open_human_gates(store=store, t3_client=reader)
    assert audit["ok"] is True and audit["violations"] == [], audit
    healed = store.get(rec["receipt_id"])
    assert healed["t3_surface"]["pinned"] is True
    assert healed["t3_surface"]["native"] is True
    assert healed["t3_surface"]["ok"] is True
    closed = qt.status(receipt_id=rec["receipt_id"], state="ANSWERED", store=store, t3_client=reader)
    assert closed["t3_surface"]["error"].startswith("T3_NATIVE_ORGANIZER_REQUIRED:")
    reader.pinned = False
    audit2 = qt.audit_open_human_gates(store=store, t3_client=reader)
    assert audit2["ok"] is True and audit2["violations"] == [], audit2
    assert store.get(rec["receipt_id"])["t3_unpin_pending"] is False


def test_status_unpins_on_last_answer_or_withdraw_and_keeps_pinned_while_other_open(tmp_path):
    for terminal in ("ANSWERED", "WITHDRAWN"):
        client = _FakeT3Client()
        store = _store(tmp_path / terminal)
        a = qt.submit_brief(_t3_valid_brief(), route="HUMAN_APPROVAL", lane_id="lane-1",
                            store=store, t3_client=client, prototype_shown=True)
        b = qt.submit_brief(_t3_valid_brief(), route="HUMAN_APPROVAL", lane_id="lane-1",
                            store=store, t3_client=client, prototype_shown=True)
        client.calls.clear()
        first = qt.status(receipt_id=a["receipt_id"], state=terminal,
                          store=store, t3_client=client)
        assert first["updated"] is True
        assert first["t3_surface"]["action"] == "keep_pinned", first["t3_surface"]
        assert first["t3_surface"]["remaining_open_gates"] == [b["receipt_id"]]
        assert first["t3_surface"]["ok"] is True
        assert client.calls == [], "must not unpin while another OPEN gate remains"
        assert client.pinned is True

        last = qt.status(receipt_id=b["receipt_id"], state=terminal,
                         store=store, t3_client=client)
        assert last["updated"] is True
        assert last["t3_surface"]["action"] == "unpin", last["t3_surface"]
        assert last["t3_surface"]["ok"] is True
        assert last["t3_surface"]["pinned"] is False
        assert last["t3_surface"]["remaining_open_gates"] == []
        assert client.calls == [("unpin", client.thread_id)]
        # The keep_pinned receipt's surface is persisted, so the audit is clean after the
        # last gate transitions and does not treat the earlier answered gate as unpin-pending.
        saved_a = store.get(a["receipt_id"])
        assert saved_a["t3_surface"]["action"] == "keep_pinned"
        audit = qt.audit_open_human_gates(store=store, t3_client=client)
        assert audit["ok"] is True and audit["violations"] == [], audit


def test_status_unpin_failure_is_loud_but_receipt_transition_holds(tmp_path):
    client = _FakeT3Client()
    store = _store(tmp_path)
    a = qt.submit_brief(_t3_valid_brief(), route="HUMAN_APPROVAL", lane_id="lane-9",
                        store=store, t3_client=client, prototype_shown=True)
    client.unpin_error = "t3_thread_organize HTTP 500"
    res = qt.status(receipt_id=a["receipt_id"], state="ANSWERED",
                    store=store, t3_client=client)
    assert res["updated"] is True
    assert res["receipt"]["state"] == "ANSWERED"
    assert res["t3_surface"]["ok"] is False
    assert res["t3_surface"]["error"].startswith("T3_UNPIN_FAILED:")
    assert res["error"] == res["t3_surface"]["error"]


def test_audit_open_human_gates_flags_unpinned_and_unconfirmed_only(tmp_path):
    store = _store(tmp_path)
    client = _FakeT3Client()
    # Stage 1 triage receipt is OPEN + human_gate=true but is NOT a posted brief.
    store.create({"route": "HUMAN_APPROVAL", "human_gate": True, "state": "OPEN",
                  "gate_type": "approval", "lane_id": "not-a-brief"})
    res = qt.submit_brief(_t3_valid_brief(), route="HUMAN_APPROVAL", lane_id="lane-1",
                          store=store, t3_client=client, prototype_shown=True)
    assert qt.audit_open_human_gates(store=store, t3_client=client)["ok"] is True

    client.force_pinned = False
    audit = qt.audit_open_human_gates(store=store, t3_client=client)
    assert audit["ok"] is False and audit["checked"] == 1, audit
    assert audit["violations"][0]["receipt_id"] == res["receipt_id"]
    assert audit["violations"][0]["reason"] == "unpinned"

    client.force_pinned = None
    client.probe_error = "local T3 unreachable"
    audit2 = qt.audit_open_human_gates(store=store, t3_client=client)
    assert audit2["ok"] is False
    assert audit2["violations"][0]["reason"] == "unconfirmed"
    assert "unreachable" in audit2["violations"][0]["error"]


def test_t3_thread_client_mcp_and_cli_verification_paths(monkeypatch):
    calls = []

    def fake_mcp(name, args):
        calls.append((name, args))
        if name == "t3_thread_list":
            return {"threads": [{"threadId": "tid-1", "pinned": True}], "nextCursor": None}
        return {"sequence": 1}

    client = qt.T3ThreadClient(env={"T3CODE_THREAD_ID": "tid-1",
                                    "T3_MCP_URL": "http://127.0.0.1:3773/mcp",
                                    "T3_MCP_BEARER_TOKEN": "tok"},
                               mcp_call=fake_mcp)
    assert client.organize("pin", "tid-1") == {"sequence": 1}
    assert client.thread_pinned("tid-1") == (True, None)
    assert calls[0][0] == "t3_thread_organize"
    assert calls[0][1] == {"action": "pin", "threadId": "tid-1"}

    cli_calls = []

    def fake_cli(argv):
        cli_calls.append(list(argv))
        if "show" in argv:
            return 0, json.dumps({"thread": {"threadId": "tid-2", "projectId": "p-1"}}), ""
        return 0, json.dumps([{"threadId": "tid-2", "pinned": True}]), ""

    monkeypatch.setattr(qt, "_t3_find_cli", lambda env=None: "/fake/t3")
    cli_client = qt.T3ThreadClient(env={"PATH": ""}, run_cli=fake_cli)
    assert cli_client.thread_pinned("tid-2") == (True, None)
    assert cli_calls and "list" in cli_calls[-1]
    assert "p-1" in cli_calls[-1]

    # A second probe for the same thread reuses the cached result (bounded audit cost).
    n_before = len(cli_calls)
    assert cli_client.thread_pinned("tid-2") == (True, None)
    assert len(cli_calls) == n_before


def test_submit_brief_refuses_terminal_receipt_without_pinning(tmp_path):
    client = _FakeT3Client()
    store = _store(tmp_path)
    first = qt.submit_brief(_t3_valid_brief(), route="HUMAN_APPROVAL", lane_id="lane-1",
                            store=store, t3_client=client, prototype_shown=True)
    done = qt.status(receipt_id=first["receipt_id"], state="ANSWERED",
                     store=store, t3_client=client)
    assert done["updated"] is True
    client.calls.clear()
    again = qt.submit_brief(_t3_valid_brief(), receipt_id=first["receipt_id"],
                            store=store, t3_client=client, prototype_shown=True)
    assert again["refused"] is True
    assert any(f["code"] == "receipt_not_open" for f in again["exact_failures"]), again
    assert client.calls == [], "terminal receipt must not be pinned"
    assert store.get(first["receipt_id"])["state"] == "ANSWERED"


def test_status_does_not_unpin_non_submitted_or_never_pinned_gate(tmp_path):
    client = _FakeT3Client()
    store = _store(tmp_path)
    # Stage 1 receipt only: not a posted human gate -> no unpin action.
    stage1 = store.create({"route": "HUMAN_APPROVAL", "human_gate": True, "state": "OPEN",
                           "gate_type": "approval", "lane_id": client.thread_id})
    res1 = qt.status(receipt_id=stage1["receipt_id"], state="WITHDRAWN",
                     store=store, t3_client=client)
    assert res1["t3_surface"]["reason"] == "not-a-submitted-human-gate"
    assert client.calls == []

    # Submitted receipt whose submit_brief never confirmed a pin -> do not unpin.
    fail = _FakeT3Client(pin_error="boom")
    failed = qt.submit_brief(_t3_valid_brief(), route="HUMAN_APPROVAL", lane_id="lane-2",
                             store=store, t3_client=fail, prototype_shown=True)
    fail.calls.clear()
    res2 = qt.status(receipt_id=failed["receipt_id"], state="ANSWERED",
                     store=store, t3_client=fail)
    assert res2["updated"] is True
    assert res2["t3_surface"]["action"] == "none"
    assert res2["t3_surface"]["reason"] == "submit-surface-did-not-pin"
    assert fail.calls == []


def test_status_keeps_pinned_for_legacy_open_gate_with_lane_id_as_thread(tmp_path):
    client = _FakeT3Client()
    store = _store(tmp_path)
    legacy = store.create({"receipt_id": "legacy-open", "state": "OPEN", "human_gate": True,
                           "brief_submitted": True, "brief_text": "legacy brief",
                           "lane_id": client.thread_id})
    target = qt.submit_brief(_t3_valid_brief(), route="HUMAN_APPROVAL", lane_id="lane-1",
                             store=store, t3_client=client, prototype_shown=True)
    client.calls.clear()
    res = qt.status(receipt_id=target["receipt_id"], state="ANSWERED",
                    store=store, t3_client=client)
    assert res["t3_surface"]["action"] == "keep_pinned", res["t3_surface"]
    assert res["t3_surface"]["remaining_open_gates"] == [legacy["receipt_id"]]
    assert client.calls == []


def test_audit_honors_time_budget(tmp_path):
    client = _FakeT3Client()
    store = _store(tmp_path)
    qt.submit_brief(_t3_valid_brief(), route="HUMAN_APPROVAL", lane_id="lane-1",
                    store=store, t3_client=client, prototype_shown=True)
    audit = qt.audit_open_human_gates(store=store, t3_client=client, budget_s=0)
    assert audit["ok"] is False
    assert audit["violations"][0]["reason"] == "unconfirmed"
    assert "budget" in audit["violations"][0]["error"]


def test_status_unpins_when_another_gate_pinned_thread_but_last_gate_did_not(tmp_path):
    client = _FakeT3Client()
    store = _store(tmp_path)
    first = qt.submit_brief(_t3_valid_brief(), route="HUMAN_APPROVAL", lane_id="lane-1",
                            store=store, t3_client=client, prototype_shown=True)
    failed = _FakeT3Client(pin_error="boom")
    second = qt.submit_brief(_t3_valid_brief(), route="HUMAN_APPROVAL", lane_id="lane-1",
                             store=store, t3_client=failed, prototype_shown=True)
    assert second["t3_surface"]["pinned"] is False
    client.calls.clear()
    res_a = qt.status(receipt_id=first["receipt_id"], state="ANSWERED",
                      store=store, t3_client=client)
    assert res_a["t3_surface"]["action"] == "keep_pinned"
    assert client.calls == []
    res_b = qt.status(receipt_id=second["receipt_id"], state="ANSWERED",
                      store=store, t3_client=client)
    assert res_b["t3_surface"]["action"] == "unpin", res_b["t3_surface"]
    assert res_b["t3_surface"]["ok"] is True
    assert client.calls == [("unpin", client.thread_id)]


def test_audit_surfaces_corrupt_or_unreadable_receipt_store(tmp_path):
    root = tmp_path / "receipts"
    root.mkdir()
    (root / "bad.json").write_text("{not valid json", encoding="utf-8")
    (root / "not-a-dict.json").write_text("[]", encoding="utf-8")
    (root / "bad-types.json").write_text(
        json.dumps({"receipt_id": 123, "updated_at": 456}), encoding="utf-8")
    store = qt.ReceiptStore(root=str(root))
    audit = qt.audit_open_human_gates(store=store, t3_client=_FakeT3Client())
    assert audit["ok"] is False
    assert len(audit["violations"]) == 3
    for v in audit["violations"]:
        assert v["reason"] == "unconfirmed"
        assert "receipt store unreadable" in v["error"]
    # An absent directory is a legitimate empty store, not an error.
    missing = qt.ReceiptStore(root=str(tmp_path / "does-not-exist"))
    assert qt.audit_open_human_gates(store=missing, t3_client=_FakeT3Client())["ok"] is True


def test_status_unpins_legacy_manually_pinned_receipt(tmp_path):
    client = _FakeT3Client()
    store = _store(tmp_path)
    legacy = store.create({"receipt_id": "legacy", "state": "OPEN", "human_gate": True,
                           "brief_submitted": True, "brief_text": "legacy",
                           "lane_id": client.thread_id})
    res = qt.status(receipt_id=legacy["receipt_id"], state="ANSWERED",
                    store=store, t3_client=client)
    assert res["t3_surface"]["action"] == "unpin", res["t3_surface"]
    assert res["t3_surface"]["ok"] is True
    assert client.calls == [("unpin", client.thread_id)]


def test_status_releases_sibling_keep_pinned_thread_when_last_gate_answers(tmp_path):
    client_a = _FakeT3Client(thread_id="mcp:thread-a", pinned=True)
    client_b = _FakeT3Client(thread_id="mcp:thread-b", pin_error="pin failed")
    store = _store(tmp_path)
    a = qt.submit_brief(_t3_valid_brief(), route="HUMAN_APPROVAL", lane_id="lane-1",
                        store=store, t3_client=client_a, prototype_shown=True)
    b = qt.submit_brief(_t3_valid_brief(), route="HUMAN_APPROVAL", lane_id="lane-1",
                        store=store, t3_client=client_b, prototype_shown=True)
    first = qt.status(receipt_id=a["receipt_id"], state="ANSWERED",
                      store=store, t3_client=client_a)
    assert first["t3_surface"]["action"] == "keep_pinned"
    client_b.calls.clear()
    client_b.pinned = False
    second = qt.status(receipt_id=b["receipt_id"], state="ANSWERED",
                       store=store, t3_client=client_b)
    assert second["t3_surface"]["action"] == "unpin", second["t3_surface"]
    assert second["t3_surface"]["threads"] == ["mcp:thread-a"], second["t3_surface"]
    assert client_b.calls == [("unpin", "mcp:thread-a")], client_b.calls
    assert not any(call == ("unpin", "mcp:thread-b") for call in client_b.calls)


def test_status_bounds_probes_with_deadline(tmp_path):
    class _DeadlineFake(_FakeT3Client):
        def __init__(self):
            super().__init__()
            self.deadlines = []

        def set_deadline(self, deadline):
            self.deadlines.append(deadline)

    client = _DeadlineFake()
    store = _store(tmp_path)
    gate = qt.submit_brief(_t3_valid_brief(), route="HUMAN_APPROVAL", lane_id="lane-1",
                           store=store, t3_client=client, prototype_shown=True)
    client.deadlines.clear()
    res = qt.status(receipt_id=gate["receipt_id"], state="ANSWERED",
                    store=store, t3_client=client)
    assert res["t3_surface"]["ok"] is True
    assert client.deadlines, "status must set a deadline on T3ThreadClient"
    import time as _time
    assert client.deadlines[-1] <= _time.monotonic() + 16


def test_status_refuses_unpin_when_receipt_store_unreadable(tmp_path):
    client = _FakeT3Client()
    store = _store(tmp_path)
    gate = qt.submit_brief(_t3_valid_brief(), route="HUMAN_APPROVAL", lane_id="lane-1",
                           store=store, t3_client=client, prototype_shown=True)
    root = tmp_path / "receipts"
    corrupt = root / "corrupt.json"
    corrupt.write_text("{bad", encoding="utf-8")
    client.calls.clear()
    res = qt.status(receipt_id=gate["receipt_id"], state="ANSWERED",
                    store=store, t3_client=client)
    assert res["t3_surface"]["reason"] == "receipt-store-unreadable"
    assert res["t3_surface"]["ok"] is False
    assert res["t3_surface"]["error"].startswith("T3_UNPIN_FAILED:")
    assert client.calls == []
    saved = store.get(gate["receipt_id"])
    assert saved["t3_unpin_pending"] is True
    corrupt.unlink()
    audit = qt.audit_open_human_gates(store=store, t3_client=client)
    assert audit["ok"] is True, audit
    assert store.get(gate["receipt_id"])["t3_unpin_pending"] is False
    assert client.pinned is False


def test_submit_brief_persist_false_does_not_touch_t3(tmp_path):
    client = _FakeT3Client()
    res = qt.submit_brief(_t3_valid_brief(), route="HUMAN_APPROVAL",
                          store=_store(tmp_path), t3_client=client, persist=False,
                          prototype_shown=True)
    assert res["refused"] is False
    assert res["t3_surface"]["reason"] == "persist-disabled"
    assert client.calls == []


def test_audit_retries_pending_unpin_after_transient_failure(tmp_path):
    client = _FakeT3Client()
    store = _store(tmp_path)
    gate = qt.submit_brief(_t3_valid_brief(), route="HUMAN_APPROVAL", lane_id="lane-1",
                           store=store, t3_client=client, prototype_shown=True)
    client.unpin_error = "transient"
    res = qt.status(receipt_id=gate["receipt_id"], state="ANSWERED",
                    store=store, t3_client=client)
    assert res["t3_surface"]["ok"] is False
    assert store.get(gate["receipt_id"])["t3_unpin_pending"] is True
    client.unpin_error = None
    audit = qt.audit_open_human_gates(store=store, t3_client=client)
    assert audit["ok"] is True, audit
    saved = store.get(gate["receipt_id"])
    assert saved["t3_unpin_pending"] is False
    assert saved["t3_surface"]["pinned"] is False


def test_audit_skips_ordinary_lane_id_when_probe_unavailable(tmp_path):
    store = _store(tmp_path)
    store.create({"receipt_id": "r-lane", "state": "OPEN", "human_gate": True,
                  "brief_submitted": True, "brief_text": "b", "lane_id": "lane-7"})
    err_client = _FakeT3Client(probe_error="local T3 unreachable")
    audit = qt.audit_open_human_gates(store=store, t3_client=err_client)
    assert audit["ok"] is True and audit["checked"] == 0, audit
    err_client.calls.clear()
    res = qt.status(receipt_id="r-lane", state="ANSWERED", store=store, t3_client=err_client)
    assert res["t3_surface"]["action"] == "none"
    assert res["t3_surface"]["reason"] == "no-t3-thread"
    assert not any(call[0] == "unpin" for call in err_client.calls)


def test_audit_pending_unpin_does_not_unpin_while_another_open_gate_exists(tmp_path):
    client = _FakeT3Client()
    store = _store(tmp_path)
    first = qt.submit_brief(_t3_valid_brief(), route="HUMAN_APPROVAL", lane_id="lane-1",
                            store=store, t3_client=client, prototype_shown=True)
    client.unpin_error = "transient"
    qt.status(receipt_id=first["receipt_id"], state="ANSWERED", store=store, t3_client=client)
    client.unpin_error = None
    client.pinned = True
    second = qt.submit_brief(_t3_valid_brief(), route="HUMAN_APPROVAL", lane_id="lane-1",
                             store=store, t3_client=client, prototype_shown=True)
    assert second["t3_surface"]["pinned"] is True
    client.calls.clear()
    audit = qt.audit_open_human_gates(store=store, t3_client=client)
    assert audit["ok"] is True, audit
    assert not any(call[0] == "unpin" for call in client.calls), client.calls
    assert client.pinned is True


def test_audit_handles_non_uuid_t3_thread_ids_and_unreachable_probe(tmp_path):
    store = _store(tmp_path)
    store.create({"receipt_id": "r-nonuuid", "state": "OPEN", "human_gate": True,
                  "brief_submitted": True, "brief_text": "b", "lane_id": "mcp:abc-123"})
    audit = qt.audit_open_human_gates(store=store, t3_client=_FakeT3Client())
    assert audit["ok"] is False
    assert audit["violations"][0]["reason"] == "unpinned"
    assert audit["violations"][0]["thread_id"] == "mcp:abc-123"
    err_client = _FakeT3Client(probe_error="local T3 unreachable")
    audit2 = qt.audit_open_human_gates(store=store, t3_client=err_client)
    assert audit2["ok"] is False
    assert audit2["violations"][0]["reason"] == "unconfirmed"


def test_unconfirmed_pin_is_unpinned_on_status_after_probe_recovers(tmp_path):
    client = _FakeT3Client(probe_error="transient probe failure")
    store = _store(tmp_path)
    res = qt.submit_brief(_t3_valid_brief(), route="HUMAN_APPROVAL", lane_id="lane-1",
                          store=store, t3_client=client, prototype_shown=True)
    assert res["t3_surface"]["pinned"] is None
    assert res["t3_surface"]["error"].startswith("T3_PIN_FAILED:")
    client.probe_error = None
    assert client.pinned is True
    client.calls.clear()
    done = qt.status(receipt_id=res["receipt_id"], state="ANSWERED",
                     store=store, t3_client=client)
    assert done["t3_surface"]["action"] == "unpin", done["t3_surface"]
    assert done["t3_surface"]["ok"] is True
    assert client.calls == [("unpin", client.thread_id)]
    assert client.pinned is False


def test_audit_does_not_retry_pending_unpin_when_store_unreadable(tmp_path):
    client = _FakeT3Client()
    store = _store(tmp_path)
    gate = qt.submit_brief(_t3_valid_brief(), route="HUMAN_APPROVAL", lane_id="lane-1",
                           store=store, t3_client=client, prototype_shown=True)
    client.unpin_error = "transient"
    qt.status(receipt_id=gate["receipt_id"], state="ANSWERED", store=store, t3_client=client)
    assert store.get(gate["receipt_id"])["t3_unpin_pending"] is True
    corrupt = tmp_path / "receipts" / "corrupt.json"
    corrupt.write_text("{bad", encoding="utf-8")
    client.unpin_error = None
    client.calls.clear()
    audit = qt.audit_open_human_gates(store=store, t3_client=client)
    assert audit["ok"] is False
    assert not any(call[0] == "unpin" for call in client.calls), client.calls
    assert client.pinned is True
    corrupt.unlink()
    audit2 = qt.audit_open_human_gates(store=store, t3_client=client)
    assert audit2["ok"] is True, audit2
    assert client.pinned is False
    assert store.get(gate["receipt_id"])["t3_unpin_pending"] is False


def test_audit_pending_retry_reports_manual_when_mcp_unconfigured(tmp_path):
    store = _store(tmp_path)
    store.create({"receipt_id": "r-pending", "state": "ANSWERED", "human_gate": True,
                  "brief_submitted": True, "brief_text": "b", "lane_id": "lane-1",
                  "t3_thread_id": "mcp:thread-1", "t3_unpin_pending": True,
                  "t3_surface": {"pinned": True, "action": "unpin"}})
    real = qt.T3ThreadClient(env={"PATH": "", "HOME": str(tmp_path / "nohome")})
    audit = qt.audit_open_human_gates(store=store, t3_client=real)
    assert audit["ok"] is False
    assert audit["violations"][0]["reason"] == "unconfirmed"
    assert "T3 MCP credentials" in audit["violations"][0]["error"]


def test_audit_pending_retry_uses_resolved_thread_not_ordinary_lane(tmp_path):
    class _PendingClient:
        def __init__(self):
            self.state = {"mcp:real-thread": True}
            self.calls = []

        def context(self):
            return {"thread_id": "", "in_t3_thread": False,
                    "mcp_configured": True, "mcp_url": "http://127.0.0.1:3773/mcp"}

        def organize(self, action, thread_id=None):
            self.calls.append((action, thread_id))
            if action == "unpin":
                self.state[thread_id] = False
            return {}

        def thread_pinned(self, tid):
            if tid not in self.state:
                return None, "thread %s not found" % tid
            return self.state[tid], None

    store = _store(tmp_path)
    store.create({"receipt_id": "r-legacy-pending", "state": "ANSWERED",
                  "human_gate": True, "brief_submitted": True, "brief_text": "b",
                  "lane_id": "lane-1", "t3_unpin_pending": True,
                  "t3_unpin_pending_threads": ["mcp:real-thread"],
                  "t3_surface": {"pinned": True, "action": "unpin"}})
    client = _PendingClient()
    audit = qt.audit_open_human_gates(store=store, t3_client=client)
    assert audit["ok"] is True, audit
    assert client.calls == [("unpin", "mcp:real-thread")], client.calls
    saved = store.get("r-legacy-pending")
    assert saved["t3_unpin_pending"] is False
    assert "t3_unpin_pending_threads" not in saved


def test_submit_brief_sets_t3_deadline(tmp_path):
    class _DeadlineFake(_FakeT3Client):
        def __init__(self):
            super().__init__()
            self.deadlines = []

        def set_deadline(self, deadline):
            self.deadlines.append(deadline)

    client = _DeadlineFake()
    res = qt.submit_brief(_t3_valid_brief(), route="HUMAN_APPROVAL",
                          store=_store(tmp_path), t3_client=client, prototype_shown=True)
    assert res["t3_surface"]["ok"] is True
    assert client.deadlines, "submit_brief must set a deadline on T3ThreadClient"
    import time as _time
    assert client.deadlines[-1] <= _time.monotonic() + 16


def test_t3_client_deadline_bounds_probe(monkeypatch):
    import time as _time
    calls = []

    def fake_mcp(name, args):
        calls.append(name)
        return {"threads": [{"threadId": "tid", "pinned": True}], "nextCursor": None}

    client = qt.T3ThreadClient(env={"T3CODE_THREAD_ID": "tid",
                                    "T3_MCP_URL": "http://127.0.0.1:3773/mcp",
                                    "T3_MCP_BEARER_TOKEN": "tok"},
                               mcp_call=fake_mcp)
    client.set_deadline(_time.monotonic() - 1)
    assert client.thread_pinned("tid") == (None, "T3 probe time budget exceeded")
    assert calls == []


# ── decision reminder, UX prototypes, and routine auto-dispatch (#4979) ──────────────────────

def _reminder_brief_4979():
    return {
        "title": "Should Goals and Work share a tab?",
        "gate_type": "decision",
        "context": "Switching tabs on a phone resets the active filter during navigation.",
        "options": [
            {"label": "Option 1: Combine", "description": "Merge the two tabs",
             "analysis": "Keeps filters in place and saves space on phones."},
            {"label": "Option 2: Separate", "description": "Keep separate tabs",
             "analysis": "Direct access to Work without leaving the current screen."},
        ],
        "research_and_contradiction_check": (
            "In the phone test, 3 of 5 people lost their place. No prior tab decision was found."
        ),
        "recommendation": "Option 1: Combine, because people move from goals to tasks without losing their filters.",
    }


def _submitted_brief_4979(tmp_path, brief=None, *, lane_id="lane-4979", issue_ref="", **kw):
    store = _store(tmp_path)
    kw.setdefault("prototype_shown", True)
    res = qt.submit_brief(
        brief or _reminder_brief_4979(),
        route="HUMAN_APPROVAL",
        lane_id=lane_id,
        issue_ref=issue_ref,
        transport=_transport_for({}, brief_signals={
            "is_opaque_unclassifiable": 0.05,
            "has_genuine_options_and_analysis": 0.92}),
        store=store,
        **kw,
    )
    assert res["refused"] is False, res
    return store, res


def test_lint_reminder_rejects_option1_option2_without_inline_definitions():
    # Exact reproduction reported against partial-94cf568ffa58.patch.
    brief = _reminder_brief_4979()
    lossy = "Ready to pick Option 1 or Option 2? I recommend Option 1."
    codes = {f["code"] for f in qt.lint_reminder(lossy, brief)}
    assert "undefined_option_reference" in codes, codes
    assert "reminder_dropped_options" in codes, codes
    assert "reminder_dropped_brief" in codes, codes


def test_lint_reminder_rejects_mixed_status_routine_ask_and_allows_plain_status_or_good_decision():
    brief = _reminder_brief_4979()
    mixed = ("799 passed, all green. Still waiting on your call for collapsing the command "
             "classifier, or filing or implementing onboarding URL copy cleanup.")
    codes = {f["code"] for f in qt.lint_reminder(mixed, brief)}
    assert "mixed_status_and_decision" in codes, codes
    assert "routine_dispatch_not_owner_ask" in codes, codes
    assert "reminder_dropped_brief" in codes, codes

    assert qt.lint_reminder("799 passed", brief) == []
    assert qt.lint_reminder("799 passed, all green, nothing new to decide.", brief) == []
    assert qt.lint_reminder("799 passed and 3 remain in flight.", brief) == []

    good = ("Should Goals and Work share a tab? Switching tabs on a phone resets the active filter. "
            "In the phone test, 3 of 5 people lost their place, and no prior tab decision was found. "
            "Combine them to keep filters in place and save space on phones. Keep separate tabs for "
            "direct access to Work. I recommend combining them because people can move from goals "
            "to tasks without losing their filters. Reply 'Combine' or 'Keep separate'.")
    assert qt.lint_reminder(good, brief) == []
    assert qt.mechanical_opacity_signals(good) == []
    rt = qt.reminder_text(brief)
    assert qt.lint_reminder(rt, brief) == []
    assert qt.mechanical_opacity_signals(rt) == []
    assert qt._inline_defined_option_tokens("Reply 'Option 1: Combine' or 'Option 2: Separate'.") == set()


def test_lint_reminder_flags_bare_issue_and_local_only_prototype():
    brief = _reminder_brief_4979()
    lossy = "ready to pick Option 1 or Option 2 for #17153"
    codes = {f["code"] for f in qt.lint_reminder(lossy, brief)}
    assert "undefined_option_reference" in codes
    assert "unexplained_issue_pointer" in codes
    assert "reminder_dropped_brief" in codes

    local_brief = dict(brief)
    local_brief["context"] = "Open file:///Users/daniel/Desktop/proto.html to view the tabs."
    lcodes = {f["code"] for f in qt.lint_brief(local_brief, route="HUMAN_APPROVAL")}
    assert "local_only_prototype" in lcodes, lcodes
    rcodes = {f["code"] for f in qt.lint_reminder(
        "Check http://localhost:3000/proto for the tabs.", brief)}
    assert "local_only_prototype" in rcodes, rcodes


def test_reminder_text_preserves_criteria_check_fields():
    brief = {
        "title": "Criteria check for the architecture",
        "gate_type": "criteria_check",
        "context": "Please check these criteria before we proceed.",
        "criteria": "Latency under 200ms and cost under $0.001.",
        "validation_plan": "Ran 30 fixtures; measured p95 170ms.",
        "research_and_contradiction_check": (
            "No prior latency decision applies. Benchmark stayed under 200ms across all 30 fixtures."
        ),
        "recommendation": "Proceed once the criteria hold because both targets are met.",
    }
    text = qt.reminder_text(brief, receipt_id="r-cc")
    assert text.startswith("Criteria check for the architecture")
    assert "Criteria: Latency under 200ms and cost under $0.001." in text
    assert "Validation plan: Ran 30 fixtures; measured p95 170ms." in text
    assert "Reply 'Approve criteria'" in text
    assert qt.lint_reminder(text, brief) == []
    dropped = (
        "Switching context for the architecture. Ready when you pick? "
        "I recommend proceeding because it looks good."
    )
    assert any(f["code"] == "criteria_check_dropped_details"
               for f in qt.lint_reminder(dropped, brief))


def test_remind_refuses_missing_ambiguous_terminal_stale_and_ineligible(tmp_path):
    store, res1 = _submitted_brief_4979(tmp_path, lane_id="lane-amb", issue_ref="tortoise#17153")
    # Missing lookup
    miss = qt.remind(store=store)
    assert miss["refused"] is True and miss["exact_failures"][0]["code"] == "missing_lookup"
    # Second OPEN brief in same lane/issue -> ambiguous, never guess matches[0]!
    res2 = qt.submit_brief(
        _reminder_brief_4979(), route="HUMAN_APPROVAL",
        lane_id="lane-amb", issue_ref="tortoise#17153",
        transport=_transport_for({}, brief_signals={
            "is_opaque_unclassifiable": 0.05,
            "has_genuine_options_and_analysis": 0.92}),
        store=store,
        prototype_shown=True,
    )
    amb = qt.remind(lane_id="lane-amb", store=store)
    assert amb["refused"] is True
    assert amb["exact_failures"][0]["code"] == "ambiguous_receipt"
    assert set(amb["candidates"]) == {res1["receipt_id"], res2["receipt_id"]}
    # Resolved receipt refused
    qt.status(receipt_id=res1["receipt_id"], state="ANSWERED", note="Combine", store=store)
    term = qt.remind(receipt_id=res1["receipt_id"], store=store)
    assert term["refused"] is True and term["exact_failures"][0]["code"] == "already_terminal"
    # Stale/superseded receipt refused
    stale = store.create({
        "receipt_id": "r-stale", "state": "OPEN", "human_gate": True,
        "brief_submitted": True, "brief_text": "b", "brief": _reminder_brief_4979(),
        "superseded_by": "r-new",
    })
    st_res = qt.remind(receipt_id=stale["receipt_id"], store=store)
    assert st_res["refused"] is True and st_res["exact_failures"][0]["code"] == "stale_receipt"
    # Stage-1 unsubmitted receipt refused as ineligible
    stage1 = store.create({
        "receipt_id": "r-stage1", "state": "OPEN", "human_gate": True,
        "route": "HUMAN_APPROVAL", "lane_id": "lane-s1",
    })
    inel = qt.remind(receipt_id=stage1["receipt_id"], store=store)
    assert inel["refused"] is True and inel["exact_failures"][0]["code"] == "ineligible_receipt"


def test_routine_bug_filing_and_review_round_auto_dispatch(tmp_path):
    store = _store(tmp_path)
    for q in (
        "Should I file an issue or fix this bug?",
        "Should we do another engineering review round or use a lean, bounded contract?",
        "Should I file or implement this cleanup follow-up?",
    ):
        res = qt.triage(question=q, context_summary="internal verification", store=store)
        assert res["route"] == "AUTO_DO", (q, res)
        assert res["classifier_tier"] == "deterministic", (q, res)
        assert res["human_gate"] is False, (q, res)
        assert res["required_workflow"] == "auto-dispatch-owning-lane", (q, res)


def test_isolated_end_to_end_ux_decision_reminder_and_terse_reply(tmp_path):
    store = _store(tmp_path)
    client = _FakeT3Client(thread_id="mcp:e2e-4979")
    brief = _reminder_brief_4979()
    # UX brief refused when prototype_shown=False
    refused = qt.submit_brief(
        brief, route="HUMAN_APPROVAL", lane_id="lane-e2e", store=store,
        t3_client=client, prototype_shown=False,
        transport=_transport_for({}, brief_signals={
            "is_opaque_unclassifiable": 0.05,
            "has_genuine_options_and_analysis": 0.92}),
    )
    assert refused["refused"] is True
    assert any(f["code"] == "missing_ux_prototype" for f in refused["exact_failures"])
    # Accepted once inline prototype is shown
    sub = qt.submit_brief(
        brief, route="HUMAN_APPROVAL", lane_id="lane-e2e", store=store,
        t3_client=client, prototype_shown=True,
        transport=_transport_for({}, brief_signals={
            "is_opaque_unclassifiable": 0.05,
            "has_genuine_options_and_analysis": 0.92}),
    )
    assert sub["refused"] is False
    assert sub["ux_prototype_required"] is True
    assert sub["ux_prototype_action"]["tools"] == ["html_preview", "html_render"]
    assert sub["ux_prototype_action"]["width"] == 390
    assert sub["ux_prototype_action"]["counts_as_approval"] is False
    assert client.pinned is True
    # Plain status update is clean
    assert qt.lint_reminder("799 passed", brief) == []
    # Lossy reminder bounces with self-contained suggested replacement
    lossy = qt.remind(
        receipt_id=sub["receipt_id"],
        message="Ready to pick Option 1 or Option 2? I recommend Option 1.",
        store=store,
    )
    assert lossy["refused"] is True
    assert "Should Goals and Work share a tab?" in lossy["suggested"]
    # Clean reminder passes without '?'
    wake = qt.remind(receipt_id=sub["receipt_id"], store=store, prototype_shown=True)
    assert wake["refused"] is False
    assert "Option 1: Combine" in wake["reminder"]
    assert "Option 2: Separate" in wake["reminder"]
    assert "html_preview" not in wake["reminder"]
    assert "html_render" not in wake["reminder"]
    assert wake["ux_prototype_action"]["tools"] == ["html_preview", "html_render"]
    assert qt.lint_reminder(wake["reminder"], brief) == []
    # Terse phone reply resolves the open gate and unpins cleanly
    closed = qt.status(
        receipt_id=sub["receipt_id"], state="ANSWERED", note="Combine",
        store=store, t3_client=client,
    )
    assert closed["updated"] is True
    assert closed["t3_surface"]["action"] == "unpin"
    assert client.pinned is False


# ── pre-question research substance, context/evidence retention & Tortoise audit (#4988) ────

def test_4988_pre_brief_requirements_on_daniel_routes(tmp_path):
    store = _store(tmp_path)
    ux = qt.triage(
        "Should Goals and Work share a tab on phones?",
        context_summary="Mobile tab navigation redesign",
        touched_files=["apps/web/nav.tsx"],
        store=store,
    )
    assert ux["human_gate"] is True
    assert {
        "prior_decision_check", "proportionate_research_evidence",
        "option_implications", "recommendation_with_reason",
        "why_human_remains", "inline_ux_prototype",
    } <= set(ux["pre_brief_requirements"]), ux

    auto = qt.triage("Should I continue with the next step?", store=store)
    assert auto["route"] == "AUTO_DO" and auto["pre_brief_requirements"] == []


@pytest.mark.parametrize("bad_field,bad_value,expected_code", [
    ("research_and_contradiction_check", "checked", "unsubstantiated_research"),
    ("research_and_contradiction_check", "Research done.", "unsubstantiated_research"),
    ("research_and_contradiction_check", "https://example.com/design-spec", "unsubstantiated_research"),
    ("research_and_contradiction_check", "Classifier scored 0.92 so no recorded decision applies.", "unsubstantiated_research"),
    ("research_and_contradiction_check",
     "I carefully researched this thoroughly and completed a full investigation of the available documentation and prior decisions, and confirmed everything looks good with no recorded decision applying.",
     "unsubstantiated_research"),
    ("research_and_contradiction_check", "In the phone test, 3 of 5 people lost their place.", "missing_prior_decision_check"),
    ("research_and_contradiction_check", "No prior tab decision was found.", "unsubstantiated_research"),
    ("context", "Tab choice.", "insufficient_context"),
    ("options", ["Option A", "Option B"], "missing_option_implications"),
    ("recommendation", "Option 1.", "recommendation_missing_reason"),
    ("context", "Please research the competitor navigation docs and tell me which tab shape fits.", "asks_owner_to_research"),
])
@pytest.mark.parametrize("available", [False, True])
def test_4988_rejects_unsubstantiated_briefs_with_and_without_classifier(
        tmp_path, bad_field, bad_value, expected_code, available):
    brief = _reminder_brief_4979()
    brief[bad_field] = bad_value
    client = _FakeT3Client()
    res = qt.submit_brief(
        brief, route="HUMAN_APPROVAL", store=_store(tmp_path), t3_client=client,
        transport=_transport_for({}) if available else None,
    )
    assert res["refused"] is True and not client.calls, (bad_field, res, client.calls)
    assert res["return_to_agent"] is True
    assert res["next_action"] == "research_and_resubmit"
    assert res["next_route"] == "RESEARCH_SOTA"
    assert res["human_gate_preserved"] is True
    codes = {f["code"] for f in res["exact_failures"]}
    assert expected_code in codes, (expected_code, codes)


def test_4988_unguarded_choice_without_human_rationale_returns_to_agent(tmp_path):
    brief = {
        "title": "Pick internal helper naming style",
        "gate_type": "decision",
        "context": "Two internal modules format timestamps slightly differently during serialization.",
        "options": [
            {"label": "Option 1: Verbose helper", "description": "Use full module helper names everywhere",
             "analysis": "Slightly longer imports across four helper files."},
            {"label": "Option 2: Short helper", "description": "Use concise helper aliases inside modules",
             "analysis": "Shorter lines but hides module origin during grep."},
        ],
        "research_and_contradiction_check": (
            "No prior naming decision applies. Inspected scripts/turn-end.py and found four call "
            "sites using mixed aliases."
        ),
        "recommendation": "Option 1: Verbose helper, because full names avoid grep ambiguity.",
    }
    res = qt.submit_brief(brief, route="TORTOISE_LIGHT", tortoise_decision_id="1a2b39a2330-deadbeef0001",
                          store=_store(tmp_path))
    assert res["refused"] is True and res["return_to_agent"] is True, res
    assert any(f["code"] == "missing_human_judgment_reason" for f in res["exact_failures"]), res


def test_4988_accepts_diverse_primary_evidence_and_why_human(tmp_path, monkeypatch):
    monkeypatch.setattr(qt, "_read_prior_decision", lambda did: _view())
    store = _store(tmp_path)
    # Case 1: non-numeric internal codebase observation paired with matching turn-end retry brief.
    turn_end_brief = {
        "title": "Should silent unpinned thread drift pause lane dispatch?",
        "gate_type": "decision",
        "context": "Unpinned threads can stay hidden when a turn-end audit fails to retry.",
        "options": [
            {"label": "Option 1: Retry audit", "description": "Retry the unpinned thread audit automatically",
             "analysis": "Restores visibility without stopping healthy lanes."},
            {"label": "Option 2: Pause dispatch", "description": "Pause lane dispatch until drift is cleared",
             "analysis": "Prevents missed questions but slows unrelated work."},
        ],
        "recommendation": "Option 1: Retry audit, because automatic retries keep lanes moving safely.",
    }
    cases = [
        (turn_end_brief,
         "Inspected scripts/turn-end.py (the background turn-end script): unpinned threads stay hidden "
         "until an audit retries. No prior decision forbids retrying the audit.",
         "Deciding whether silent pin drift should pause lane dispatch is a risk policy tradeoff.",
         None),
        # Case 2: external primary standard paired with matching phone-tab navigation brief.
        (_reminder_brief_4979(),
         "Apple HIG (https://developer.apple.com/design) warns against stacking more than five "
         "phone tabs because thumb targets shrink. No prior tab decision applies.",
         "Balancing thumb reach against direct navigation speed is a product UX choice.",
         True),
        # Case 3: prior Tortoise decision conflict/reopen paired with matching onboarding brief.
        ({
            "prior_decision": _citation(),
            "title": "Should onboarding graduate corroborated session items without documents?",
            "gate_type": "reopen",
            "context": "New workspace telemetry challenges the earlier document corroboration threshold.",
            "options": [
                {"label": "Option 1: Keep documents", "description": "Require document corroboration first",
                 "analysis": "More conservative; longer onboarding setup time."},
                {"label": "Option 2: Allow session items", "description": "Graduate corroborated session items",
                 "analysis": "Faster setup time; requires tighter verification."},
            ],
            "recommendation": "Option 2: Allow session items, because setup time drops sharply.",
         },
         "Prior decision 1a294e94198-1c6a5c82d098 required document corroboration, whereas new "
         "workspace telemetry showed corroborated session items cut setup time in half.",
         "Reopening the prior onboarding threshold requires owner approval.",
         True),
    ]
    for base_brief, ev, why, proto in cases:
        brief = dict(base_brief)
        brief["research_and_contradiction_check"] = ev
        brief["why_human"] = why
        res = qt.submit_brief(brief, route="HUMAN_APPROVAL", store=store,
                              transport=_transport_for({}), prototype_shown=proto)
        assert res["refused"] is False, (ev, res)
        assert "## Why human judgment remains" in res["brief"]
        assert "Why your call: " + why in res["reminder_text"]
        assert "Context: " + brief["context"] in res["reminder_text"]
        assert "Evidence: " + ev in res["reminder_text"]
        assert "html_preview" not in res["reminder_text"]
        assert "html_render" not in res["reminder_text"]


def test_4988_layer2_classifier_refuses_unsubstantiated_research(tmp_path):
    client = _FakeT3Client()
    res = qt.submit_brief(
        _reminder_brief_4979(), route="HUMAN_APPROVAL",
        store=_store(tmp_path), t3_client=client, prototype_shown=True,
        transport=_transport_for({}, brief_signals={
            "is_opaque_unclassifiable": 0.05,
            "has_genuine_options_and_analysis": 0.92,
            "lacks_substantiated_research_or_human_rationale": 0.85,
        }),
    )
    assert res["refused"] is True and not client.calls, res
    assert res["return_to_agent"] is True and res["human_gate_preserved"] is True
    assert any(f["code"] == "unsubstantiated_research" for f in res["exact_failures"]), res


def test_4988_reminder_preserves_context_evidence_and_why_human(tmp_path):
    brief = _reminder_brief_4979()
    brief["why_human"] = "Navigation ergonomics on small screens require your product call."
    store, sub = _submitted_brief_4979(tmp_path, brief=brief)
    wake = qt.remind(receipt_id=sub["receipt_id"], store=store)
    assert wake["refused"] is False, wake
    text = wake["reminder"]
    assert "Context: Switching tabs on a phone resets the active filter" in text
    assert "Evidence: In the phone test, 3 of 5 people lost their place." in text
    assert "Why your call: Navigation ergonomics on small screens require your product call." in text
    assert qt.lint_reminder(text, brief) == []

    dropped_why = text.replace("Why your call: " + brief["why_human"] + "\n", "")
    codes = {f["code"] for f in qt.lint_reminder(dropped_why, brief)}
    assert "reminder_dropped_human_rationale" in codes, codes

    # Lossy reminder via remind() returns full replacement carrying Context and Evidence.
    bad = qt.remind(receipt_id=sub["receipt_id"],
                    message="Ready to pick Option 1 or Option 2? I recommend Option 1.",
                    store=store)
    assert bad["refused"] is True
    assert "Context: " in bad["suggested"] and "3 of 5" in bad["suggested"]


def test_4988_audit_unbriefed_tortoise_decisions(tmp_path):
    store = _store(tmp_path)
    pending = [{
        "eventId": "1a2b39a2330-48ccc37ff35c",
        "eventKind": "decision",
        "eventStatus": "pending",
        "name": "How Tortoise cleans up hook scripts when custom hook commands exist (#17416)",
        "connections": [],
    }]
    audit1 = qt.audit_unbriefed_tortoise_decisions(pending, store=store)
    assert audit1["ok"] is False and audit1["checked"] == 1 and audit1["briefed"] == 0, audit1
    assert set(audit1["violations"][0]["reasons"]) == {
        "unbriefed_tortoise_decision", "empty_tortoise_decision",
    }

    brief = _reminder_brief_4979()
    brief["tortoise_decision_id"] = "1a2b39a2330-48ccc37ff35c"
    qt.submit_brief(brief, route="TORTOISE_LIGHT", store=store, prototype_shown=True)
    populated = [dict(pending[0], connections=[{"label": "Combine"}, {"label": "Separate"}])]
    audit2 = qt.audit_unbriefed_tortoise_decisions(populated, store=store)
    assert audit2["ok"] is True and audit2["briefed"] == 1 and audit2["violations"] == [], audit2


# ── evidence relevance, completed work, default-closed UX preview & clean copy (#4991) ─────

@pytest.mark.parametrize("available", [False, True])
def test_4991_rejects_unrelated_future_and_planned_criteria_without_pinning(tmp_path, available):
    tr = _transport_for({}) if available else None
    cases = [
        (
            "unrelated_printers",
            _reminder_brief_4979(),
            "No prior tab decision was found. In the warehouse audit, 9 of 12 printers ran out "
            "of toner during the December holiday shift.",
            "unrelated_research_evidence",
        ),
        (
            "unrelated_turn_end_script",
            _reminder_brief_4979(),
            "Inspected scripts/turn-end.py (the background turn-end script): unpinned threads stay "
            "hidden until an audit retries. No prior decision forbids retrying the audit.",
            "unrelated_research_evidence",
        ),
        (
            "future_only",
            _reminder_brief_4979(),
            "No prior tab decision was found. Next week we will test the new navigation with 12 "
            "participants to see whether anyone loses their place.",
            "future_only_evidence",
        ),
        (
            "prospective_prior_check",
            _reminder_brief_4979(),
            "Next week we will check prior decisions. In the phone test, 3 of 5 people lost their place.",
            "missing_prior_decision_check",
        ),
    ]
    for name, base, ev, expected_code in cases:
        brief = dict(base)
        brief["research_and_contradiction_check"] = ev
        brief["why_human"] = "Choosing whether navigation speed matters more than filter continuity is your product tradeoff."
        client = _FakeT3Client()
        res = qt.submit_brief(brief, route="HUMAN_APPROVAL", store=_store(tmp_path / name),
                              t3_client=client, transport=tr, prototype_shown=True)
        assert res["refused"] is True and client.calls == [], (name, available, res, client.calls)
        assert res["return_to_agent"] is True
        assert res["next_action"] == "research_and_resubmit"
        assert res["next_route"] == "RESEARCH_SOTA"
        assert res["human_gate_preserved"] is True
        codes = {f["code"] for f in res["exact_failures"]}
        assert expected_code in codes, (name, available, expected_code, codes)

    # criteria_check with only a future validation_plan and no completed research refuses.
    cc_bad = _reminder_brief_4979()
    cc_bad.update(
        gate_type="criteria_check",
        criteria=["People can switch tabs without losing filters."],
        validation_plan="Next month we will recruit 10 participants and test whether they lose their place during navigation.",
        research_and_contradiction_check="No prior decision applies.",
        recommendation="Retain the filter because this keeps the task list stable.",
        why_human="Choosing whether navigation speed matters more than filter continuity is your product tradeoff.",
    )
    cc_bad.pop("options", None)
    client_cc = _FakeT3Client()
    res_cc = qt.submit_brief(cc_bad, route="HUMAN_APPROVAL", store=_store(tmp_path / "cc-bad"),
                             t3_client=client_cc, transport=tr, prototype_shown=True)
    assert res_cc["refused"] is True and client_cc.calls == [], res_cc
    assert res_cc["return_to_agent"] is True and res_cc["human_gate_preserved"] is True
    assert "future_only_evidence" in {f["code"] for f in res_cc["exact_failures"]}, res_cc

    # Non-prospective noun-phrase validation_plan also never substitutes for completed research.
    cc_noun = dict(cc_bad, validation_plan="Usability test with 10 participants checking navigation lost place.")
    client_noun = _FakeT3Client()
    res_noun = qt.submit_brief(cc_noun, route="HUMAN_APPROVAL", store=_store(tmp_path / "cc-noun"),
                               t3_client=client_noun, transport=tr, prototype_shown=True)
    assert res_noun["refused"] is True and client_noun.calls == [], res_noun
    assert "unsubstantiated_research" in {f["code"] for f in res_noun["exact_failures"]}, res_noun

    # Positive criteria_check: completed relevant research PLUS a future validation_plan passes once!
    cc_ok = dict(cc_bad)
    cc_ok["research_and_contradiction_check"] = (
        "No prior tab decision applies. In the phone test, 3 of 5 people lost their place when switching tabs."
    )
    client_ok = _FakeT3Client()
    res_ok = qt.submit_brief(cc_ok, route="HUMAN_APPROVAL", store=_store(tmp_path / "cc-ok"),
                             t3_client=client_ok, transport=tr, prototype_shown=True)
    assert res_ok["refused"] is False, res_ok
    assert [x[0] for x in client_ok.calls] == ["unsnooze", "pin", "mark_unread"]
    assert "Validation plan: Next month we will recruit 10 participants" in res_ok["reminder_text"]
    assert "html_preview" not in res_ok["reminder_text"]
    assert "html_render" not in res_ok["reminder_text"]


@pytest.mark.parametrize("available", [False, True])
def test_4991_ux_prototype_default_closed_draft_and_no_tool_instruction_leak(tmp_path, available):
    tr = _transport_for({}) if available else None
    brief = _reminder_brief_4979()
    brief["why_human"] = "Choosing whether navigation speed matters more than filter continuity is your product tradeoff."
    for val in (False, None):
        client = _FakeT3Client()
        res = qt.submit_brief(brief, route="HUMAN_APPROVAL", store=_store(tmp_path / f"p-{val}"),
                              t3_client=client, transport=tr, prototype_shown=val)
        assert res["refused"] is True and client.calls == [], (val, res)
        assert res["return_to_agent"] is True
        assert res["next_action"] == "render_ux_prototype_and_resubmit"
        assert res["human_gate_preserved"] is True
        assert res["ux_prototype_required"] is True
        assert res["ux_prototype_action"]["tools"] == ["html_preview", "html_render"]
        assert "missing_ux_prototype" in {f["code"] for f in res["exact_failures"]}
        assert "draft_brief" in res and "draft_reminder_text" in res
        assert "html_preview" not in res["draft_reminder_text"]
        assert "html_render" not in res["draft_reminder_text"]
        assert "3 of 5" in res["draft_reminder_text"]

    client_ok = _FakeT3Client()
    store_ok = _store(tmp_path / "p-true")
    res_ok = qt.submit_brief(brief, route="HUMAN_APPROVAL", store=store_ok,
                             t3_client=client_ok, transport=tr, prototype_shown=True)
    assert res_ok["refused"] is False, res_ok
    assert [x[0] for x in client_ok.calls] == ["unsnooze", "pin", "mark_unread"]
    assert "html_preview" not in res_ok["reminder_text"]
    assert "html_render" not in res_ok["reminder_text"]
    assert res_ok["ux_prototype_action"]["tools"] == ["html_preview", "html_render"]

    # Non-UX brief without prototype_shown still passes cleanly.
    non_ux = {
        "title": "Choose internal queue retry backoff",
        "gate_type": "decision",
        "context": "Workers retry transient timeouts using a fixed delay that spikes load.",
        "options": [
            {"label": "Option 1: Exponential", "description": "Use capped exponential backoff",
             "analysis": "Reduces retry bursts but delays recovery on brief blips."},
            {"label": "Option 2: Fixed jitter", "description": "Keep fixed delay with random jitter",
             "analysis": "Predictable recovery latency but weaker burst damping."},
        ],
        "research_and_contradiction_check": (
            "No prior backoff decision applies. Benchmark across 50 jobs measured retry spikes "
            "dropping 60% under capped exponential backoff."
        ),
        "recommendation": "Option 1: Exponential, because retry bursts fall sharply.",
        "why_human": "Accepting slower recovery on brief blips is an operational risk tradeoff.",
    }
    res_non_ux = qt.submit_brief(non_ux, route="TORTOISE_LIGHT",
                                 tortoise_decision_id="1a2b39a2330-deadbeef0002",
                                 store=_store(tmp_path / "non-ux"), transport=tr)
    assert res_non_ux["refused"] is False, res_non_ux
    assert res_non_ux["ux_prototype_required"] is False


def test_4991_remind_and_lint_reminder_block_leaks_and_unconfirmed_ux(tmp_path):
    store = _store(tmp_path)
    brief = _reminder_brief_4979()
    # Unconfirmed stored UX receipt refuses remind() without prototype_shown=True,
    # yet still returns clean suggested prose and separate ux_prototype_action.
    rec = store.create({
        "receipt_id": "r-ux-unconfirmed", "state": "OPEN", "human_gate": True,
        "brief_submitted": True, "brief_text": "b", "brief": brief,
        "ux_prototype_required": True,
    })
    blocked = qt.remind(receipt_id=rec["receipt_id"], store=store)
    assert blocked["refused"] is True
    assert "missing_ux_prototype" in {f["code"] for f in blocked["exact_failures"]}
    assert blocked["ux_prototype_action"]["tools"] == ["html_preview", "html_render"]
    assert "html_preview" not in blocked["suggested"]
    assert "html_render" not in blocked["suggested"]

    allowed = qt.remind(receipt_id=rec["receipt_id"], store=store, prototype_shown=True)
    assert allowed["refused"] is False
    assert "html_preview" not in allowed["reminder"]
    assert "html_render" not in allowed["reminder"]

    # lint_reminder rejects raw developer/tool instructions leaking into visible text.
    leaked = allowed["reminder"] + "\nPrototype: show the phone-width interactive prototype inline in this thread (html_preview ~390px + html_render)."
    leak_codes = {f["code"] for f in qt.lint_reminder(leaked, brief, require_prototype=True, prototype_shown=True)}
    assert "developer_instructions_in_user_reply" in leak_codes, leak_codes
    assert qt.lint_reminder(allowed["reminder"], brief, require_prototype=True, prototype_shown=True) == []
    # Standalone lint_reminder flags missing prototype when omitted (None).
    assert any(
        f["code"] == "missing_ux_prototype"
        for f in qt.lint_reminder(allowed["reminder"], brief, require_prototype=True, prototype_shown=None)
    )
    # Standalone future-only ask without brief is flagged.
    fut_codes = {f["code"] for f in qt.lint_reminder(
        "Next week we will test the new navigation with 12 participants. Ready to pick Combine or Separate?", None
    )}
    assert "future_only_evidence" in fut_codes, fut_codes
    # Plain developer status stays quiet even if it mentions html_preview.
    assert qt.lint_reminder("Fixed html_preview bug; 799 passed", None) == []
    # Contractions and standalone future plans without brief are flagged (#4991 review round 1).
    for fut in (
        "We'll test the new navigation with 12 participants. Ready to pick Combine or Separate?",
        "We plan to test the new navigation with 12 participants. Ready to pick Combine or Separate?",
        "Next week we're running a navigation test. Ready to pick Combine or Separate?",
    ):
        fc = {f["code"] for f in qt.lint_reminder(fut, None)}
        assert "future_only_evidence" in fc, (fut, fc)
    # Non-research future follow-up in standalone ask is NOT flagged as future_only_evidence.
    follow_up_codes = {f["code"] for f in qt.lint_reminder(
        "Should Goals and Work share a tab? I recommend combining them because filters stay active. "
        "I'll update the layout once you pick.", None
    )}
    assert "future_only_evidence" not in follow_up_codes, follow_up_codes


def test_4991_review_r1_contractions_generic_overlap_morphology_mixed_and_brief_leak(tmp_path):
    # 1. Future contractions ("We'll ...", "We're going to ...") refused as future_only_evidence.
    for fut_ev in (
        "No prior tab decision was found. We'll test the new navigation with 12 participants "
        "to see whether anyone loses their place.",
        "No prior tab decision was found. We'll gather 12 navigation responses before finalizing.",
        "No prior tab decision was found. We're going to gather 12 navigation responses.",
    ):
        b = _reminder_brief_4979()
        b["research_and_contradiction_check"] = fut_ev
        b["why_human"] = "Choosing whether navigation speed matters more than filter continuity is your product tradeoff."
        c1 = _FakeT3Client()
        r1 = qt.submit_brief(b, route="HUMAN_APPROVAL",
                             store=_store(tmp_path / f"r1-{hash(fut_ev) & 0xffff}"),
                             t3_client=c1, prototype_shown=True)
        assert r1["refused"] is True and c1.calls == [], (fut_ev, r1)
        assert "future_only_evidence" in {f["code"] for f in r1["exact_failures"]}, (fut_ev, r1)

    # 2. Single generic word ("stopped work") must NOT bypass unrelated_research_evidence.
    b_gen = dict(b)
    b_gen["research_and_contradiction_check"] = (
        "No prior tab decision was found. In the warehouse audit, 9 of 12 printers stopped work "
        "during the December holiday shift."
    )
    c2 = _FakeT3Client()
    r2 = qt.submit_brief(b_gen, route="HUMAN_APPROVAL", store=_store(tmp_path / "r2"), t3_client=c2, prototype_shown=True)
    assert r2["refused"] is True and c2.calls == [], r2
    assert "unrelated_research_evidence" in {f["code"] for f in r2["exact_failures"]}, r2

    # 3. Morphological variants (merge/merging, pin/pinning, bury/buried, lose/lost) match cleanly.
    b_morph = {
        "title": "Combine the two views into one screen?",
        "gate_type": "decision",
        "context": "People lose their place while moving between views.",
        "options": [
            {"label": "Option 1: Merge", "description": "Merge the views together",
             "analysis": "Lower switch complexity but denser screen layout."},
            {"label": "Option 2: Separate", "description": "Keep two separate views",
             "analysis": "Simpler screen layout but more switching."},
        ],
        "research_and_contradiction_check": (
            "No prior layout decision applies. Usability study with 12 participants measured "
            "merging cut navigation errors by 40%."
        ),
        "recommendation": "Option 1: Merge, because switching less helps people finish.",
        "why_human": "Trading layout density against switch complexity is a UX preference.",
    }
    r3 = qt.submit_brief(b_morph, route="HUMAN_APPROVAL", store=_store(tmp_path / "r3"), prototype_shown=True)
    assert r3["refused"] is False, r3
    assert qt._normalize_topic_stem("pinning") == qt._normalize_topic_stem("pin")
    assert qt._normalize_topic_stem("buried") == qt._normalize_topic_stem("bury")
    assert qt._normalize_topic_stem("navigating") == qt._normalize_topic_stem("navigation")
    assert qt._normalize_topic_stem("lost") == qt._normalize_topic_stem("lose")

    # 4. Comma-joined completed + future clause and completed spec/observation using "will"/"expect to" PASS.
    for valid_ev in (
        "No prior tab decision applies. In the phone test, 3 of 5 people lost their place, and next week we will validate with 10 more.",
        "No prior tab decision applies. In the phone test, 3 of 5 people lost their place, and we'll validate with 10 more.",
        "No prior tab decision applies. In the phone test, 3 of 5 people lost their place, so we plan to validate with 10 more.",
        "No prior tab decision applies. Apple HIG states that more than five phone tabs will crowd 390px touch targets.",
        "No prior tab decision applies. In the phone test, 3 of 5 users said they expect to keep active filters when switching tabs.",
    ):
        bv = _reminder_brief_4979()
        bv["research_and_contradiction_check"] = valid_ev
        bv["why_human"] = "Balancing thumb reach against filter continuity is your UX tradeoff."
        rv = qt.submit_brief(bv, route="HUMAN_APPROVAL", store=_store(tmp_path / f"v-{hash(valid_ev) & 0xffff}"), prototype_shown=True)
        assert rv["refused"] is False, (valid_ev, rv)

    # 5. Raw developer/tool instructions inside brief prose are refused by lint_brief without pinning.
    b_leak = _reminder_brief_4979()
    b_leak["context"] = "Switching tabs resets the active filter. Run html_preview and html_render before deciding."
    c5 = _FakeT3Client()
    r5 = qt.submit_brief(b_leak, route="HUMAN_APPROVAL", store=_store(tmp_path / "r5"), t3_client=c5, prototype_shown=True)
    assert r5["refused"] is True and c5.calls == [], r5
    assert r5["human_gate_preserved"] is True and r5["return_to_agent"] is True
    assert "developer_instructions_in_user_reply" in {f["code"] for f in r5["exact_failures"]}, r5


def test_4991_review_r2_passive_future_and_prior_check_adjacency(tmp_path):
    # Passive/attributive future plans are prospective, not completed findings (#4991 item 2).
    for idx, future_ev in enumerate((
        "No prior tab decision applies. A navigation study with 12 participants is planned "
        "for January to measure lost place.",
        "No prior tab decision applies. A navigation study with 12 participants is scheduled "
        "for Q1 to measure lost place.",
    )):
        b = _reminder_brief_4979()
        b["research_and_contradiction_check"] = future_ev
        b["why_human"] = ("Choosing whether navigation speed matters more than filter "
                          "continuity is your product tradeoff.")
        ev = qt.evaluate_research_substance(future_ev, b)
        assert ev["future_only"] is True and ev["has_completed_evidence"] is False, (future_ev, ev)
        c = _FakeT3Client()
        r = qt.submit_brief(b, route="HUMAN_APPROVAL", store=_store(tmp_path / f"pf-{idx}"),
                            t3_client=c, prototype_shown=True)
        assert r["refused"] is True and c.calls == [], r
        assert "future_only_evidence" in {f["code"] for f in r["exact_failures"]}, r

    # Prior-decision target and outcome in adjacent clauses counts again (no same-clause
    # regression), while a prospective prior-decision check still does not count.
    ok_ev = ("Checked prior decisions. None apply. In the phone test, 3 of 5 people lost "
             "their place when switching tabs.")
    ev = qt.evaluate_research_substance(ok_ev, _reminder_brief_4979())
    assert ev["has_prior_decision_check"] is True and ev["has_checkable_evidence"] is True, ev
    b_ok = _reminder_brief_4979()
    b_ok["research_and_contradiction_check"] = ok_ev
    b_ok["why_human"] = "Balancing thumb reach against filter continuity is your UX tradeoff."
    r_ok = qt.submit_brief(b_ok, route="HUMAN_APPROVAL", store=_store(tmp_path / "ok"),
                           t3_client=_FakeT3Client(), prototype_shown=True)
    assert r_ok["refused"] is False, r_ok
    bad = qt.evaluate_research_substance(
        "Next week we will check prior decisions. In the phone test, 3 of 5 people lost their place.",
        _reminder_brief_4979(),
    )
    assert bad["has_prior_decision_check"] is False, bad


def test_4991_review_r2_round2_future_phrasings_relevance_and_leak(tmp_path):
    # Present/progressive future phrasings for a planned study must still be prospective.
    for future_ev in (
        "No prior tab decision applies. A navigation study with 12 participants runs in January to measure lost place.",
        "No prior tab decision applies. A navigation study with 12 participants is due in January.",
        "No prior tab decision applies. A navigation study is pending for January to measure lost place.",
        "No prior tab decision applies. A navigation study is underway in January.",
        "No prior tab decision applies. We are launching a study with 12 participants in January to measure lost place.",
    ):
        ev = qt.evaluate_research_substance(future_ev, _reminder_brief_4979())
        assert ev["future_only"] is True and ev["has_completed_evidence"] is False, (future_ev, ev)
    b_fut = _reminder_brief_4979()
    b_fut["research_and_contradiction_check"] = (
        "No prior tab decision applies. A navigation study with 12 participants runs in January to measure lost place."
    )
    b_fut["why_human"] = "Choosing whether navigation speed matters more than filter continuity is your product tradeoff."
    c_fut = _FakeT3Client()
    r_fut = qt.submit_brief(b_fut, route="HUMAN_APPROVAL", store=_store(tmp_path / "fut"),
                            t3_client=c_fut, prototype_shown=True)
    assert r_fut["refused"] is True and c_fut.calls == [], r_fut
    assert "future_only_evidence" in {f["code"] for f in r_fut["exact_failures"]}, r_fut

    # An adjacent clause only supplies the outcome when it is an outcome-led reply to the check.
    assert qt.evaluate_research_substance(
        "Checked prior decisions. The phone test found 3 of 5 people lost their place when switching tabs.",
        _reminder_brief_4979(),
    )["has_prior_decision_check"] is False

    # A completed audit that mentions when it was planned is a finding, not a future plan.
    past_ev = ("No prior tab decision applies. The December navigation audit was planned in November "
               "and found 3 of 5 people lost their place when switching tabs.")
    ev_past = qt.evaluate_research_substance(past_ev, _reminder_brief_4979())
    assert ev_past["future_only"] is False and ev_past["has_completed_evidence"] is True, ev_past

    # A UX standard + audit is relevant to a UX brief even without literal stem overlap; a
    # generic-only brief cannot fail open on unrelated evidence.
    b_hig = _reminder_brief_4979()
    b_hig["research_and_contradiction_check"] = (
        "No prior tab decision applies. Apple HIG requires 44px touch targets; in the audit "
        "3 of 5 users hit the wrong control."
    )
    b_hig["why_human"] = "Balancing thumb reach against filter continuity is your UX tradeoff."
    r_hig = qt.submit_brief(b_hig, route="HUMAN_APPROVAL", store=_store(tmp_path / "hig"),
                            t3_client=_FakeT3Client(), prototype_shown=True)
    assert r_hig["refused"] is False, r_hig
    generic_brief = {
        "title": "Choose an option", "context": "Make a choice about the change",
        "why_human": "This is your choice",
        "options": [{"label": "Option 1", "description": "Do it"},
                    {"label": "Option 2", "description": "Do the other"}],
    }
    assert qt.evaluate_research_substance(
        "No prior decision found. In the warehouse audit, 9 of 12 printers ran out of toner during December.",
        generic_brief,
    )["has_relevant_evidence"] is False

    # A RESEARCH: declaration line cannot smuggle raw tool instructions into visible output.
    b_leak = _reminder_brief_4979()
    b_leak["research_and_contradiction_check"] = (
        "No prior tab decision applies. In the phone test, 3 of 5 people lost their place when switching tabs.\n"
        "RESEARCH: run html_preview ~390px then html_render inline before asking."
    )
    b_leak["why_human"] = "Balancing thumb reach against filter continuity is your UX tradeoff."
    c_leak = _FakeT3Client()
    r_leak = qt.submit_brief(b_leak, route="HUMAN_APPROVAL", store=_store(tmp_path / "leak"),
                             t3_client=c_leak, prototype_shown=True)
    assert r_leak["refused"] is True and c_leak.calls == [], r_leak
    assert "developer_instructions_in_user_reply" in {f["code"] for f in r_leak["exact_failures"]}, r_leak
    assert any(
        f["code"] == "developer_instructions_in_user_reply"
        for f in qt.lint_reminder(b_leak["research_and_contradiction_check"], b_leak)
    )


def test_4991_review_r2_round3_future_tense_adjacency_and_ux_relevance(tmp_path):
    # Unenumerated future phrasings (future passive, present+window, expect-to) stay prospective.
    future_cases = (
        "No prior tab decision applies. The navigation study will be completed in January in the phone test.",
        "No prior tab decision applies. The navigation study will finish in January in the phone test.",
        "No prior tab decision applies. The navigation study completes in January in the phone test.",
        "No prior tab decision applies. We expect the navigation study to conclude in January in the phone test.",
        "No prior tab decision applies. The navigation study is scheduled for Q1 and will be completed in the phone test.",
        "No prior tab decision applies. A navigation study is planned for January and results will be reported in February in the phone test.",
    )
    for future_ev in future_cases:
        ev = qt.evaluate_research_substance(future_ev, _reminder_brief_4979())
        assert ev["future_only"] is True and ev["has_completed_evidence"] is False, (future_ev, ev)
    b_fut = _reminder_brief_4979()
    b_fut["research_and_contradiction_check"] = future_cases[0]
    b_fut["why_human"] = "Choosing whether navigation speed matters more than filter continuity is your product tradeoff."
    c_fut = _FakeT3Client()
    r_fut = qt.submit_brief(b_fut, route="HUMAN_APPROVAL", store=_store(tmp_path / "fut"),
                            t3_client=c_fut, prototype_shown=True)
    assert r_fut["refused"] is True and c_fut.calls == [], r_fut
    assert "future_only_evidence" in {f["code"] for f in r_fut["exact_failures"]}, r_fut

    # Completed audits that mention a past plan or share a sentence with a future step still pass.
    for done_ev in (
        "No prior tab decision applies. The December navigation audit was planned in November and cut lost-place errors by 40% in the phone test.",
        "No prior tab decision applies. In the phone test, 3 of 5 people lost their place, and we are launching a study in January to validate.",
    ):
        ev = qt.evaluate_research_substance(done_ev, _reminder_brief_4979())
        assert ev["future_only"] is False and ev["has_completed_evidence"] is True, (done_ev, ev)

    # An adjacent outcome-led clause counts; an evidence sentence with a pronoun does not.
    assert qt.evaluate_research_substance(
        "Checked prior decisions. It found 3 of 5 people lost their place when switching tabs.",
        _reminder_brief_4979(),
    )["has_prior_decision_check"] is False
    assert qt.evaluate_research_substance(
        "Checked prior decisions. None apply. In the phone test, 3 of 5 people lost their place when switching tabs.",
        _reminder_brief_4979(),
    )["has_prior_decision_check"] is True

    # UX-standard evidence is relevant only when the finding itself is about a UX surface.
    b_hig = _reminder_brief_4979()
    b_hig["research_and_contradiction_check"] = (
        "No prior tab decision applies. Apple HIG requires 44px touch targets; in the audit "
        "3 of 5 users hit the wrong control."
    )
    assert qt.evaluate_research_substance(
        b_hig["research_and_contradiction_check"], b_hig
    )["has_relevant_evidence"] is True
    b_hig_bad = _reminder_brief_4979()
    b_hig_bad["research_and_contradiction_check"] = (
        "No prior tab decision applies. Apple HIG requires 44px touch targets; in the warehouse "
        "audit 9 of 12 printers ran out of toner during the December holiday shift."
    )
    assert qt.evaluate_research_substance(
        b_hig_bad["research_and_contradiction_check"], b_hig_bad
    )["has_relevant_evidence"] is False


def test_4991_review_r4_structural_realis_and_ux_evidence(tmp_path):
    # 1. Past-passive future plans refuse without pinning (future_only_evidence).
    for idx, future_ev in enumerate((
        "No prior tab decision applies. A navigation study with 12 participants was scheduled for Q1 to measure lost place.",
        "No prior tab decision applies. A navigation study with 12 participants was planned for January to measure lost place.",
        "No prior tab decision applies. A navigation study with 12 participants was proposed for January to measure lost place.",
        "No prior tab decision applies. A navigation study with 12 participants is expected to conclude in January.",
        "No prior tab decision applies. 12 phone navigation participants and 2 facilitators will test tabs next week.",
        "No prior tab decision applies. A navigation study with 12 participants and we will test next week.",
    )):
        b = _reminder_brief_4979()
        b["research_and_contradiction_check"] = future_ev
        b["why_human"] = "Choosing whether navigation speed matters more than filter continuity is your product tradeoff."
        c = _FakeT3Client()
        r = qt.submit_brief(b, route="HUMAN_APPROVAL", store=_store(tmp_path / f"r4-fut-{idx}"),
                            t3_client=c, prototype_shown=True)
        assert r["refused"] is True and c.calls == [], (future_ev, r)
        assert "future_only_evidence" in {f["code"] for f in r["exact_failures"]}, (future_ev, r)

    # 2. Completed audits with adverb/past-perfect plan background, past-tense aim, report noun,
    # and past-tense "was expected" all pass cleanly.
    rep_ev = "No prior tab decision applies. The navigation audit report in #123 shows 3 of 5 people lost their place in the phone test."
    rep_res = qt.evaluate_research_substance(rep_ev, _reminder_brief_4979())
    assert rep_res["future_only"] is False and rep_res["has_completed_evidence"] is True, rep_res
    for idx, done_ev in enumerate((
        "No prior tab decision applies. The December navigation audit was initially planned in November and found 3 of 5 people lost their place in the phone test.",
        "No prior tab decision applies. The December navigation audit had been planned in November and found 3 of 5 people lost their place in the phone test.",
        "No prior tab decision applies. The December navigation audit aimed to check tab switching and found 3 of 5 people lost their place in the phone test.",
        "No prior tab decision applies. The navigation audit report (December tab study) shows 3 of 5 people lost their place in the phone test.",
        "No prior tab decision applies. In the phone test, 3 of 5 people lost their place, which was expected with nested tabs.",
    )):
        b = _reminder_brief_4979()
        b["research_and_contradiction_check"] = done_ev
        b["why_human"] = "Balancing thumb reach against filter continuity is your UX tradeoff."
        c = _FakeT3Client()
        r = qt.submit_brief(b, route="HUMAN_APPROVAL", store=_store(tmp_path / f"r4-done-{idx}"),
                            t3_client=c, prototype_shown=True)
        assert r["refused"] is False, (done_ev, r)

    # 3. Coordinated future + unrelated finding refuses with unrelated_research_evidence
    # (future topic words cannot poison relevance).
    b_poison = _reminder_brief_4979()
    b_poison["research_and_contradiction_check"] = (
        "No prior tab decision applies. Next week we will test phone tabs and the warehouse "
        "audit found 9 of 12 printers ran out of toner."
    )
    b_poison["why_human"] = "Choosing whether navigation speed matters more than filter continuity is your product tradeoff."
    c_poison = _FakeT3Client()
    r_poison = qt.submit_brief(b_poison, route="HUMAN_APPROVAL", store=_store(tmp_path / "r4-poison"),
                               t3_client=c_poison, prototype_shown=True)
    assert r_poison["refused"] is True and c_poison.calls == [], r_poison
    assert "unrelated_research_evidence" in {f["code"] for f in r_poison["exact_failures"]}, r_poison

    # 4. WCAG + prototype test UX finding passes cleanly.
    b_wcag = _reminder_brief_4979()
    b_wcag["research_and_contradiction_check"] = (
        "No prior tab decision applies. WCAG 2.2 requires 4.5:1 contrast; in our prototype "
        "test 8 of 12 users misread the price."
    )
    b_wcag["why_human"] = "Balancing contrast clarity against visual density is your UX tradeoff."
    r_wcag = qt.submit_brief(b_wcag, route="HUMAN_APPROVAL", store=_store(tmp_path / "r4-wcag"),
                             t3_client=_FakeT3Client(), prototype_shown=True)
    assert r_wcag["refused"] is False, r_wcag

    # 5. Adjacent decision outcome with matched / did not passes.
    for adj_ev in (
        "Checked prior decisions. They matched our tab design. In the phone test, 3 of 5 people lost their place.",
        "Checked prior decisions. They did not apply. In the phone test, 3 of 5 people lost their place.",
    ):
        assert qt.evaluate_research_substance(adj_ev, _reminder_brief_4979())["has_prior_decision_check"] is True, adj_ev


# #5041 — synthetic decision-argument view, independent of the caller's citation.
def _citation(**changes):
    return dict({
        "decision_id": "1a294e94198-1c6a5c82d098", "option_id": "chosen", "reason_id": "why",
        "outcome": "Require document corroboration",
        "rationale": "Documents establish independent provenance for session items.",
        "assumptions": "Session evidence now has independent provenance from multiple sources.",
        "opposing_evidence": {},
    }, **changes)


def _view():
    live = {"status": "live", "is_terminal": False, "is_draft": False}
    return {
        "projection_status": {"healthy": True, "partial_cache": False, "cache_degraded": False},
        "decision": dict(live, id="1a294e94198-1c6a5c82d098", layer="Event", kind="decision",
                         ended_at="2026-12-10T12:00:00Z", is_concluded=True, selected=["chosen"]),
        "options": [dict(live, id="chosen", participation_role="selected",
                         title="Require document corroboration")],
        "nodes": [dict(live, id="why", layer="Point", kind="statement",
                       title="Documents establish independent provenance for session items.")],
        "edges": [{"from_id": "why", "to_id": "chosen", "mechanism": "IMPL",
                   "direction": "->", "edge_class": "argument"}],
    }


def _binding_brief():
    return {
        "tortoise_decision_id": "pending",
        "title": "Should onboarding accept session items without documents?",
        "gate_type": "decision",
        "context": "The document threshold delays onboarding for new teams.",
        "options": [
            {"label": "Keep documents", "analysis": "Independent proof slows down onboarding."},
            {"label": "Allow sessions", "analysis": "Faster onboarding needs tighter verification."},
        ],
        "research_and_contradiction_check": (
            "The prior decision required document corroboration to establish independent provenance. "
            "In 40 trials, session items cut onboarding time by 45%."
        ),
        "recommendation": "Allow sessions because multiple sources protect provenance.",
        "why_human": "Balancing faster onboarding against independent proof is a product tradeoff.",
    }


@pytest.mark.parametrize("route,gate,claim", [
    ("HUMAN_APPROVAL", "decision", "An issue says the prior decision requires documents."),
    ("HUMAN_APPROVAL", "decision", "The prior policies required blue tabs."),
    ("HUMAN_APPROVAL", "decision", "The prior guidance required blue tabs."),
    ("HUMAN_APPROVAL", "approval", "The prior decision 1a294e94198-1c6a5c82d098 applies."),
    ("HUMAN_APPROVAL", "reopen", "No prior decision applies."),
    ("TORTOISE_DECIDE_REVISIT", "decision", "No prior decision applies."),
    ("HUMAN_APPROVAL", "decision", "Checked prior decisions. They require documents."),
    ("HUMAN_APPROVAL", "decision", "No prior decision applies. The prior policy requires proof."),
    ("HUMAN_APPROVAL", "decision", "No prior decision applies. Issue #123 is binding."),
    ("HUMAN_APPROVAL", "decision", "No prior decision applies. Follow 1a294e94198-1c6a5c82d098."),
    ("HUMAN_APPROVAL", "decision", "Tortoise lookup failed. No prior decision applies."),
])
def test_5041_direct_submission_cannot_assert_unverified_authority(tmp_path, route, gate, claim):
    brief = dict(_binding_brief(), gate_type=gate, tortoise_decision_id="pending",
                 research_and_contradiction_check=claim + " In 40 trials, session items cut onboarding time by 45%.")
    client = _FakeT3Client()
    store = _store(tmp_path)
    result = qt.submit_brief(brief, route=route, store=store, t3_client=client, prototype_shown=True)
    assert result["refused"] and result["human_gate_preserved"] and result["return_to_agent"]
    assert any(f["code"].startswith("prior_decision_") for f in result["exact_failures"])
    assert not client.calls and not qt.open_human_gate_receipts(store)


@pytest.mark.parametrize("field", ["text", "id", "key", "title"])
def test_5041_option_alias_cannot_carry_unsupported_claim(tmp_path, field):
    brief = _reminder_brief_4979()
    option = brief["options"][0]
    option.pop("description" if field == "text" else "label")
    option[field] = "The prior decision requires combined tabs."
    client = _FakeT3Client()
    result = qt.submit_brief(brief, route="HUMAN_APPROVAL", store=_store(tmp_path),
                             t3_client=client, prototype_shown=True)
    assert result["refused"] and any(f["code"] == "prior_decision_unverified"
                                     for f in result["exact_failures"])
    assert not client.calls


@pytest.mark.parametrize("part,changes", [
    ("decision", {"id": "another"}), ("decision", {"kind": "review"}),
    ("decision", {"status": "superseded"}), ("decision", {"ended_at": None}),
    ("decision", {"is_concluded": False}), ("decision", {"selected": []}),
    ("decision", {"selected": ["other"]}), ("options", {"status": "draft"}),
    ("options", {"participation_role": "considered"}), ("nodes", {"is_terminal": True}),
    ("nodes", {"title": "A different reason"}), ("nodes", {"status": "deprecated"}),
    ("edges", {"from_id": "other"}), ("edges", {"to_id": "rejected"}),
    ("edges", {"direction": "<-"}), ("edges", {"mechanism": "NAND"}),
    ("edges", {"edge_class": "structural"}), ("projection_status", {"healthy": False}),
    ("projection_status", {"partial_cache": True}), ("projection_status", {"cache_degraded": True}),
])
def test_5041_graph_must_prove_claim(tmp_path, monkeypatch, part, changes):
    view = _view()
    row = view[part]
    (row[0] if isinstance(row, list) else row).update(changes)
    monkeypatch.setattr(qt, "_read_prior_decision", lambda did: view)
    result = qt.submit_brief(_binding_brief(), prior_decision=_citation(), route="HUMAN_APPROVAL",
                             store=_store(tmp_path), prototype_shown=True, t3_client=_FakeT3Client())
    assert result["refused"] and result["next_action"] == "research_and_resubmit"
    assert any(f["code"].startswith("prior_decision_") for f in result["exact_failures"])


def test_5041_triage_refuses_unverified_conflict_even_on_auto_path(tmp_path):
    for text in ("Should I continue?", "The prior decision requires document corroboration.",
                 "The owner decided to require documents.", "Issue #123 is binding."):
        r = qt.triage(text, has_recorded_decision_conflict=text.startswith("Should"),
                      store=_store(tmp_path), transport=_transport_for({}))
        assert r["refused"] and r["route"] == "RESEARCH_SOTA" and not r.get("receipt_id")


@pytest.mark.parametrize("objects", [False, True])
def test_5041_unlabeled_alternatives_have_no_synthetic_references(tmp_path, monkeypatch, objects):
    monkeypatch.setattr(qt, "_read_prior_decision", lambda did: _view())
    options = ["Keep document corroboration for every incoming session item to preserve provenance.",
               "Accept session items with multiple independent sources to speed onboarding."]
    if objects:
        options = [{"description": option} for option in options]
    result = qt.submit_brief(dict(_binding_brief(), options=options), prior_decision=_citation(),
                             route="HUMAN_APPROVAL", store=_store(tmp_path),
                             prototype_shown=True, t3_client=_FakeT3Client())
    assert not result["refused"], result.get("exact_failures")


@pytest.mark.parametrize("field", [
    "pending", "context", "research", "adjacent", "approved", "binding", "intro", "both",
])
def test_5041_unrelated_prior_in_displayed_prose(tmp_path, monkeypatch, field):
    monkeypatch.setattr(qt, "_read_prior_decision", lambda did: _view())
    claim = "The prior decision required blue tabs for better navigation."
    if field == "adjacent":
        claim = "Checked prior decisions. They required blue tabs for better navigation."
    if field == "pending":
        brief = dict(_reminder_brief_4979(), tortoise_decision_id=claim)
    elif field in ("context", "approved", "binding", "intro", "both"):
        context = {"context": "The owner decided to use blue tabs.",
                   "approved": "The owner approved blue tabs for navigation.",
                   "intro": "After reviewing document corroboration, the owner decided to use blue tabs.",
                   "both": "The prior decision on document corroboration is binding. It required blue tabs for navigation.",
                   "binding": "The choice of blue tabs for navigation is binding."}
        brief = dict(_binding_brief(), prior_decision=_citation(), context=context[field])
    else:
        brief = dict(_binding_brief(), prior_decision=_citation(),
                     research_and_contradiction_check=claim + " In 40 trials, session items cut onboarding time by 45%.")
    client = _FakeT3Client()
    result = qt.submit_brief(brief, route="HUMAN_APPROVAL", store=_store(tmp_path),
                             prototype_shown=True, t3_client=client)
    assert result["refused"] and any(f["code"] == "prior_decision_unverified"
                                     for f in result["exact_failures"])
    assert not client.calls


_UNSUPPORTED_CLAIMS = [
    "The prior decision approved blue tabs for navigation.",
    "The prior decision on document corroboration approved blue tabs for navigation.",
    "The prior decision required document corroboration. It approved blue tabs for navigation.",
    "The prior decision required document corroboration. It still applies. It approved blue tabs.",
    "The prior decision required document corroboration. It approved independent provenance. It approved blue tabs.",
    "The prior decision required document corroboration. It still applies to blue tabs.",
    "The prior decision approved document corroboration and approved blue tabs.",
    "The prior decision required document corroboration, approved blue tabs, and required independent provenance.",
    "The prior decision required document corroboration then approved blue tabs.",
    "The owner approved blue tabs, required document corroboration.",
    "The owner approved blue tabs, and independent provenance is binding.",
    "The owner approved document corroboration and blue tabs are binding.",
    "The prior decision required document corroboration; approved blue tabs.",
    "The decision log requires document corroboration and governs blue tabs.",
    "The decision log on document corroboration governs blue tabs.",
    "The prior decision required document corroboration. It approved blue tabs and the owner approved independent provenance.",
    "The prior decision required document corroboration. It approved blue tabs, per the decision log.",
    "The prior decision required document corroboration. Approved blue tabs and the owner approved independent provenance.",
    "The prior decision required document corroboration. Approved blue tabs.",
    "The owner\napproved blue tabs for navigation.",
    "The owner previously\nchose blue tabs for navigation.",
    "Blue tabs for navigation are\nstill binding.",
    "The prior\ndecision required blue tabs for navigation.",
    "The owner approved document corroboration. It required blue tabs for navigation.",
    "The prior decision required document corroboration. It required blue tabs for navigation.",
    "The owner approved document corroboration. It\nrequired blue tabs for navigation.",
    "The owner approved document corroboration\nIt required blue tabs for navigation.",
    "The owner approved blue tabs and we chose document corroboration.",
    "Document corroboration is binding\nIt required blue tabs for navigation.",
]

@pytest.mark.parametrize("message", [
    "Tortoise lookup failed.", "Tortoise lookup\nfailed.", "Tortoise lookup timed\nout.",
    "Unable to\nreach Tortoise.", "Tortoise lookup\r\nunavailable.",
])
def test_5041_lookup_failure_survives_wrap(tmp_path, message):
    brief = _reminder_brief_4979()
    brief["research_and_contradiction_check"] = message + " " + brief["research_and_contradiction_check"]
    store, client = _store(tmp_path), _FakeT3Client()
    submitted = qt.submit_brief(brief, store=store, route="HUMAN_APPROVAL",
                                prototype_shown=True, t3_client=client)
    triaged = qt.triage(brief["title"], context_summary=brief["research_and_contradiction_check"],
                        store=store, transport=_transport_for({}))
    for result in (submitted, triaged):
        assert result.get("refused") and not result.get("receipt_id")
        assert any(f["code"] == "prior_decision_unavailable" for f in result["exact_failures"])
    assert not client.calls


@pytest.mark.parametrize("claim", [
    "Checked prior decisions. None apply. They approved blue tabs.",
    "No prior decision applies. It approved blue tabs.",
    "No prior decision applies; approved blue tabs.",
    "The decision log governs blue tabs.",
    "No prior decision applies, but the decision record requires blue tabs.",
    "No prior decision applies, but the Tortoise graph requires blue tabs.",
    "No prior decision applies, but the Tortoise record requires blue tabs.",
    "No prior decision applies, but the decision history requires blue tabs.",
    "No prior decision applies, but the decision log governs blue tabs.",
])
def test_5041_no_match_cannot_authorize_a_choice(tmp_path, claim):
    brief = _reminder_brief_4979()
    brief["research_and_contradiction_check"] = claim + " In the phone test, 3 of 5 people lost their place when switching tabs."
    store, client = _store(tmp_path), _FakeT3Client()
    submitted = qt.submit_brief(brief, store=store, route="HUMAN_APPROVAL",
                                prototype_shown=True, t3_client=client)
    triaged = qt.triage(brief["title"], context_summary=claim,
                        store=store, transport=_transport_for({}))
    for result in (submitted, triaged):
        assert result.get("refused") and not result.get("receipt_id")
        assert any(f["code"] == "prior_decision_unverified" for f in result["exact_failures"])
    assert not client.calls


@pytest.mark.parametrize("source", [
    "Tortoise record", "Tortoise graph", "decision record", "decision log", "decision history",
])
@pytest.mark.parametrize("cited", [False, True])
def test_5041_record_directives_need_relevant_proof(tmp_path, monkeypatch, source, cited):
    monkeypatch.setattr(qt, "_read_prior_decision", lambda did: _view())
    claim = f"The {source} requires blue tabs for navigation."
    prior = _citation() if cited else None
    brief = _binding_brief() if cited else _reminder_brief_4979()
    brief["context"] = claim
    store, client = _store(tmp_path), _FakeT3Client()
    submitted = qt.submit_brief(brief, prior_decision=prior, store=store, route="HUMAN_APPROVAL",
                                prototype_shown=True, t3_client=client)
    triaged = qt.triage(brief["title"], context_summary=claim, prior_decision=prior,
                        store=store, transport=_transport_for({}))
    for result in (submitted, triaged):
        assert result.get("refused") and not result.get("receipt_id")
        assert any(f["code"] == "prior_decision_unverified" for f in result["exact_failures"])
    assert not client.calls


@pytest.mark.parametrize("noun", ["policy", "policies", "guidance", "directives", "agreements"])
def test_5041_uncited_prior_directive(tmp_path, noun):
    claim = f"The prior {noun} required blue tabs."
    store, client = _store(tmp_path), _FakeT3Client()
    submitted = qt.submit_brief(dict(_reminder_brief_4979(), context=claim), store=store,
                                route="HUMAN_APPROVAL", prototype_shown=True, t3_client=client)
    triaged = qt.triage("Allow blue tabs?", context_summary=claim,
                        store=store, transport=_transport_for({}))
    for result in (submitted, triaged):
        assert result["refused"] and not result.get("receipt_id")
        assert any(f["code"] == "prior_decision_unverified" for f in result["exact_failures"])
    assert not client.calls


@pytest.mark.parametrize("verb", [
    "decided", "chose", "approved", "ruled", "requires", "allows", "permits", "forbids",
    "blocks", "governs", "governed", "established", "settled", "supersedes", "overrides",
    "contradicts", "reopens", "matches", "applies to", "challenged", "changed", "conflicts with",
])
def test_5041_each_decision_predicate_needs_its_own_object(monkeypatch, verb):
    monkeypatch.setattr(qt, "_read_prior_decision", lambda did: _view())
    for prefix in ("The decision log on document corroboration",
                   "The decision log requires document corroboration and",
                   "The decision log requires document corroboration. It"):
        claim = f"{prefix} {verb} blue tabs."
        failure = qt._prior_decision_failure(_citation(), required=False, fields=[claim],
                                             subject={"document", "corroboration"})
        assert failure and failure["code"] == "prior_decision_unverified", claim


@pytest.mark.parametrize("suffix", [
    " and the owner approved independent provenance.",
    ", per the decision log.",
    " and the Tortoise record requires document corroboration.",
])
def test_5041_later_source_preserves_each_linked_claim(monkeypatch, suffix):
    monkeypatch.setattr(qt, "_read_prior_decision", lambda did: _view())
    for subject in ("It", "They", "This", "That", "These", "Those", ""):
        for verb in ("approved", "required", "governed", "allowed", "forbids"):
            claim = f"The prior decision required document corroboration. {subject} {verb} blue tabs{suffix}"
            failure = qt._prior_decision_failure(_citation(), required=False, fields=[claim],
                                                 subject={"document", "corroboration"})
            assert failure and failure["code"] == "prior_decision_unverified", claim


@pytest.mark.parametrize("claim", _UNSUPPORTED_CLAIMS)
def test_5041_line_wrap_invariance(monkeypatch, claim):
    monkeypatch.setattr(qt, "_read_prior_decision", lambda did: _view())
    for i, char in enumerate(claim):
        if char == " ":
            wrapped = claim[:i] + "\n" + claim[i+1:]
            failure = qt._prior_decision_failure(_citation(), required=False, fields=[wrapped],
                                                 subject={"document", "corroboration"})
            assert failure and failure["code"] == "prior_decision_unverified", wrapped


@pytest.mark.parametrize("claim", _UNSUPPORTED_CLAIMS + [
    "The prior decision on document corroboration\napproved blue tabs.",
    "The prior decision on document corroboration approved\nblue tabs.",
    "The prior decision required document corroboration and\napproved blue tabs.",
])
def test_5041_each_claim_needs_its_own_support(tmp_path, monkeypatch, claim):
    monkeypatch.setattr(qt, "_read_prior_decision", lambda did: _view())
    store, client = _store(tmp_path), _FakeT3Client()
    submitted = qt.submit_brief(dict(_binding_brief(), context=claim), prior_decision=_citation(),
                                route="HUMAN_APPROVAL", store=store, prototype_shown=True,
                                t3_client=client)
    triaged = qt.triage("Require document corroboration?", context_summary=claim,
                        prior_decision=_citation(), store=store, transport=_transport_for({}))
    for result in (submitted, triaged):
        assert result["refused"] and not result.get("receipt_id")
        assert any(f["code"] == "prior_decision_unverified" for f in result["exact_failures"])
    assert not client.calls and not qt.open_human_gate_receipts(store)


@pytest.mark.parametrize("field", ["label", "description"])
def test_5041_option_claim_cannot_borrow_its_consequence(tmp_path, monkeypatch, field):
    monkeypatch.setattr(qt, "_read_prior_decision", lambda did: _view())
    brief = _binding_brief()
    brief["options"][0].update({field: "The owner approved blue tabs",
                                "analysis": "Document corroboration would protect provenance."})
    client = _FakeT3Client()
    result = qt.submit_brief(brief, prior_decision=_citation(), route="HUMAN_APPROVAL",
                             store=_store(tmp_path), prototype_shown=True, t3_client=client)
    assert result["refused"] and any(f["code"] == "prior_decision_unverified"
                                     for f in result["exact_failures"])
    assert not client.calls


@pytest.mark.parametrize("context", [
    "The owner\napproved document corroboration. It required independent provenance.",
    "The prior decision required document corroboration. It still applies.",
    "The prior decision approved document corroboration. It approved independent provenance.",
    "The owner decided to require document corroboration.",
    "The prior decision required document corroboration, approved independent provenance.",
    "The owner chose Require document corroboration.",
])
def test_5041_wrapped_and_adjacent_supported_claims(tmp_path, monkeypatch, context):
    monkeypatch.setattr(qt, "_read_prior_decision", lambda did: _view())
    triaged = qt.triage("Require document corroboration?", context_summary=context,
                        prior_decision=_citation(), store=_store(tmp_path), transport=_transport_for({}))
    assert not triaged.get("refused"), triaged.get("exact_failures")
    result = qt.submit_brief(dict(_binding_brief(), context=context), prior_decision=_citation(),
                             route="HUMAN_APPROVAL", store=_store(tmp_path),
                             prototype_shown=True, t3_client=_FakeT3Client())
    assert not result["refused"], result.get("exact_failures")


@pytest.mark.parametrize("strategic", [False, True])
def test_5041_degraded_verified_conflict(tmp_path, monkeypatch, strategic):
    monkeypatch.setattr(qt, "_read_prior_decision", lambda did: _view())
    store = _store(tmp_path)
    first = qt.triage("Require document corroboration?", prior_decision=_citation(),
                      has_recorded_decision_conflict=True, strategic_reweight=strategic, store=store)
    assert first["degraded"] and first["banner"] == qt.DEGRADED_BANNER
    assert first["route"] == first["required_workflow"] == "TORTOISE_DECIDE_REVISIT"
    assert first["human_gate"] is strategic and first["gate_type"] == ("reopen" if strategic else None)
    assert store.get(first["receipt_id"])["human_gate"] is strategic
    submitted = qt.submit_brief(dict(_binding_brief(), gate_type="reopen"), store=store,
                                receipt_id=first["receipt_id"], t3_client=_FakeT3Client(),
                                prototype_shown=True)
    assert not submitted["refused"] and submitted["human_gate"]


@pytest.mark.parametrize("truncated", [False, True])
def test_5041_unavailable_is_not_absence(tmp_path, monkeypatch, truncated):
    def offline(did):
        if truncated:
            from http.client import IncompleteRead
            raise IncompleteRead(b"private details")
        raise OSError("private details")
    monkeypatch.setattr(qt, "_read_prior_decision", offline)
    r = qt.triage("Change document copy?", prior_decision=_citation(), touched_files=["website/pricing.md"],
                  store=_store(tmp_path), has_recorded_decision_conflict=True)
    assert r["refused"] and r["human_gate"] and r["route"] == "HUMAN_APPROVAL"
    assert r["exact_failures"][0]["code"] == "prior_decision_unavailable"
    assert "private details" not in str(r)
    plain = qt.submit_brief(_reminder_brief_4979(), route="HUMAN_APPROVAL", prototype_shown=True,
                            store=_store(tmp_path), t3_client=_FakeT3Client())
    assert not plain["refused"]


@pytest.mark.parametrize("target", ["chosen", "why"])
def test_5041_assessment_and_opposition(tmp_path, monkeypatch, target):
    view = _view()
    monkeypatch.setattr(qt, "_read_prior_decision", lambda did: view)
    def submit(citation, brief=None):
        return qt.submit_brief(brief or _binding_brief(), prior_decision=citation, route="HUMAN_APPROVAL",
                               store=_store(tmp_path), prototype_shown=True, t3_client=_FakeT3Client())
    assert not submit(_citation())["refused"]
    for bad in ("checked", "The monthly shipment of pencils arrived before sundown."):
        assert submit(_citation(assumptions=bad))["exact_failures"][0]["code"] == "prior_decision_unverified"
    assert submit(_citation(outcome="Allow anything"))["refused"]
    tabs = dict(_reminder_brief_4979(), why_human="Balancing thumb reach against filter continuity is your UX tradeoff.",
                research_and_contradiction_check="The prior decision required separate tabs for direct access. "
                "In the phone test, 3 of 5 people lost their place when switching tabs.")
    assert submit(_citation(), tabs)["exact_failures"][0]["code"] == "prior_decision_unverified"
    # A hidden fallback label must not make an unrelated selection applicable.
    tabs["options"][0]["id"] = "document"
    client = _FakeT3Client()
    unrelated = qt.submit_brief(tabs, prior_decision=_citation(), route="HUMAN_APPROVAL",
                                store=_store(tmp_path), prototype_shown=True, t3_client=client)
    assert unrelated["refused"] and unrelated["exact_failures"][0]["code"] == "prior_decision_unverified"
    assert not client.calls
    for alias in ("question", "context_summary"):
        hidden = dict(tabs, **{alias: "document"})
        assert qt._decision_subject_stems(hidden) == qt._decision_subject_stems(tabs)
        result = qt.submit_brief(hidden, prior_decision=_citation(), route="HUMAN_APPROVAL",
                                 store=_store(tmp_path), prototype_shown=True, t3_client=client)
        assert result["refused"] and result["exact_failures"][0]["code"] == "prior_decision_unverified"
        assert not client.calls
    tabs_view = _view()
    tabs_view["options"][0]["title"] = "Keep separate tabs"
    tabs_view["nodes"][0]["title"] = "Separate tabs provide direct access."
    monkeypatch.setattr(qt, "_read_prior_decision", lambda did: tabs_view)
    assert not submit(_citation(outcome="Keep separate tabs", rationale="Separate tabs provide direct access.",
                                assumptions="Direct access remains important on phones."), tabs)["refused"]
    monkeypatch.setattr(qt, "_read_prior_decision", lambda did: view)
    view["nodes"].append(dict(view["nodes"][0], id="against", title="Documents can be forged."))
    view["edges"].append(dict(view["edges"][0], from_id="against", to_id=target, mechanism="NAND"))
    assert submit(_citation())["refused"]
    for bad in ({"other": "Documents remain risky."}, {"against": "The monthly shipment of pencils arrived."}):
        assert submit(_citation(opposing_evidence=bad))["exact_failures"][0]["code"] == "prior_decision_unverified"
    addressed = _citation(opposing_evidence={"against": "Forged documents remain a provenance risk."})
    assert not submit(addressed)["refused"]


@pytest.mark.parametrize("via_receipt", [False, True])
def test_5041_concluded_choice_cannot_be_pending(tmp_path, monkeypatch, via_receipt):
    monkeypatch.setattr(qt, "_read_prior_decision", lambda did: _view())
    store, client = _store(tmp_path), _FakeT3Client()
    args = {"route": "TORTOISE_FULL", "prior_decision": _citation()}
    if via_receipt:
        first = qt.triage("Change document copy?", touched_files=["website/pricing.md"],
                          prior_decision=_citation(), store=store)
        args = {"receipt_id": first["receipt_id"]}
    brief = dict(_binding_brief(), tortoise_decision_id=" " + _citation()["decision_id"].upper() + " ")
    result = qt.submit_brief(brief, store=store, t3_client=client, prototype_shown=True, **args)
    assert result["refused"] and result["exact_failures"][0]["code"] == "prior_decision_mismatch"
    assert not client.calls


def test_5041_guarded_receipt_rechecks_same_decision(tmp_path, monkeypatch):
    view = _view()
    monkeypatch.setattr(qt, "_read_prior_decision", lambda did: view)
    store = _store(tmp_path)
    first = qt.triage("Change onboarding document copy?", touched_files=["website/pricing.md"],
                      has_recorded_decision_conflict=True, prior_decision=_citation(), store=store)
    assert first["human_gate"] and first["route"] == "HUMAN_APPROVAL"
    rid = first["receipt_id"]
    assert store.get(rid)["prior_decision"] == _citation()
    def submit(**kwargs):
        return qt.submit_brief(_binding_brief(), receipt_id=rid, store=store,
                               t3_client=_FakeT3Client(), prototype_shown=True, **kwargs)
    # Both choices resolve, so accepting a replacement or silently ignoring it fails.
    monkeypatch.setattr(qt, "_read_prior_decision",
                        lambda did: dict(view, decision=dict(view["decision"], id=did)))
    view["nodes"].append(dict(view["nodes"][0], id="other-reason", title="Documents prevent false claims."))
    view["edges"].append(dict(view["edges"][0], from_id="other-reason"))
    view["options"].append(dict(view["options"][0], id="other-option", title="Retain document provenance"))
    view["decision"]["selected"].append("other-option")
    view["edges"].append(dict(view["edges"][0], to_id="other-option"))
    for replacement in (_citation(decision_id="1a294e94198-1c6a5c82d099"),
                        _citation(option_id="other-option", outcome="Retain document provenance"),
                        _citation(reason_id="other-reason", rationale="Documents prevent false claims.",
                                  assumptions="Document corroboration can still prevent false claims.")):
        assert not qt.submit_brief(_binding_brief(), route="HUMAN_APPROVAL", prior_decision=replacement,
                                   store=_store(tmp_path / "other"), prototype_shown=True,
                                   t3_client=_FakeT3Client())["refused"]
        assert submit(prior_decision=replacement)["exact_failures"][0]["code"] == "prior_decision_mismatch"
        assert store.get(rid)["prior_decision"] == _citation()
    view["decision"].update(id=_citation()["decision_id"], status="superseded")
    assert submit()["refused"] and not store.get(rid).get("brief_submitted")
    view["decision"]["status"] = "live"
    assert not submit()["refused"]


@pytest.mark.parametrize("workflow", ["reopen", "tortoise_decide_revisit"])
def test_5041_explicit_workflow_cannot_skip_prior(tmp_path, workflow):
    r = qt.submit_brief(_reminder_brief_4979(), required_workflow=workflow, prototype_shown=True,
                        store=_store(tmp_path), t3_client=_FakeT3Client())
    assert r["refused"] and any(f["code"] == "prior_decision_unverified" for f in r["exact_failures"])
    assert r["human_gate_preserved"]


def test_5041_approval_receipt_cannot_mask_revisit(tmp_path):
    store = _store(tmp_path)
    first = qt.triage("Change tab copy?", touched_files=["website/pricing.md"], store=store)
    for field in ({"required_workflow": "reopen"}, {"route": "TORTOISE_DECIDE_REVISIT"}):
        result = qt.submit_brief(dict(_reminder_brief_4979(), tortoise_decision_id="pending"),
                                 receipt_id=first["receipt_id"],
                                 prototype_shown=True, store=store, t3_client=_FakeT3Client(), **field)
        assert result["refused"] and result["exact_failures"][0]["code"] == "prior_decision_unverified"


def test_5041_read_uses_hosted_decision_view(monkeypatch, tmp_path):
    import io
    monkeypatch.setenv("TORTOISE_MCP_API_KEY", "synthetic")
    view = _view()
    def read(self, req, timeout):
        assert req.get_method() == "GET" and 0 < timeout <= 15
        assert req.full_url == "https://api.premiselabs.co/v1/sense-making/decisions/" + _citation()["decision_id"]
        assert req.get_header("Authorization") == "Bearer synthetic"
        return io.BytesIO(json.dumps(view).encode())
    monkeypatch.setattr(qt.urllib.request.OpenerDirector, "open", read)
    def run():
        return qt.triage("Require document corroboration?", prior_decision=_citation(),
                         has_recorded_decision_conflict=True, store=_store(tmp_path),
                         transport=_transport_for({}), persist=False)
    assert run()["route"] == "TORTOISE_DECIDE_REVISIT"
    view["projection_status"]["partial_cache"] = True
    assert run()["exact_failures"][0]["code"] == "prior_decision_unavailable"
    del view["projection_status"]
    assert run()["exact_failures"][0]["code"] == "prior_decision_unavailable"
    view.clear()
    assert run()["exact_failures"][0]["code"] == "prior_decision_unavailable"


# ── #4983 shared atomic Git CAS receipt store ─────────────────────────────────

def _git_remote(tmp_path, name="remote.git"):
    path = tmp_path / name
    subprocess.run(["git", "init", "--bare", "-q", str(path)], check=True)
    return str(path)


def _git_show(remote, ref, path):
    return subprocess.check_output(
        ["git", "--git-dir", remote, "show", "%s:%s" % (ref, path)]).decode("utf-8")


def _git_ls(remote):
    out = subprocess.check_output(["git", "ls-remote", remote]).decode("utf-8")
    return {line.split("\t", 1)[1]: line.split("\t", 1)[0]
            for line in out.splitlines() if line.strip()}


def _git_commit_tree_file(repo_dir, path, data, message="test"):
    blob = subprocess.run(
        ["git", "-C", repo_dir, "hash-object", "-w", "--stdin"],
        input=data, capture_output=True, check=True).stdout.decode().strip()
    tree_input = ("100644 blob %s\t%s\n" % (blob, path)).encode("utf-8")
    tree = subprocess.run(
        ["git", "-C", repo_dir, "mktree"],
        input=tree_input, capture_output=True, check=True).stdout.decode().strip()
    return subprocess.run(
        ["git", "-C", repo_dir, "-c", "user.name=t", "-c", "user.email=t@t",
         "commit-tree", tree, "-m", message],
        capture_output=True, check=True).stdout.decode().strip()


def _git_push_file(remote, ref, path, content, message="test"):
    data = content if isinstance(content, bytes) else content.encode("utf-8")
    with tempfile.TemporaryDirectory() as td:
        subprocess.run(["git", "init", "--bare", "-q", td], check=True)
        sha = _git_commit_tree_file(td, path, data, message)
        subprocess.run(["git", "--git-dir", td, "push", "--quiet", "--force",
                        remote, "%s:%s" % (sha, ref)], check=True)


def _remote_store(tmp_path, remote, host="host-a", root="cache"):
    return qt.ReceiptStore(root=str(tmp_path / root), remote=remote, host=host)


def _open_gate(store, rid, *, origin_thread_id="mcp:thread-1", issue_ref="agent-infra#4983",
               lane_id="lane-1", host=None):
    fields = {
        "receipt_id": rid, "issue_ref": issue_ref, "lane_id": lane_id,
        "human_gate": True, "brief_submitted": True, "brief_text": "b",
        "t3_thread_id": origin_thread_id,
    }
    if host is not None:
        fields["origin_host"] = host
    if origin_thread_id:
        fields["origin_thread_id"] = origin_thread_id
    return store.create(fields)


def test_4983_git_cas_create_lookup_transition_and_epoch(tmp_path):
    remote = _git_remote(tmp_path)
    store = _remote_store(tmp_path, remote)
    rec = store.create({
        "receipt_id": "r-cas", "issue_ref": "agent-infra#4983",
        "human_gate": False, "origin_thread_id": "mcp:thread-1",
    })
    assert rec["persist_status"] == "persisted" and rec["persisted_remotely"] is True
    assert rec["origin_host"] == "host-a"
    refs = _git_ls(remote)
    assert "refs/owner-questions/r-cas" in refs and qt.TOMBSTONE_REF in refs
    canonical = json.loads(_git_show(remote, "refs/owner-questions/r-cas", "receipt.json"))
    assert canonical["state"] == "OPEN" and canonical["origin_host"] == "host-a"
    meta = json.loads(_git_show(remote, qt.TOMBSTONE_REF, "tombstones.json"))
    assert meta["epoch"] == 1 and meta["tombstones"] == {} and "last_op" in meta

    st = qt.status(receipt_id="r-cas", store=store)
    assert st["found"] is True and st["lookup_status"] == "found"
    assert st["coverage"] == "canonical" and st["authoritative"] is True

    tr = qt.status(receipt_id="r-cas", state="ANSWERED", note="yes", store=store)
    assert tr["updated"] is True and tr["receipt"]["state"] == "ANSWERED"
    meta2 = json.loads(_git_show(remote, qt.TOMBSTONE_REF, "tombstones.json"))
    assert meta2["epoch"] == 2
    again = qt.status(receipt_id="r-cas", state="WITHDRAWN", store=store)
    assert again["refused"] is True and again["receipt"]["state"] == "ANSWERED"
    assert any(f["code"] == "already_terminal" for f in again["exact_failures"])


def test_4983_concurrent_transition_has_single_winner(tmp_path):
    remote = _git_remote(tmp_path)
    store = _remote_store(tmp_path, remote)
    _open_gate(store, "r-race", origin_thread_id="mcp:race")
    a = _remote_store(tmp_path, remote, host="host-a", root="cache-a")
    b = _remote_store(tmp_path, remote, host="host-b", root="cache-b")
    barrier = threading.Barrier(2)
    results = {}

    def go(name, st, target):
        barrier.wait(timeout=10)
        results[name] = st.transition("r-race", target, "race")

    t1 = threading.Thread(target=go, args=("a", a, "ANSWERED"))
    t2 = threading.Thread(target=go, args=("b", b, "WITHDRAWN"))
    t1.start(); t2.start(); t1.join(); t2.join()
    winners = [r for r in results.values() if r.get("updated")]
    losers = [r for r in results.values() if not r.get("updated")]
    assert len(winners) == 1 and len(losers) == 1, results
    assert losers[0].get("already_terminal") is True
    final = store.lookup("r-race")
    assert final["found"] is True and final["receipt"]["state"] in ("ANSWERED", "WITHDRAWN")
    assert winners[0]["receipt"]["state"] == final["receipt"]["state"]
    assert losers[0]["receipt"]["state"] == final["receipt"]["state"]


def test_4983_three_valued_read_semantics_offline_local_corrupt(tmp_path):
    remote = _git_remote(tmp_path)
    store = _remote_store(tmp_path, remote)
    _open_gate(store, "r-three", origin_thread_id="mcp:three")
    hit = store.lookup("r-three")
    assert hit["found"] is True and hit["lookup_status"] == "found"
    assert hit["coverage"] == "canonical" and hit["authoritative"] is True
    miss = store.lookup("r-absent")
    assert miss["found"] is False and miss["lookup_status"] == "not_found"
    assert miss["coverage"] == "canonical" and miss["authoritative"] is True

    # Remote unreachable with a cached receipt still abstains (found null, never false).
    offline = qt.ReceiptStore(root=str(tmp_path / "cache"),
                              remote=str(tmp_path / "missing.git"), host="host-a")
    off = offline.lookup("r-three")
    assert off["found"] is None and off["lookup_status"] == "unmeasured"
    assert off["authoritative"] is False and off["receipt"]["receipt_id"] == "r-three"
    off_missing = offline.lookup("r-not-cached")
    assert off_missing["found"] is None and off_missing["receipt"] is None

    # Local-only mode is non-authoritative (found null / lookup_status local_only).
    local = qt.ReceiptStore(root=str(tmp_path / "cache"), remote="", host="host-a")
    loc = local.lookup("r-three")
    assert loc["found"] is None and loc["lookup_status"] == "local_only"
    assert loc["authoritative"] is False and loc["receipt"]["receipt_id"] == "r-three"
    assert local.lookup("r-nope")["found"] is None
    assert local.lookup("r-nope")["lookup_status"] == "local_only"

    # A corrupt local cache blocks a canonical not_found assertion.
    (tmp_path / "cache" / "corrupt.json").write_text("{bad", encoding="utf-8")
    corrupt = store.lookup("r-absent")
    assert corrupt["found"] is None and corrupt["lookup_status"] == "unmeasured"
    assert corrupt["error"]


def test_4983_tombstones_and_archive_unreadable_fail_closed(tmp_path):
    remote = _git_remote(tmp_path, "remote-archive.git")
    store = _remote_store(tmp_path, remote, root="cache-archive")
    _open_gate(store, "r-arch", origin_thread_id="mcp:arch")
    assert store.transition("r-arch", "ANSWERED")["updated"] is True
    cmp = store.compact_terminal(30, now=time.time() + 100 * 86400)
    assert cmp["ok"] is True and "r-arch" in cmp["compacted"]
    arch = store.lookup("r-arch")
    assert arch["found"] is True and arch["lookup_status"] == "archived"
    month = arch["tombstone"]["archive_month"]
    _git_push_file(remote, "refs/owner-questions-archive/%s" % month,
                   "archive.jsonl", b"{not-valid-json\n")
    bad_arch = store.lookup("r-arch")
    assert bad_arch["found"] is None and bad_arch["lookup_status"] == "unmeasured"

    remote2 = _git_remote(tmp_path, "remote-tomb.git")
    store2 = _remote_store(tmp_path, remote2, root="cache-tomb")
    _open_gate(store2, "r-tomb", origin_thread_id="mcp:tomb")
    _git_push_file(remote2, qt.TOMBSTONE_REF, "tombstones.json", b"{bad")
    bad_tomb = store2.lookup("r-tomb")
    assert bad_tomb["found"] is None and bad_tomb["lookup_status"] == "unmeasured"
    assert bad_tomb["authoritative"] is False


def test_4983_offline_write_queues_retry_and_flush(tmp_path):
    remote = _git_remote(tmp_path)
    bad = str(tmp_path / "offline.git")
    root = tmp_path / "cache-off"
    offline = qt.ReceiptStore(root=str(root), remote=bad, host="host-a")
    rec = offline.create({
        "receipt_id": "r-off", "issue_ref": "agent-infra#4983",
        "human_gate": True, "brief_submitted": True, "brief_text": "b",
        "origin_thread_id": "mcp:off",
    })
    assert rec["persist_status"] == "local_only" and rec["persisted_remotely"] is False
    retry = root / "_retry" / "r-off.json"
    assert retry.is_file() and not (root / "_retry" / "r-off.json.tmp").exists()
    assert offline.lookup("r-off")["found"] is None
    assert offline.lookup("r-off")["receipt"]["state"] == "OPEN"
    tr = offline.transition("r-off", "ANSWERED", "offline answer")
    assert tr["updated"] is True and tr["persist_status"] == "local_only"
    assert json.loads(retry.read_text(encoding="utf-8"))["receipt"]["state"] == "ANSWERED"

    online = qt.ReceiptStore(root=str(root), remote=remote, host="host-a")
    fl = online.flush_retry_queue()
    assert "r-off" in fl["flushed"] and fl["failed"] == [] and fl["errors"] == []
    assert not retry.exists()
    canon = online.lookup("r-off")
    assert canon["found"] is True and canon["receipt"]["state"] == "ANSWERED"
    assert canon["receipt"]["origin_host"] == "host-a"
    meta = json.loads(_git_show(remote, qt.TOMBSTONE_REF, "tombstones.json"))
    assert meta["epoch"] >= 1

    # Corrupt / non-UTF-8 retry entries are isolated: good entries still flush.
    root2 = tmp_path / "cache-corrupt"
    offline2 = qt.ReceiptStore(root=str(root2), remote=bad, host="host-a")
    offline2.create({"receipt_id": "r-good", "issue_ref": "x", "origin_thread_id": "mcp:g"})
    bad_retry = root2 / "_retry" / "bad.json"
    bad_retry.write_bytes(b"\xff\xfe{bad")
    online2 = qt.ReceiptStore(root=str(root2), remote=remote, host="host-a")
    fl2 = online2.flush_retry_queue()
    assert "r-good" in fl2["flushed"]
    assert any(e.get("file") == "bad.json" for e in fl2["errors"])
    assert bad_retry.exists()


def test_4983_stale_retry_unlink_and_offline_terminal_overwrite_refused(tmp_path):
    remote = _git_remote(tmp_path)
    root = tmp_path / "cache-stale"
    store = qt.ReceiptStore(root=str(root), remote=remote, host="host-a")
    _open_gate(store, "r-stale", origin_thread_id="mcp:stale")
    assert store.transition("r-stale", "ANSWERED")["updated"] is True
    assert store.get("r-stale")["state"] == "ANSWERED"
    # Stale queued OPEN retry must be unlinked without clobbering the terminal local cache.
    retry = root / "_retry" / "r-stale.json"
    retry.parent.mkdir(parents=True, exist_ok=True)
    retry.write_text(json.dumps({
        "receipt_id": "r-stale", "op": "create", "attempts": 0,
        "receipt": {"receipt_id": "r-stale", "state": "OPEN", "origin_host": "host-a",
                    "origin_thread_id": "mcp:stale"},
    }), encoding="utf-8")
    fl = store.flush_retry_queue()
    assert any(s["receipt_id"] == "r-stale" and s["reason"] == "already_terminal"
               for s in fl["skipped"])
    assert not retry.exists()
    assert store.get("r-stale")["state"] == "ANSWERED"

    # Tombstoned stale retry is also unlinked, never resurrecting the active ref.
    cmp = store.compact_terminal(30, now=time.time() + 100 * 86400)
    assert cmp["ok"] is True and "r-stale" in cmp["compacted"]
    retry.write_text(json.dumps({
        "receipt_id": "r-stale", "op": "create", "attempts": 0,
        "receipt": {"receipt_id": "r-stale", "state": "OPEN", "origin_host": "host-a",
                    "origin_thread_id": "mcp:stale"},
    }), encoding="utf-8")
    fl2 = store.flush_retry_queue()
    assert any(s["receipt_id"] == "r-stale" and s["reason"] == "tombstoned"
               for s in fl2["skipped"])
    assert not retry.exists()
    assert "refs/owner-questions/r-stale" not in _git_ls(remote)

    # Offline/fallback overwrite of a locally cached terminal receipt is refused.
    root3 = tmp_path / "cache-local-terminal"
    local = qt.ReceiptStore(root=str(root3), remote="", host="host-a")
    local.create({"receipt_id": "r-term", "issue_ref": "x", "origin_thread_id": "mcp:term"})
    assert local.transition("r-term", "ANSWERED")["updated"] is True
    assert local.get("r-term")["state"] == "ANSWERED"
    offline = qt.ReceiptStore(root=str(root3), remote=str(tmp_path / "bad.git"), host="host-a")
    refused = offline.create({"receipt_id": "r-term", "issue_ref": "x",
                              "origin_thread_id": "mcp:term"})
    assert refused["persist_status"] == "already_terminal_local"
    assert refused.get("error") == "already_terminal_local"
    assert local.get("r-term")["state"] == "ANSWERED"


def test_4983_tombstone_barrier_anti_resurrection_and_archived_transition(tmp_path):
    remote = _git_remote(tmp_path)
    store = _remote_store(tmp_path, remote)
    _open_gate(store, "r-bar-1", origin_thread_id="mcp:bar1", issue_ref="agent-infra#1")
    _open_gate(store, "r-bar-2", origin_thread_id="mcp:bar2", issue_ref="agent-infra#2")
    assert store.transition("r-bar-1", "ANSWERED")["updated"] is True
    assert store.transition("r-bar-2", "WITHDRAWN")["updated"] is True
    cmp = store.compact_terminal(30, now=time.time() + 100 * 86400)
    assert cmp["ok"] is True and set(cmp["compacted"]) == {"r-bar-1", "r-bar-2"}
    ls = _git_ls(remote)
    assert "refs/owner-questions/r-bar-1" not in ls
    assert "refs/owner-questions/r-bar-2" not in ls
    arch_refs = [r for r in ls if r.startswith("refs/owner-questions-archive/")]
    assert len(arch_refs) == 1
    archive_lines = [line for line in _git_show(remote, arch_refs[0], "archive.jsonl").splitlines()
                     if line.strip()]
    assert sorted(json.loads(line)["receipt_id"] for line in archive_lines) == [
        "r-bar-1", "r-bar-2"]
    meta = json.loads(_git_show(remote, qt.TOMBSTONE_REF, "tombstones.json"))
    assert isinstance(meta["epoch"], int) and meta["last_op"] == "compact"
    assert set(meta["tombstones"]) == {"r-bar-1", "r-bar-2"}
    for rid, entry in meta["tombstones"].items():
        assert {"receipt_id", "state", "origin_host", "origin_thread_id",
                "created_at", "updated_at", "archive_month"} <= set(entry)
        assert entry["receipt_id"] == rid and entry["origin_host"] == "host-a"
    epoch_after_compact = meta["epoch"]
    # Second compaction is idempotent and the archive is deduplicated.
    cmp2 = store.compact_terminal(30, now=time.time() + 100 * 86400)
    assert cmp2["ok"] is True and cmp2["compacted"] == []
    lines2 = [line for line in _git_show(remote, arch_refs[0], "archive.jsonl").splitlines()
              if line.strip()]
    assert len(lines2) == 2
    assert json.loads(_git_show(remote, qt.TOMBSTONE_REF, "tombstones.json"))["epoch"] == epoch_after_compact

    # A rogue active OPEN ref is dominated by the tombstone.
    rogue = {"receipt_id": "r-bar-1", "state": "OPEN", "origin_host": "host-a",
             "origin_thread_id": "mcp:bar1", "updated_at": "2026-12-27T00:00:00Z"}
    _git_push_file(remote, "refs/owner-questions/r-bar-1", "receipt.json",
                   json.dumps(rogue))
    dom = store.lookup("r-bar-1")
    assert dom["found"] is True and dom["lookup_status"] == "archived"
    assert dom["receipt"]["state"] == "ANSWERED"
    assert store.get("r-bar-1")["state"] == "ANSWERED"
    # create cannot resurrect a tombstoned id.
    res = store.create({"receipt_id": "r-bar-1", "issue_ref": "agent-infra#1"})
    assert res["persist_status"] == "already_terminal"
    assert store.lookup("r-bar-1")["receipt"]["state"] == "ANSWERED"
    # transition short-circuits archived receipts cleanly (no KeyError).
    tr = store.transition("r-bar-1", "WITHDRAWN")
    assert tr["updated"] is False and tr.get("already_terminal") is True
    st = qt.status(receipt_id="r-bar-1", state="WITHDRAWN", store=store)
    assert st["refused"] is True and st["receipt"]["state"] == "ANSWERED"
    assert any(f["code"] == "already_terminal" for f in st["exact_failures"])
    by_ref = qt.status(issue_ref="agent-infra#1", store=store)
    assert by_ref["found"] is True and by_ref["lookup_status"] == "archived"


def test_4983_ref_moved_retries_read_and_compact(tmp_path, monkeypatch):
    remote = _git_remote(tmp_path)
    store = _remote_store(tmp_path, remote)
    _open_gate(store, "r-move", origin_thread_id="mcp:move")
    real_fetch = qt._git_fetch_files
    calls = {"n": 0}

    def flaky_fetch(root, remote_arg, specs):
        calls["n"] += 1
        if calls["n"] == 1:
            raise qt._RefMoved()
        return real_fetch(root, remote_arg, specs)

    monkeypatch.setattr(qt, "_git_fetch_files", flaky_fetch)
    hit = store.lookup("r-move")
    assert hit["found"] is True and hit["receipt"]["receipt_id"] == "r-move"
    assert calls["n"] >= 2

    assert store.transition("r-move", "ANSWERED")["updated"] is True
    calls["n"] = 0

    def flaky_compact_fetch(root, remote_arg, specs):
        calls["n"] += 1
        if calls["n"] == 1:
            raise qt._RefMoved()
        return real_fetch(root, remote_arg, specs)

    monkeypatch.setattr(qt, "_git_fetch_files", flaky_compact_fetch)
    cmp = store.compact_terminal(30, now=time.time() + 100 * 86400)
    assert cmp["ok"] is True and "r-move" in cmp["compacted"]
    assert calls["n"] >= 2


def test_4983_last_open_guard_cross_box_missing_origin_remote_errors_and_retry(tmp_path, monkeypatch):
    # Cross-box answer never touches the foreign host's T3; origin host unpins locally.
    remote = _git_remote(tmp_path)
    store_a = _remote_store(tmp_path, remote, host="host-a", root="cache-a")
    _open_gate(store_a, "r-xbox", origin_thread_id="mcp:xbox")
    store_b = _remote_store(tmp_path, remote, host="host-b", root="cache-b")
    client_b = _FakeT3Client(thread_id="mcp:xbox", pinned=True)
    res_b = qt.status(receipt_id="r-xbox", state="ANSWERED", store=store_b,
                      t3_client=client_b)
    assert res_b["updated"] is True
    assert client_b.calls == [], "cross-box answer must never unpin a foreign host thread"
    assert res_b["t3_surface"]["reason"] == "foreign-host-origin-unpin-pending"
    assert store_a.get("r-xbox")["t3_unpin_pending"] is True
    client_a = _FakeT3Client(thread_id="mcp:xbox", pinned=True)
    audit_a = qt.audit_open_human_gates(store=store_a, t3_client=client_a)
    assert audit_a["ok"] is True, audit_a
    assert ("unpin", "mcp:xbox") in client_a.calls
    assert store_a.get("r-xbox")["t3_unpin_pending"] is False

    # Missing origin_thread_id abstains (shared mode).
    store_m = _remote_store(tmp_path, _git_remote(tmp_path, "remote-m.git"),
                            host="host-a", root="cache-m")
    store_m.create({"receipt_id": "r-no-tid", "lane_id": "mcp:no-tid",
                    "human_gate": True, "brief_submitted": True, "brief_text": "b"})
    client_m = _FakeT3Client(thread_id="mcp:no-tid", pinned=True)
    res_m = qt.status(receipt_id="r-no-tid", state="ANSWERED", store=store_m,
                      t3_client=client_m)
    assert res_m["updated"] is True
    assert client_m.calls == []
    assert res_m["t3_surface"]["guard_reason"] == "missing-origin-thread-id"
    assert store_m.get("r-no-tid")["t3_unpin_pending"] is True

    # Remote unreachable abstains from unpinning.
    root_off = tmp_path / "cache-off-guard"
    store_offline = qt.ReceiptStore(root=str(root_off), remote=str(tmp_path / "gone.git"),
                                    host="host-a")
    store_offline.create({"receipt_id": "r-offline", "origin_thread_id": "mcp:offline",
                          "t3_thread_id": "mcp:offline",
                          "human_gate": True, "brief_submitted": True, "brief_text": "b"})
    client_off = _FakeT3Client(thread_id="mcp:offline", pinned=True)
    res_off = qt.status(receipt_id="r-offline", state="ANSWERED", store=store_offline,
                        t3_client=client_off)
    assert res_off["updated"] is True
    assert client_off.calls == []
    assert res_off["t3_surface"]["guard_reason"] == "local-only-transition"
    assert res_off["t3_surface"]["reason"] == "transition-local-only-unpin-deferred"
    assert store_offline.get("r-offline") is None  # failing closed on unmeasured get
    retry_off = json.loads((root_off / "_retry" / "r-offline.json").read_text(encoding="utf-8"))
    assert retry_off["receipt"]["state"] == "ANSWERED"

    # Malformed ls-remote output abstains.
    store_mal = _remote_store(tmp_path, _git_remote(tmp_path, "remote-mal.git"),
                              host="host-a", root="cache-mal")
    _open_gate(store_mal, "r-mal", origin_thread_id="mcp:mal")
    client_mal = _FakeT3Client(thread_id="mcp:mal", pinned=True)
    with monkeypatch.context() as mp:
        mp.setattr(qt, "_git_ls_remote",
                   lambda remote, patterns, **kw: (None, "malformed ls-remote output"))
        guard = store_mal.last_open_guard(store_mal.get("r-mal") or {
            "receipt_id": "r-mal", "origin_host": "host-a",
            "origin_thread_id": "mcp:mal"})
        assert guard["allowed"] is False and guard["reason"] == "remote-unreadable"
        res_mal = qt.status(receipt_id="r-mal", state="ANSWERED", store=store_mal,
                            t3_client=client_mal)
    assert res_mal["updated"] is True
    assert client_mal.calls == []
    assert res_mal["t3_surface"]["guard_reason"] == "local-only-transition"

    # Peer active ref JSON error abstains.
    remote_peer = _git_remote(tmp_path, "remote-peer-err.git")
    store_p = _remote_store(tmp_path, remote_peer, host="host-a", root="cache-perr")
    _open_gate(store_p, "r-target-p", origin_thread_id="mcp:shared")
    _open_gate(store_p, "r-badpeer", origin_thread_id="mcp:shared")
    _git_push_file(remote_peer, "refs/owner-questions/r-badpeer", "receipt.json",
                   b"{not-json")
    client_p = _FakeT3Client(thread_id="mcp:shared", pinned=True)
    res_p = qt.status(receipt_id="r-target-p", state="ANSWERED", store=store_p,
                      t3_client=client_p)
    assert res_p["updated"] is True
    assert client_p.calls == []
    assert res_p["t3_surface"]["guard_reason"] == "remote-unreadable"

    # Non-terminal peer on the same (origin_host, origin_thread_id) keeps pinned.
    remote_open = _git_remote(tmp_path, "remote-open.git")
    store_o = _remote_store(tmp_path, remote_open, host="host-a", root="cache-open")
    _open_gate(store_o, "r-open-1", origin_thread_id="mcp:same")
    _open_gate(store_o, "r-open-2", origin_thread_id="mcp:same")
    client_o = _FakeT3Client(thread_id="mcp:same", pinned=True)
    res_o = qt.status(receipt_id="r-open-1", state="ANSWERED", store=store_o,
                      t3_client=client_o)
    assert res_o["t3_surface"]["action"] == "keep_pinned"
    assert res_o["t3_surface"]["remaining_open_gates"] == ["r-open-2"]
    assert client_o.calls == []

    # Corrupt and non-terminal local retry entries abstain.
    root_retry = tmp_path / "cache-retry-guard"
    store_r = qt.ReceiptStore(root=str(root_retry),
                              remote=_git_remote(tmp_path, "remote-retry.git"),
                              host="host-a")
    _open_gate(store_r, "r-retry-target", origin_thread_id="mcp:retry")
    rdir = root_retry / "_retry"
    rdir.mkdir(parents=True, exist_ok=True)
    (rdir / "corrupt.json").write_bytes(b"\xff\xfe{bad")
    client_r = _FakeT3Client(thread_id="mcp:retry", pinned=True)
    res_r = qt.status(receipt_id="r-retry-target", state="ANSWERED", store=store_r,
                      t3_client=client_r)
    assert client_r.calls == []
    assert res_r["t3_surface"]["guard_reason"] == "retry-queue-corrupt"
    assert store_r.get("r-retry-target")["t3_unpin_pending"] is True
    (rdir / "corrupt.json").unlink()
    (rdir / "other.json").write_text(json.dumps({
        "receipt_id": "r-other-pending", "op": "create", "attempts": 0,
        "receipt": {"receipt_id": "r-other-pending", "state": "OPEN",
                    "origin_host": "host-a", "origin_thread_id": "mcp:other"},
    }), encoding="utf-8")
    store_r2 = qt.ReceiptStore(root=str(root_retry),
                               remote=_git_remote(tmp_path, "remote-retry2.git"),
                               host="host-a")
    _open_gate(store_r2, "r-retry-target2", origin_thread_id="mcp:retry2")
    # Copy the local retry into the new store root too (same root already).
    client_r2 = _FakeT3Client(thread_id="mcp:retry2", pinned=True)
    res_r2 = qt.status(receipt_id="r-retry-target2", state="ANSWERED", store=store_r2,
                       t3_client=client_r2)
    assert client_r2.calls == []
    assert res_r2["t3_surface"]["guard_reason"] in ("pending-local-retry",
                                                    "retry-entry-unscoped")


def test_4983_list_open_cli_exit_codes_and_filters(tmp_path):
    remote = _git_remote(tmp_path)
    root = tmp_path / "cache-cli"
    store = qt.ReceiptStore(root=str(root), remote=remote, host="host-a")
    _open_gate(store, "oq-cli-42", origin_thread_id="mcp:cli42",
               issue_ref="agent-infra#42")
    _open_gate(store, "oq-cli-7", origin_thread_id="mcp:cli7",
               issue_ref="tortoise#7")
    env = os.environ.copy()
    env.update({"ORCH_QUESTION_RECEIPT_REMOTE": remote,
                "ORCH_QUESTION_RECEIPT_DIR": str(root),
                "GIT_ALLOW_PROTOCOL": "file"})
    for key in ("ORCH_QUESTION_RECEIPT_HOST", "ORCH_HOST_NAME"):
        env.pop(key, None)
    cmd = [sys.executable, _MOD_PATH, "list-open"]
    p42 = subprocess.run(cmd + ["--pr", "42"], capture_output=True, text=True, env=env)
    assert p42.returncode == 10, p42.stderr
    data42 = json.loads(p42.stdout)
    assert data42["exit_code"] == 10 and data42["count"] == 1
    row = data42["receipts"][0]
    assert set(row) >= {"receipt_id", "state", "origin_host", "t3_thread_id",
                        "issue_ref", "updated_at"}
    assert row["receipt_id"] == "oq-cli-42" and row["state"] == "OPEN"
    assert row["issue_ref"] == "agent-infra#42" and row["t3_thread_id"] == "mcp:cli42"

    p7 = subprocess.run(cmd + ["--issue-ref", "tortoise#7"], capture_output=True,
                        text=True, env=env)
    assert p7.returncode == 10
    assert json.loads(p7.stdout)["receipts"][0]["receipt_id"] == "oq-cli-7"

    p0 = subprocess.run(cmd + ["--pr", "999"], capture_output=True, text=True, env=env)
    assert p0.returncode == 0
    data0 = json.loads(p0.stdout)
    assert data0["receipts"] == [] and data0["found"] is False

    env3 = dict(env)
    env3["ORCH_QUESTION_RECEIPT_REMOTE"] = str(tmp_path / "unreachable.git")
    env3["ORCH_QUESTION_RECEIPT_DIR"] = str(tmp_path / "cache-cli-unmeasured")
    p3 = subprocess.run(cmd, capture_output=True, text=True, env=env3)
    assert p3.returncode == 3, (p3.returncode, p3.stdout, p3.stderr)
    data3 = json.loads(p3.stdout)
    assert data3["exit_code"] == 3 and data3["lookup_status"] == "unmeasured"
    assert data3["errors"]


def test_4983_review_r1_canonical_empty_does_not_resurrect_local_terminal(tmp_path):
    remote = _git_remote(tmp_path, "remote-resurrect.git")
    bad = str(tmp_path / "offline-resurrect.git")
    root = tmp_path / "cache-resurrect"
    offline = qt.ReceiptStore(root=str(root), remote=bad, host="host-a")
    offline.create({"receipt_id": "r-term-off", "issue_ref": "agent-infra#4983",
                    "origin_thread_id": "mcp:res", "human_gate": False})
    assert offline.transition("r-term-off", "ANSWERED")["updated"] is True
    assert json.loads((root / "_retry" / "r-term-off.json").read_text(
        encoding="utf-8"))["receipt"]["state"] == "ANSWERED"

    online = qt.ReceiptStore(root=str(root), remote=remote, host="host-a")
    pending = online.lookup("r-term-off")
    assert pending["found"] is None and pending["lookup_status"] == "unmeasured"
    assert online.lookup("r-term-off")["found"] is None
    refused = online.create({"receipt_id": "r-term-off", "issue_ref": "agent-infra#4983",
                             "origin_thread_id": "mcp:res"})
    assert refused["persist_status"] == "already_terminal_local"
    assert refused.get("error") == "already_terminal_local"
    assert online.lookup("r-term-off")["found"] is None
    retry = json.loads((root / "_retry" / "r-term-off.json").read_text(encoding="utf-8"))
    assert retry["receipt"]["state"] == "ANSWERED"
    # save() has the same local-terminal refusal.
    refused_save = online.save({"receipt_id": "r-term-off", "state": "OPEN",
                                "origin_host": "host-a", "origin_thread_id": "mcp:res"})
    assert refused_save["persist_status"] == "already_terminal_local"
    assert online.lookup("r-term-off")["found"] is None
    # Once flushed, the queued terminal state becomes canonical.
    fl = online.flush_retry_queue()
    assert "r-term-off" in fl["flushed"]
    assert online.lookup("r-term-off")["receipt"]["state"] == "ANSWERED"
    assert online.get("r-term-off")["state"] == "ANSWERED"


def test_4983_review_r1_incomplete_tombstone_archive_is_unmeasured(tmp_path):
    remote = _git_remote(tmp_path, "remote-incomplete.git")
    store = _remote_store(tmp_path, remote, root="cache-incomplete")
    _open_gate(store, "r-inc-1", origin_thread_id="mcp:inc1", issue_ref="agent-infra#1")
    _open_gate(store, "r-inc-2", origin_thread_id="mcp:inc2", issue_ref="agent-infra#2")
    stack = _open_gate(store, "r-inc-open", origin_thread_id="mcp:inc3",
                       issue_ref="agent-infra#3")
    assert stack["persist_status"] == "persisted"
    for rid in ("r-inc-1", "r-inc-2"):
        assert store.transition(rid, "ANSWERED")["updated"] is True
    cmp = store.compact_terminal(30, now=time.time() + 100 * 86400)
    assert cmp["ok"] is True
    arch_refs = [r for r in _git_ls(remote) if r.startswith("refs/owner-questions-archive/")]
    lines = [line for line in _git_show(remote, arch_refs[0], "archive.jsonl").splitlines()
             if line.strip()]
    assert len(lines) == 2
    # Valid JSONL, but it omits tombstoned r-inc-2 (corrupt/incomplete archive).
    _git_push_file(remote, arch_refs[0], "archive.jsonl", (lines[0] + "\n").encode("utf-8"))
    lf = store.lookup_find(issue_ref="agent-infra#2")
    assert lf["found"] is None and lf["lookup_status"] == "unmeasured"
    assert lf["authoritative"] is False
    st = qt.status(issue_ref="agent-infra#2", store=store)
    assert st["found"] is None and st["lookup_status"] == "unmeasured"
    assert st["coverage"] == "local_only"
    listed = qt.list_open_receipts(store=store)
    assert listed["exit_code"] == 3 and listed["authoritative"] is False
    assert listed.get("errors")


def test_4983_review_r1_unscoped_peer_abstains_and_local_transition_metadata(tmp_path, monkeypatch):
    remote = _git_remote(tmp_path, "remote-unscoped.git")
    store = _remote_store(tmp_path, remote, host="host-a", root="cache-unscoped")
    _open_gate(store, "r-scoped-target", origin_thread_id="mcp:scope", lane_id="lane-scope")
    store.create({"receipt_id": "r-unscoped-peer", "lane_id": "lane-scope",
                  "human_gate": True, "brief_submitted": True, "brief_text": "b",
                  "origin_host": "", "origin_thread_id": "mcp:other"})
    client = _FakeT3Client(thread_id="mcp:scope", pinned=True)
    res = qt.status(receipt_id="r-scoped-target", state="ANSWERED", store=store,
                    t3_client=client)
    assert res["updated"] is True
    assert client.calls == []
    assert res["t3_surface"]["guard_reason"] == "peer-missing-origin-scope"
    assert store.get("r-scoped-target")["t3_unpin_pending"] is True

    # Finding 4/5: a canonical-hit transition that falls back to local-only must not emit
    # stale authoritative metadata and must not unpin while canonical is still OPEN.
    remote2 = _git_remote(tmp_path, "remote-localonly.git")
    store2 = _remote_store(tmp_path, remote2, host="host-a", root="cache-localonly")
    _open_gate(store2, "r-lo", origin_thread_id="mcp:lo")
    monkeypatch.setattr(store2, "_push_one", lambda *a, **k: {
        "ok": False, "lease_conflict": True, "error": "stale info"})
    client2 = _FakeT3Client(thread_id="mcp:lo", pinned=True)
    res2 = qt.status(receipt_id="r-lo", state="ANSWERED", store=store2, t3_client=client2)
    assert res2["updated"] is True
    assert res2["persist_status"] == "local_only"
    assert res2["found"] is None
    assert res2["lookup_status"] == "unmeasured"
    assert res2["coverage"] == "local_only"
    assert res2["authoritative"] is False
    assert client2.calls == []
    assert res2["t3_surface"]["guard_reason"] == "local-only-transition"
    assert store2.lookup("r-lo")["receipt"]["state"] == "OPEN"  # canonical unchanged


def test_4983_review_r2_audit_defers_unpin_for_local_only_transition(tmp_path, monkeypatch):
    remote = _git_remote(tmp_path, "remote-audit-defer.git")
    store = _remote_store(tmp_path, remote, host="host-a", root="cache-audit-defer")
    _open_gate(store, "r-audit-defer", origin_thread_id="mcp:audit-defer")
    real_push_one = store._push_one
    monkeypatch.setattr(store, "_push_one", lambda *a, **k: {
        "ok": False, "lease_conflict": True, "error": "stale info"})
    client = _FakeT3Client(thread_id="mcp:audit-defer", pinned=True)
    res = qt.status(receipt_id="r-audit-defer", state="ANSWERED", store=store,
                    t3_client=client)
    assert res["updated"] is True and res["persist_status"] == "local_only"
    assert client.calls == []
    assert store.lookup("r-audit-defer")["receipt"]["state"] == "OPEN"

    # While the push still fails, the audit's own retry-drain cannot reach canonical:
    # canonical stays OPEN and the audit must not unpin.
    client2 = _FakeT3Client(thread_id="mcp:audit-defer", pinned=True)
    audit_before = qt.audit_open_human_gates(store=store, t3_client=client2)
    assert audit_before["ok"] is True
    assert ("unpin", "mcp:audit-defer") not in client2.calls
    assert store.lookup("r-audit-defer")["receipt"]["state"] == "OPEN"
    # Once the remote accepts writes, the audit drains the retry and only then unpins.
    monkeypatch.setattr(store, "_push_one", real_push_one)
    client3 = _FakeT3Client(thread_id="mcp:audit-defer", pinned=True)
    audit_after = qt.audit_open_human_gates(store=store, t3_client=client3)
    assert audit_after["ok"] is True, audit_after
    assert ("unpin", "mcp:audit-defer") in client3.calls
    assert store.lookup("r-audit-defer")["receipt"]["state"] == "ANSWERED"
    assert store.get("r-audit-defer")["t3_unpin_pending"] is False


def test_4983_review_r2_concurrent_compaction_does_not_false_not_found(tmp_path, monkeypatch):
    remote = _git_remote(tmp_path, "remote-race-compact.git")
    store = _remote_store(tmp_path, remote, host="host-a", root="cache-race-lookup")
    _open_gate(store, "r-race-compact", origin_thread_id="mcp:rc",
               issue_ref="agent-infra#77")
    assert store.transition("r-race-compact", "ANSWERED")["updated"] is True
    real_read = store._read_tombstones
    state = {"n": 0}

    def racing_read():
        out = real_read()
        state["n"] += 1
        if state["n"] == 1:
            other = qt.ReceiptStore(root=str(tmp_path / "compact-help"), remote=remote,
                                    host="host-a")
            cmp = other.compact_terminal(30, now=time.time() + 100 * 86400)
            assert cmp["ok"] is True and "r-race-compact" in cmp["compacted"]
        return out

    monkeypatch.setattr(store, "_read_tombstones", racing_read)
    lk = store.lookup("r-race-compact")
    assert lk["found"] is True and lk["lookup_status"] == "archived"
    assert state["n"] >= 2

    # Same race for lookup_find / status(issue_ref) / list-open snapshot: compaction
    # lands between the snapshot fetch and its complete final remote ref comparison,
    # so the stale fetch must be rejected and retried.
    remote2 = _git_remote(tmp_path, "remote-race-find.git")
    store2 = _remote_store(tmp_path, remote2, host="host-a", root="cache-race-find")
    _open_gate(store2, "r-race-find", origin_thread_id="mcp:rf", issue_ref="agent-infra#78")
    assert store2.transition("r-race-find", "ANSWERED")["updated"] is True
    real_ls_remote2 = qt._git_ls_remote
    state2 = {"n": 0}

    def racing_ls_remote(remote_arg, patterns, **kw):
        if len(patterns) == 3 and state2["n"] == 0:
            state2["n"] += 1
            other = qt.ReceiptStore(root=str(tmp_path / "compact-help2"),
                                    remote=remote2, host="host-a")
            cmp = other.compact_terminal(30, now=time.time() + 100 * 86400)
            assert cmp["ok"] is True
        return real_ls_remote2(remote_arg, patterns, **kw)

    monkeypatch.setattr(qt, "_git_ls_remote", racing_ls_remote)
    lf = store2.lookup_find(issue_ref="agent-infra#78")
    assert lf["found"] is True and lf["lookup_status"] == "archived"
    assert lf["receipt"]["receipt_id"] == "r-race-find"
    assert state2["n"] == 1
    monkeypatch.setattr(qt, "_git_ls_remote", real_ls_remote2)


def test_4983_review_r2_save_terminal_does_not_write_stale_open_cache(tmp_path):
    remote = _git_remote(tmp_path, "remote-save-cache.git")
    writer = _remote_store(tmp_path, remote, host="host-a", root="cache-save-writer")
    _open_gate(writer, "r-save-term", origin_thread_id="mcp:save")
    assert writer.transition("r-save-term", "ANSWERED")["updated"] is True
    fresh = qt.ReceiptStore(root=str(tmp_path / "cache-save-fresh"), remote=remote,
                            host="host-a")
    res = fresh.save({"receipt_id": "r-save-term", "state": "OPEN",
                      "origin_host": "host-a", "origin_thread_id": "mcp:save"})
    assert res["persist_status"] == "already_terminal"
    assert not (tmp_path / "cache-save-fresh" / "r-save-term.json").exists()


def test_4983_review_r3_compact_uses_ref_derived_id_for_missing_receipt_id(tmp_path):
    remote = _git_remote(tmp_path, "remote-rid-less.git")
    store = _remote_store(tmp_path, remote, host="host-a", root="cache-rid-less")
    # Seed a terminal active receipt whose JSON blob omits receipt_id (ref suffix is r-x).
    rec = {"state": "ANSWERED", "origin_host": "host-a", "origin_thread_id": "mcp:x",
           "created_at": "2026-01-01T00:00:00Z", "updated_at": "2026-01-02T00:00:00Z"}
    _git_push_file(remote, "refs/owner-questions/r-x", "receipt.json", json.dumps(rec))
    cmp = store.compact_terminal(30, now=time.time() + 100000 * 86400)
    assert cmp["ok"] is True and cmp["compacted"] == ["r-x"], cmp
    assert "refs/owner-questions/r-x" not in _git_ls(remote)
    arch_refs = [r for r in _git_ls(remote) if r.startswith("refs/owner-questions-archive/")]
    assert len(arch_refs) == 1
    lines = [line for line in _git_show(remote, arch_refs[0], "archive.jsonl").splitlines()
             if line.strip()]
    assert len(lines) == 1
    archived = json.loads(lines[0])
    assert archived["receipt_id"] == "r-x" and archived["state"] == "ANSWERED"
    meta = json.loads(_git_show(remote, qt.TOMBSTONE_REF, "tombstones.json"))
    assert "" not in meta["tombstones"] and "r-x" in meta["tombstones"]
    lk = store.lookup("r-x")
    assert lk["found"] is True and lk["lookup_status"] == "archived"
    assert lk["receipt"]["receipt_id"] == "r-x"
    assert store.scan()[1] == []


def test_4983_review_r4_submit_brief_refuses_if_receipt_terminalized_during_classify(tmp_path, monkeypatch):
    store = _store(tmp_path)
    stage1 = store.create({
        "receipt_id": "r-stage1-race", "route": "HUMAN_APPROVAL",
        "human_gate": True, "issue_ref": "agent-infra#4983",
    })
    calls = {"n": 0}

    def racing_classify(state, questions, **kwargs):
        calls["n"] += 1
        qt.status(receipt_id="r-stage1-race", state="ANSWERED", note="answered mid-flight",
                  store=store)
        return {"answers": None, "model_served": None, "model_requested": None,
                "usage": {}, "classifier_tier": "deterministic", "degraded": False,
                "errors": [], "banner": None}

    monkeypatch.setattr(qt, "classify_with_fallback", racing_classify)
    client = _FakeT3Client()
    res = qt.submit_brief(_t3_valid_brief(), receipt_id=stage1["receipt_id"],
                          store=store, t3_client=client, prototype_shown=True)
    assert calls["n"] == 1
    assert res["refused"] is True, res
    assert any(f["code"] == "receipt_not_open" for f in res["exact_failures"]), res
    assert client.calls == [], "must not surface/pin an already-terminal receipt"
    assert store.get("r-stage1-race")["state"] == "ANSWERED"


def test_4983_review_r4_idless_open_receipt_can_transition(tmp_path):
    remote = _git_remote(tmp_path, "remote-idless-open.git")
    store = _remote_store(tmp_path, remote, host="host-a", root="cache-idless-open")
    rec = {"state": "OPEN", "issue_ref": "agent-infra#idless",
           "origin_host": "host-a", "origin_thread_id": "mcp:idless",
           "updated_at": "2026-12-27T00:00:00Z"}
    _git_push_file(remote, "refs/owner-questions/r-idless", "receipt.json", json.dumps(rec))
    read = qt.status(issue_ref="agent-infra#idless", store=store)
    assert read["found"] is True and read["receipt"]["receipt_id"] == "r-idless"
    upd = qt.status(issue_ref="agent-infra#idless", state="ANSWERED", store=store)
    assert upd["updated"] is True, upd
    assert upd["receipt"]["receipt_id"] == "r-idless"
    assert upd["receipt"]["state"] == "ANSWERED"
    assert store.lookup("r-idless")["receipt"]["state"] == "ANSWERED"


def test_4983_review_r4_retry_queue_temp_path_unique_under_concurrency(tmp_path):
    root = tmp_path / "cache-retry-conc"
    store = qt.ReceiptStore(root=str(root), remote=str(tmp_path / "offline.git"),
                            host="host-a")
    errors = []
    barrier = threading.Barrier(8)

    def writer(i):
        try:
            barrier.wait(timeout=10)
            store._queue_retry("r-conc", "create", {
                "receipt_id": "r-conc", "state": "OPEN", "n": i,
                "origin_host": "host-a", "origin_thread_id": "mcp:conc",
            })
        except Exception as exc:  # noqa: BLE001
            errors.append(exc)

    threads = [threading.Thread(target=writer, args=(i,)) for i in range(8)]
    for t in threads:
        t.start()
    for t in threads:
        t.join()
    assert errors == []
    retry_path = root / "_retry" / "r-conc.json"
    payload = json.loads(retry_path.read_text(encoding="utf-8"))
    assert isinstance(payload, dict) and payload["receipt_id"] == "r-conc"
    leftovers = [n for n in os.listdir(root / "_retry") if n.endswith(".tmp")
                 or ".tmp." in n]
    assert leftovers == []


def test_4983_review_r5_save_refuses_different_terminal_state_offline(tmp_path):
    # Local-only store: different terminal state refused, same-state surface update allowed.
    local = qt.ReceiptStore(root=str(tmp_path / "cache-term-local"), remote="", host="host-a")
    local.create({"receipt_id": "r-term-local", "issue_ref": "x",
                  "origin_thread_id": "mcp:tl"})
    assert local.transition("r-term-local", "ANSWERED")["updated"] is True
    bad = local.save({"receipt_id": "r-term-local", "state": "WITHDRAWN",
                      "origin_host": "host-a", "origin_thread_id": "mcp:tl"})
    assert bad["persist_status"] == "already_terminal_local"
    assert bad.get("error") == "already_terminal_local"
    assert local.get("r-term-local")["state"] == "ANSWERED"
    same = local.save({"receipt_id": "r-term-local", "state": "ANSWERED",
                       "origin_host": "host-a", "origin_thread_id": "mcp:tl",
                       "resolution_note": "updated surface"})
    assert same["persist_status"] == "local_only"
    assert local.get("r-term-local")["state"] == "ANSWERED"
    assert local.get("r-term-local")["resolution_note"] == "updated surface"

    # Offline remote fallback: retry queue must keep the original terminal state.
    root = tmp_path / "cache-term-off"
    offline = qt.ReceiptStore(root=str(root), remote=str(tmp_path / "bad.git"), host="host-a")
    offline.create({"receipt_id": "r-term-off2", "origin_thread_id": "mcp:to"})
    assert offline.transition("r-term-off2", "ANSWERED")["updated"] is True
    bad2 = offline.save({"receipt_id": "r-term-off2", "state": "WITHDRAWN",
                         "origin_host": "host-a", "origin_thread_id": "mcp:to"})
    assert bad2["persist_status"] == "already_terminal_local"
    retry = json.loads((root / "_retry" / "r-term-off2.json").read_text(encoding="utf-8"))
    assert retry["receipt"]["state"] == "ANSWERED"
    online = qt.ReceiptStore(root=str(root),
                             remote=_git_remote(tmp_path, "remote-term-off.git"),
                             host="host-a")
    fl = online.flush_retry_queue()
    assert "r-term-off2" in fl["flushed"]
    assert online.lookup("r-term-off2")["receipt"]["state"] == "ANSWERED"


def test_4983_review_r5_remind_unmeasured_does_not_use_stale_cache(tmp_path):
    remote = _git_remote(tmp_path, "remote-remind-unmeasured.git")
    box_b = _remote_store(tmp_path, remote, host="host-b", root="cache-remind-b")
    _open_gate(box_b, "r-remind-stale", origin_thread_id="mcp:rb",
               issue_ref="agent-infra#88", lane_id="lane-remind")
    box_a = _remote_store(tmp_path, remote, host="host-a", root="cache-remind-a")
    assert box_a.transition("r-remind-stale", "ANSWERED")["updated"] is True
    offline_b = qt.ReceiptStore(root=str(tmp_path / "cache-remind-b"),
                                remote=str(tmp_path / "offline-remind.git"), host="host-b")
    by_id = qt.remind(receipt_id="r-remind-stale", store=offline_b)
    assert by_id["found"] is None and by_id["lookup_status"] == "unmeasured"
    assert by_id["reminder"] is None and by_id["refused"] is False
    by_ref = qt.remind(issue_ref="agent-infra#88", store=offline_b)
    assert by_ref["found"] is None and by_ref["lookup_status"] == "unmeasured"
    assert by_ref["reminder"] is None


def test_4983_review_r6_create_and_flush_refuse_different_terminal_state(tmp_path):
    local = qt.ReceiptStore(root=str(tmp_path / "cache-r6-local"), remote="", host="host-a")
    local.create({"receipt_id": "r-r6-l", "origin_thread_id": "mcp:r6l"})
    assert local.transition("r-r6-l", "ANSWERED")["updated"] is True
    bad_create = local.create({"receipt_id": "r-r6-l", "state": "WITHDRAWN",
                               "origin_thread_id": "mcp:r6l"})
    assert bad_create["persist_status"] == "already_terminal_local"
    assert local.get("r-r6-l")["state"] == "ANSWERED"

    root = tmp_path / "cache-r6-flush"
    offline = qt.ReceiptStore(root=str(root), remote=str(tmp_path / "bad-r6.git"),
                              host="host-a")
    offline.create({"receipt_id": "r-r6-f", "origin_thread_id": "mcp:r6f"})
    assert offline.transition("r-r6-f", "ANSWERED")["updated"] is True
    # Queue a stale retry carrying a DIFFERENT terminal state than the local cache.
    offline._queue_retry("r-r6-f", "create", {
        "receipt_id": "r-r6-f", "state": "WITHDRAWN",
        "origin_host": "host-a", "origin_thread_id": "mcp:r6f",
    })
    online = qt.ReceiptStore(root=str(root),
                             remote=_git_remote(tmp_path, "remote-r6-flush.git"),
                             host="host-a")
    fl = online.flush_retry_queue()
    assert any(s["receipt_id"] == "r-r6-f" and s["reason"] == "already_terminal_local"
               for s in fl["skipped"]), fl
    assert not (root / "_retry" / "r-r6-f.json").exists()
    # WITHDRAWN never pushed; the local ANSWERED cache remains visible as unmeasured/local_only.
    shown = online.lookup("r-r6-f")
    assert shown["found"] is None and shown["lookup_status"] == "local_only"
    assert shown["receipt"]["state"] == "ANSWERED"
    assert online.lookup("r-r6-f", ignore_local=True)["found"] is False


def test_4983_review_r6_submit_brief_surface_race_persists_pending_unpin(tmp_path):
    store = _store(tmp_path)
    rid = "r-r6-pin-race"
    store.create({"receipt_id": rid, "route": "HUMAN_APPROVAL",
                  "human_gate": True, "issue_ref": "agent-infra#4983"})

    class _RacePinClient(_FakeT3Client):
        def __init__(self):
            super().__init__(thread_id="mcp:r6-pin", pinned=False, mcp_configured=True)
            self._nest = False

        def organize(self, action, thread_id=None):
            if action == "pin" and not self._nest:
                self._nest = True
                self.calls.append((action, thread_id))
                self.pinned = True
                # Concurrent answer lands while our pin side effect is in flight.
                qt.status(receipt_id=rid, state="ANSWERED", store=store, t3_client=self)
                # Our pin lands AFTER the answer's unpin.
                self.pinned = True
                self._nest = False
                return {}
            return super().organize(action, thread_id)

    client = _RacePinClient()
    res = qt.submit_brief(_t3_valid_brief(), receipt_id=rid, store=store,
                          t3_client=client, prototype_shown=True)
    assert res["refused"] is True, res
    assert any(f["code"] == "receipt_not_open" for f in res["exact_failures"]), res
    saved = store.get(rid)
    assert saved["state"] == "ANSWERED"
    assert saved.get("t3_unpin_pending") is True
    assert saved.get("t3_unpin_pending_threads") == ["mcp:r6-pin"]
    audit_client = _FakeT3Client(thread_id="mcp:r6-pin", pinned=True)
    audit = qt.audit_open_human_gates(store=store, t3_client=audit_client)
    assert audit["ok"] is True, audit
    assert ("unpin", "mcp:r6-pin") in audit_client.calls
    assert store.get(rid)["t3_unpin_pending"] is False


def test_4983_review_r7_stage1_receipt_does_not_global_block_unpin(tmp_path):
    remote = _git_remote(tmp_path, "remote-stage1.git")
    store = _remote_store(tmp_path, remote, host="host-a", root="cache-stage1")
    _open_gate(store, "r-posted", origin_thread_id="mcp:posted", lane_id="lane-posted")
    # Stage-1-shaped receipt: origin_host set, no origin_thread_id, not a submitted brief.
    store.create({"receipt_id": "oq-stage1", "origin_host": "host-a",
                  "lane_id": "lane-posted", "human_gate": True,
                  "route": "HUMAN_APPROVAL"})
    client = _FakeT3Client(thread_id="mcp:posted", pinned=True)
    res = qt.status(receipt_id="r-posted", state="ANSWERED", store=store,
                    t3_client=client)
    assert res["updated"] is True
    assert res["t3_surface"]["action"] == "unpin", res["t3_surface"]
    assert ("unpin", "mcp:posted") in client.calls


def test_4983_review_r7_foreign_same_lane_receipt_not_unpinned(tmp_path):
    remote = _git_remote(tmp_path, "remote-foreign-sibling.git")
    store_a = _remote_store(tmp_path, remote, host="host-a", root="cache-fs-a")
    store_b = _remote_store(tmp_path, remote, host="host-b", root="cache-fs-b")
    _open_gate(store_a, "r-own", origin_thread_id="mcp:own", lane_id="lane-shared")
    sibling = _open_gate(store_b, "r-foreign", origin_thread_id="mcp:foreign",
                         lane_id="lane-shared")
    assert sibling["persist_status"] == "persisted"
    sib = store_b.get("r-foreign")
    sib["t3_surface"] = {"applicable": True, "action": "keep_pinned",
                         "thread_id": "mcp:foreign", "pinned": True}
    store_b.save(sib)
    client = _FakeT3Client(thread_id="mcp:own", pinned=True)
    res = qt.status(receipt_id="r-own", state="ANSWERED", store=store_a,
                    t3_client=client)
    assert res["updated"] is True
    assert res["t3_surface"]["action"] == "unpin"
    assert ("unpin", "mcp:own") in client.calls
    assert ("unpin", "mcp:foreign") not in client.calls
    assert "mcp:foreign" not in (res["receipt"].get("t3_unpin_pending_threads") or [])

    # Audit pending-unpin candidate loop also filters foreign-host siblings.
    term = store_a.create({"receipt_id": "r-own-pending", "origin_host": "host-a",
                           "origin_thread_id": "mcp:own2", "t3_thread_id": "mcp:own2",
                           "lane_id": "lane-shared2", "state": "ANSWERED",
                           "human_gate": True, "brief_submitted": True, "brief_text": "b",
                           "t3_unpin_pending": True,
                           "t3_unpin_pending_threads": ["mcp:own2"]})
    assert term["persist_status"] == "persisted"
    foreign = store_b.create({"receipt_id": "r-foreign2", "origin_host": "host-b",
                              "origin_thread_id": "mcp:foreign2",
                              "t3_thread_id": "mcp:foreign2",
                              "lane_id": "lane-shared2", "state": "OPEN",
                              "human_gate": True, "brief_submitted": True, "brief_text": "b",
                              "t3_surface": {"applicable": True, "action": "keep_pinned",
                                             "thread_id": "mcp:foreign2", "pinned": True}})
    assert foreign["persist_status"] == "persisted"
    class _PerThreadClient:
        def __init__(self, state):
            self.state = dict(state)
            self.calls = []

        def context(self):
            return {"thread_id": "", "in_t3_thread": False,
                    "mcp_configured": True, "mcp_url": "http://127.0.0.1:3773/mcp"}

        def organize(self, action, thread_id=None):
            self.calls.append((action, thread_id))
            if action == "unpin":
                self.state[thread_id] = False
            return {}

        def thread_pinned(self, tid):
            if tid not in self.state:
                return None, "missing"
            return self.state[tid], None

    audit_client = _PerThreadClient({"mcp:own2": True, "mcp:foreign2": True})
    audit = qt.audit_open_human_gates(store=store_a, t3_client=audit_client)
    assert audit["ok"] is True, audit
    assert ("unpin", "mcp:own2") in audit_client.calls
    assert ("unpin", "mcp:foreign2") not in audit_client.calls
    assert audit_client.state["mcp:foreign2"] is True


def test_4983_review_r7_audit_drains_retry_then_unpins(tmp_path):
    remote = _git_remote(tmp_path, "remote-drain-audit.git")
    root = tmp_path / "cache-drain-audit"
    offline = qt.ReceiptStore(root=str(root), remote=str(tmp_path / "offline-drain.git"),
                              host="host-a")
    _open_gate(offline, "r-drain", origin_thread_id="mcp:drain")
    client = _FakeT3Client(thread_id="mcp:drain", pinned=True)
    res = qt.status(receipt_id="r-drain", state="ANSWERED", store=offline,
                    t3_client=client)
    assert res["persist_status"] == "local_only"
    assert (root / "_retry" / "r-drain.json").is_file()
    online = qt.ReceiptStore(root=str(root), remote=remote, host="host-a")
    audit_client = _FakeT3Client(thread_id="mcp:drain", pinned=True)
    audit = qt.audit_open_human_gates(store=online, t3_client=audit_client)
    assert audit["ok"] is True, audit
    assert online.lookup("r-drain")["receipt"]["state"] == "ANSWERED"
    assert ("unpin", "mcp:drain") in audit_client.calls
    assert not (root / "_retry" / "r-drain.json").exists()


def test_4983_review_r7_status_no_thread_reports_store_unreadable(tmp_path):
    root = tmp_path / "cache-no-thread-corrupt"
    root.mkdir()
    (root / "corrupt.json").write_text("{bad", encoding="utf-8")
    store = qt.ReceiptStore(root=str(root), remote="", host="host-a")
    rec = store.create({"receipt_id": "r-no-thread",
                        "human_gate": True, "brief_submitted": True, "brief_text": "b"})
    client = _FakeT3Client(thread_id="", pinned=False, probe_error="no thread")
    res = qt.status(receipt_id=rec["receipt_id"], state="ANSWERED", store=store,
                    t3_client=client)
    assert res["updated"] is True
    assert res["t3_surface"]["ok"] is False
    assert res["t3_surface"]["reason"] == "receipt-store-unreadable"
    assert res["t3_surface"]["error"].startswith("T3_UNPIN_FAILED:")


def test_4983_review_r7_retry_max_attempts_and_cli_helpers(tmp_path):
    root = tmp_path / "cache-max-attempts"
    store = qt.ReceiptStore(root=str(root), remote=str(tmp_path / "bad-max.git"),
                            host="host-a", retry_max_attempts=2)
    store._queue_retry("r-exhausted", "create", {
        "receipt_id": "r-exhausted", "state": "OPEN",
        "origin_host": "host-a", "origin_thread_id": "mcp:exhausted",
    }, attempts=2)
    fl = store.flush_retry_queue()
    assert any(f.get("exhausted") for f in fl["failed"]), fl
    assert not fl["flushed"]
    # CLI helpers: flush-retries and compact are exposed and run against the configured remote.
    remote = _git_remote(tmp_path, "remote-cli-helpers.git")
    env = os.environ.copy()
    env.update({"ORCH_QUESTION_RECEIPT_REMOTE": remote,
                "ORCH_QUESTION_RECEIPT_DIR": str(tmp_path / "cache-cli-helpers"),
                "GIT_ALLOW_PROTOCOL": "file"})
    p_flush = subprocess.run([sys.executable, _MOD_PATH, "flush-retries"],
                             capture_output=True, text=True, env=env)
    assert p_flush.returncode == 0, p_flush.stderr
    assert json.loads(p_flush.stdout)["ok"] is True
    p_comp = subprocess.run([sys.executable, _MOD_PATH, "compact",
                             "--older-than-days", "30"],
                            capture_output=True, text=True, env=env)
    assert p_comp.returncode == 0, p_comp.stderr
    assert json.loads(p_comp.stdout)["ok"] is True


def test_4983_review_r8_local_only_ignores_stale_origin_host_mismatch(tmp_path):
    local = qt.ReceiptStore(root=str(tmp_path / "cache-local-host"), remote="",
                            host="new-hostname")
    # Receipt stamped with an older hostname in the same local-only store.
    rec = local.create({"receipt_id": "r-local-host", "origin_host": "old-hostname",
                        "origin_thread_id": "mcp:local-host",
                        "t3_thread_id": "mcp:local-host",
                        "human_gate": True, "brief_submitted": True, "brief_text": "b"})
    assert rec["persist_status"] == "local_only"
    client = _FakeT3Client(thread_id="mcp:local-host", pinned=True)
    # Local-only audit still verifies OPEN gates (does not silently skip them as foreign).
    bad = qt.audit_open_human_gates(store=local,
                                    t3_client=_FakeT3Client(thread_id="mcp:local-host",
                                                            pinned=False))
    assert bad["ok"] is False and bad["violations"][0]["reason"] == "unpinned"
    # Local-only transition still unpins its own local T3 thread.
    res = qt.status(receipt_id="r-local-host", state="ANSWERED", store=local,
                    t3_client=client)
    assert res["updated"] is True
    assert res["t3_surface"]["action"] == "unpin"
    assert ("unpin", "mcp:local-host") in client.calls


def test_4983_review_r9_local_only_hostname_mismatch_peer_still_blocks_unpin(tmp_path):
    local = qt.ReceiptStore(root=str(tmp_path / "cache-local-host-peer"), remote="",
                            host="new-hostname")
    target = local.create({"receipt_id": "r-old-host", "origin_host": "old-hostname",
                           "lane_id": "lane-x", "origin_thread_id": "mcp:t",
                           "t3_thread_id": "mcp:t", "human_gate": True,
                           "brief_submitted": True, "brief_text": "b"})
    peer = local.create({"receipt_id": "r-new-host", "origin_host": "new-hostname",
                         "lane_id": "lane-x", "origin_thread_id": "mcp:t",
                         "t3_thread_id": "mcp:t", "human_gate": True,
                         "brief_submitted": True, "brief_text": "b"})
    assert target["persist_status"] == peer["persist_status"] == "local_only"
    guard = local.last_open_guard(local.get("r-old-host"), thread_id="mcp:t")
    assert guard["allowed"] is False and guard["remaining"] == ["r-new-host"]

    class _PinnedClient(_FakeT3Client):
        def thread_pinned(self, thread_id):
            return self.pinned, None

    client = _PinnedClient(thread_id="mcp:t", pinned=True, mcp_configured=False)
    res = qt.status(receipt_id="r-old-host", state="ANSWERED", store=local,
                    t3_client=client)
    assert res["t3_surface"]["action"] == "keep_pinned"
    assert res["t3_surface"]["remaining_open_gates"] == ["r-new-host"]
    assert ("unpin", "mcp:t") not in client.calls

    # Retry-queue peer with a stale hostname also blocks in local-only mode.
    local2 = qt.ReceiptStore(root=str(tmp_path / "cache-local-host-retry"), remote="",
                             host="new-hostname")
    t2 = local2.create({"receipt_id": "r-old-host2", "origin_host": "old-hostname",
                        "lane_id": "lane-y", "origin_thread_id": "mcp:t2",
                        "t3_thread_id": "mcp:t2", "human_gate": True,
                        "brief_submitted": True, "brief_text": "b"})
    local2._queue_retry("r-pending-peer", "create", {
        "receipt_id": "r-pending-peer", "state": "OPEN",
        "origin_host": "new-hostname", "lane_id": "lane-y",
        "origin_thread_id": "mcp:t2", "t3_thread_id": "mcp:t2",
        "human_gate": True, "brief_submitted": True, "brief_text": "b",
    })
    guard2 = local2.last_open_guard(local2.get("r-old-host2"), thread_id="mcp:t2")
    assert guard2["allowed"] is False
    assert "r-pending-peer" in guard2["remaining"]


def test_4983_review_r10_lookup_withholds_not_found_on_retry_errors_and_pending(tmp_path):
    remote = _git_remote(tmp_path, "remote-r10-retry.git")
    root = tmp_path / "cache-r10-retry"
    store = qt.ReceiptStore(root=str(root), remote=remote, host="host-a")
    rdir = root / "_retry"
    rdir.mkdir(parents=True, exist_ok=True)
    (rdir / "bad.json").write_bytes(b"\xff\xfe{bad")
    lk = store.lookup("r-missing")
    assert lk["found"] is None and lk["lookup_status"] == "unmeasured"
    assert lk["error"]
    lf = store.lookup_find(issue_ref="agent-infra#missing")
    assert lf["found"] is None and lf["lookup_status"] == "unmeasured"
    (rdir / "bad.json").unlink()
    store._queue_retry("r-pending", "create", {
        "receipt_id": "r-pending", "state": "OPEN", "issue_ref": "agent-infra#pend",
        "origin_host": "host-a", "origin_thread_id": "mcp:pend",
    })
    pending = store.lookup("r-pending")
    assert pending["found"] is None and pending["lookup_status"] == "unmeasured"
    find_pending = store.lookup_find(issue_ref="agent-infra#pend")
    assert find_pending["found"] is None and find_pending["lookup_status"] == "local_only"
    assert find_pending["receipts"][0]["receipt_id"] == "r-pending"


def test_4983_review_r10_shared_no_thread_branch_filters_foreign_sibling(tmp_path):
    remote = _git_remote(tmp_path, "remote-r10-nothread.git")
    store_a = _remote_store(tmp_path, remote, host="host-a", root="cache-r10-a")
    store_b = _remote_store(tmp_path, remote, host="host-b", root="cache-r10-b")
    store_a.create({"receipt_id": "r-nt-target", "lane_id": "lane-nt",
                    "human_gate": True, "brief_submitted": True, "brief_text": "b",
                    "origin_host": "host-a"})
    store_b.create({"receipt_id": "r-nt-foreign", "origin_host": "host-b",
                    "lane_id": "lane-nt", "origin_thread_id": "mcp:b",
                    "t3_thread_id": "mcp:b", "human_gate": True,
                    "brief_submitted": True, "brief_text": "b"})
    client = _FakeT3Client(thread_id="", pinned=False, probe_error="no thread")
    res = qt.status(receipt_id="r-nt-target", state="ANSWERED", store=store_a,
                    t3_client=client)
    assert res["updated"] is True
    assert res["t3_surface"]["reason"] == "no-t3-thread", res["t3_surface"]
    assert res["t3_surface"]["remaining_open_gates"] == []
    assert client.calls == []


def _write_local_receipt(root, rec):
    root.mkdir(parents=True, exist_ok=True)
    (root / (rec["receipt_id"] + ".json")).write_text(
        json.dumps(rec, indent=2, sort_keys=True), encoding="utf-8")


def _synthetic_local_receipt(rid, state="OPEN", **extra):
    rec = {
        "receipt_id": rid,
        "state": state,
        "created_at": "2026-12-20T00:00:00Z",
        "updated_at": "2026-12-20T00:01:00Z",
        "transitions": [{"from": None, "to": "OPEN", "at": "2026-12-20T00:00:00Z"}],
        "human_gate": True,
        "brief_submitted": True,
        "brief_text": "synthetic rollout brief",
        "issue_ref": "example/agent#4983",
        "repo": "example/agent",
        "pr_number": 42,
        "t3_thread_id": "mcp:" + rid,
        "reply_delivery_target": "",
        "custom_rollout_field": "keep-me",
    }
    rec.update(extra)
    return rec


def test_4983_migrate_local_receipts_rollout_terminal_idempotent_and_cli(tmp_path, monkeypatch):
    remote = _git_remote(tmp_path, "remote-rollout.git")
    old_root = tmp_path / "old-local-cache"
    _write_local_receipt(old_root, _synthetic_local_receipt("r-rollout-open",
                                                            reply_delivered_at=None))
    # Canonical terminal must win over a stale local OPEN.
    remote_store = _remote_store(tmp_path, remote, host="host-a", root="cache-rollout-remote")
    _open_gate(remote_store, "r-rollout-terminal",
               origin_thread_id="mcp:r-rollout-terminal", issue_ref="example/agent#1")
    assert remote_store.transition("r-rollout-terminal", "ANSWERED", "remote answered")["updated"]
    _write_local_receipt(old_root, _synthetic_local_receipt("r-rollout-terminal"))
    # Local terminal over canonical OPEN should be imported (not lost).
    _open_gate(remote_store, "r-rollout-local-answer",
               origin_thread_id="mcp:r-rollout-local-answer", issue_ref="example/agent#2")
    _write_local_receipt(old_root, _synthetic_local_receipt(
        "r-rollout-local-answer", state="ANSWERED",
        resolution_note="answered while offline",
        transitions=[{"from": None, "to": "OPEN", "at": "2026-12-20T00:00:00Z"},
                     {"from": "OPEN", "to": "ANSWERED", "at": "2026-12-20T00:00:30Z"}]))

    # Migration must never create T3 alerts/pins.
    monkeypatch.setattr(qt, "_surface_submit_brief_t3",
                        lambda *a, **k: (_ for _ in ()).throw(AssertionError("no T3 alert/pin")))
    store = qt.ReceiptStore(root=str(old_root), remote=remote, host="host-a")
    res = store.migrate_local_receipts()
    assert res["ok"] is True and res["errors"] == [], res
    assert res["migrated"] == ["r-rollout-open"], res
    assert res["updated"] == ["r-rollout-local-answer"], res
    assert any(s["receipt_id"] == "r-rollout-terminal"
               and s["reason"] == "remote_terminal_wins" for s in res["skipped"]), res
    assert res["queued"] == []

    reader = _remote_store(tmp_path, remote, host="host-b", root="cache-rollout-reader")
    open_rec = reader.lookup("r-rollout-open")
    assert open_rec["found"] is True and open_rec["receipt"]["state"] == "OPEN"
    rr = open_rec["receipt"]
    assert rr["origin_host"] == "host-a"
    assert rr["origin_thread_id"] == "mcp:r-rollout-open"
    assert rr["t3_thread_id"] == "mcp:r-rollout-open"
    assert rr["repo"] == "example/agent" and rr["issue_ref"] == "example/agent#4983"
    assert rr["pr_number"] == 42
    assert rr["custom_rollout_field"] == "keep-me"
    assert "reply_delivered_at" in rr and rr["reply_delivery_target"] == ""
    assert reader.lookup("r-rollout-terminal")["receipt"]["state"] == "ANSWERED"
    assert json.loads((old_root / "r-rollout-terminal.json").read_text(
        encoding="utf-8"))["state"] == "ANSWERED"
    local_ans = reader.lookup("r-rollout-local-answer")
    assert local_ans["found"] is True and local_ans["receipt"]["state"] == "ANSWERED"
    assert local_ans["receipt"]["resolution_note"] == "answered while offline"

    epoch_before = json.loads(_git_show(remote, qt.TOMBSTONE_REF, "tombstones.json"))["epoch"]
    res2 = store.migrate_local_receipts()
    assert res2["ok"] is True and res2["migrated"] == [] and res2["updated"] == []
    assert res2["queued"] == [] and res2["errors"] == []
    epoch_after = json.loads(_git_show(remote, qt.TOMBSTONE_REF, "tombstones.json"))["epoch"]
    assert epoch_after == epoch_before
    refs = _git_ls(remote)
    assert sum(1 for r in refs if r == "refs/owner-questions/r-rollout-open") == 1
    listed = qt.list_open_receipts(store=reader)
    assert listed["exit_code"] == 10
    assert listed["receipts"][0]["receipt_id"] == "r-rollout-open"
    assert listed["receipts"][0]["repo"] == "example/agent"
    assert listed["receipts"][0]["pr_number"] == 42
    filtered = qt.list_open_receipts(store=reader, repo="example/agent", pr_number=42)
    assert filtered["receipts"][0]["receipt_id"] == "r-rollout-open"
    assert qt.list_open_receipts(store=reader, repo="other/repo")["receipts"] == []
    st = qt.status(receipt_id="r-rollout-open", store=reader)
    assert st["found"] is True and st["receipt"]["pr_number"] == 42

    # CLI migrate-local is idempotent on a fresh synthetic local root.
    remote2 = _git_remote(tmp_path, "remote-rollout-cli.git")
    root2 = tmp_path / "old-local-cli"
    _write_local_receipt(root2, _synthetic_local_receipt("r-rollout-cli"))
    env = os.environ.copy()
    env.update({"ORCH_QUESTION_RECEIPT_REMOTE": remote2,
                "ORCH_QUESTION_RECEIPT_DIR": str(root2),
                "GIT_ALLOW_PROTOCOL": "file"})
    for key in ("ORCH_QUESTION_RECEIPT_HOST", "ORCH_HOST_NAME"):
        env.pop(key, None)
    p1 = subprocess.run([sys.executable, _MOD_PATH, "migrate-local"],
                        capture_output=True, text=True, env=env)
    assert p1.returncode == 0, p1.stderr
    d1 = json.loads(p1.stdout)
    assert d1["migrated"] == ["r-rollout-cli"] and d1["queued"] == []
    assert "refs/owner-questions/r-rollout-cli" in _git_ls(remote2)
    ep1 = json.loads(_git_show(remote2, qt.TOMBSTONE_REF, "tombstones.json"))["epoch"]
    p2 = subprocess.run([sys.executable, _MOD_PATH, "migrate-local"],
                        capture_output=True, text=True, env=env)
    assert p2.returncode == 0
    d2 = json.loads(p2.stdout)
    assert d2["migrated"] == [] and d2["skipped"]
    ep2 = json.loads(_git_show(remote2, qt.TOMBSTONE_REF, "tombstones.json"))["epoch"]
    assert ep2 == ep1


def test_4983_migrate_local_receipts_offline_queues_visible_and_abstains(tmp_path):
    old_root = tmp_path / "old-local-offline"
    rec = _synthetic_local_receipt(
        "r-rollout-offline", repo="example/agent", pr_number=77,
        reply_delivered_at="2026-12-20T01:00:00Z",
        reply_delivery_target="pi-cell-2:mcp:r-rollout-offline")
    _write_local_receipt(old_root, rec)
    offline = qt.ReceiptStore(root=str(old_root),
                              remote=str(tmp_path / "unreachable-rollout.git"),
                              host="host-a")
    res = offline.migrate_local_receipts()
    assert res["ok"] is True and res["complete"] is False, res
    assert res["migrated"] == [] and res["queued"] == ["r-rollout-offline"], res
    retry = old_root / "_retry" / "r-rollout-offline.json"
    assert retry.is_file()
    payload = json.loads(retry.read_text(encoding="utf-8"))
    assert payload["receipt"]["repo"] == "example/agent"
    assert payload["receipt"]["pr_number"] == 77
    assert payload["receipt"]["reply_delivered_at"] == "2026-12-20T01:00:00Z"
    assert payload["receipt"]["reply_delivery_target"] == "pi-cell-2:mcp:r-rollout-offline"

    lk = offline.lookup("r-rollout-offline")
    assert lk["found"] is None and lk["lookup_status"] == "unmeasured"
    assert lk["receipt"]["receipt_id"] == "r-rollout-offline"
    st = qt.status(receipt_id="r-rollout-offline", store=offline)
    assert st["found"] is None and st["lookup_status"] == "unmeasured"
    assert st["receipt"]["receipt_id"] == "r-rollout-offline"
    listed = qt.list_open_receipts(store=offline)
    assert listed["exit_code"] == 3 and listed["authoritative"] is False
    assert [row["receipt_id"] for row in listed["receipts"]] == ["r-rollout-offline"]
    assert listed["receipts"][0]["reply_delivered_at"] == "2026-12-20T01:00:00Z"

    # Remote unconfigured abstains without pretending the receipt was migrated.
    local_only = qt.ReceiptStore(root=str(tmp_path / "local-only-rollout"), remote="",
                                 host="host-a")
    _write_local_receipt(tmp_path / "local-only-rollout",
                         _synthetic_local_receipt("r-local-only"))
    res_local = local_only.migrate_local_receipts()
    assert res_local["ok"] is False and res_local["remote"] is False
    assert "remote not configured" in res_local.get("error", "")

    # Once the remote is reachable, the queued receipt flushes exactly once.
    remote = _git_remote(tmp_path, "remote-rollout-flush.git")
    online = qt.ReceiptStore(root=str(old_root), remote=remote, host="host-a")
    fl = online.flush_retry_queue()
    assert "r-rollout-offline" in fl["flushed"], fl
    assert not retry.exists()
    canon = online.lookup("r-rollout-offline")
    assert canon["found"] is True and canon["receipt"]["pr_number"] == 77
    assert canon["receipt"]["reply_delivery_target"] == "pi-cell-2:mcp:r-rollout-offline"


def test_4983_wave2_metadata_reply_delivery_and_submit_brief_preserved(tmp_path):
    remote = _git_remote(tmp_path, "remote-wave2-meta.git")
    store = _remote_store(tmp_path, remote, host="host-a", root="cache-wave2-meta")
    rec = store.create({
        "receipt_id": "r-wave2", "state": "OPEN",
        "repo": "example/agent", "issue_ref": "agent-infra#4983", "pr_number": 42,
        "t3_thread_id": "mcp:wave2", "origin_thread_id": "mcp:wave2",
        "human_gate": True, "brief_submitted": True, "brief_text": "synthetic brief",
    })
    assert rec["persisted_remotely"] is True
    canon = store.lookup("r-wave2")["receipt"]
    assert canon["origin_host"] == "host-a"
    assert canon["t3_thread_id"] == "mcp:wave2"
    assert canon["repo"] == "example/agent" and canon["pr_number"] == 42
    assert canon["reply_delivered_at"] is None and canon["reply_delivery_target"] == ""

    # A partial save must not drop Wave-2 metadata from the canonical receipt.
    saved = store.save({"receipt_id": "r-wave2", "state": "OPEN",
                        "resolution_note": "partial metadata update"})
    assert saved["persisted_remotely"] is True
    canon2 = store.lookup("r-wave2")["receipt"]
    assert canon2["repo"] == "example/agent" and canon2["pr_number"] == 42
    assert canon2["t3_thread_id"] == "mcp:wave2" and canon2["origin_host"] == "host-a"
    assert canon2["resolution_note"] == "partial metadata update"

    first = store.mark_reply_delivered("r-wave2", target="pi-cell-2:mcp:wave2",
                                       delivered_at="2026-12-20T02:00:00Z")
    assert first["delivered"] is True and first["already_delivered"] is False
    second = store.mark_reply_delivered("r-wave2", target="other-target",
                                        delivered_at="2026-12-20T03:00:00Z")
    assert second["delivered"] is False and second["already_delivered"] is True
    assert second["reply_delivered_at"] == "2026-12-20T02:00:00Z"
    assert second["reply_delivery_target"] == "pi-cell-2:mcp:wave2"
    canon3 = store.lookup("r-wave2")["receipt"]
    assert canon3["reply_delivered_at"] == "2026-12-20T02:00:00Z"
    assert canon3["reply_delivery_target"] == "pi-cell-2:mcp:wave2"

    # A stale copy without the delivery marker must not erase it.
    stale = dict(canon3)
    stale.pop("reply_delivered_at", None)
    stale.pop("reply_delivery_target", None)
    stale["resolution_note"] = "stale save after delivery"
    store.save(stale)
    canon4 = store.lookup("r-wave2")["receipt"]
    assert canon4["reply_delivered_at"] == "2026-12-20T02:00:00Z"
    assert canon4["reply_delivery_target"] == "pi-cell-2:mcp:wave2"

    # Transition + compaction preserve metadata and delivery tracking.
    assert store.transition("r-wave2", "ANSWERED", "synthetic answer")["updated"] is True
    tr_rec = store.lookup("r-wave2")["receipt"]
    assert tr_rec["repo"] == "example/agent" and tr_rec["pr_number"] == 42
    assert tr_rec["reply_delivered_at"] == "2026-12-20T02:00:00Z"
    cmp = store.compact_terminal(30, now=time.time() + 100000 * 86400)
    assert cmp["ok"] is True and "r-wave2" in cmp["compacted"]
    arch = store.lookup("r-wave2")
    assert arch["lookup_status"] == "archived"
    assert arch["receipt"]["repo"] == "example/agent"
    assert arch["receipt"]["reply_delivery_target"] == "pi-cell-2:mcp:wave2"

    # submit_brief preserves repo/pr_number/t3_thread_id metadata on its receipt.
    client = _FakeT3Client(thread_id="mcp:wave2-submit", pinned=False, mcp_configured=False)
    sub = qt.submit_brief(_t3_valid_brief(), route="HUMAN_APPROVAL",
                          issue_ref="agent-infra#4983", lane_id="lane-wave2",
                          repo="example/agent", pr_number=88,
                          store=store, t3_client=client, prototype_shown=True)
    assert sub["refused"] is False, sub
    sub_rec = store.lookup(sub["receipt_id"])["receipt"]
    assert sub_rec["repo"] == "example/agent" and sub_rec["pr_number"] == 88
    assert sub_rec["t3_thread_id"] == "mcp:wave2-submit"
    assert sub_rec["origin_thread_id"] == "mcp:wave2-submit"
    assert sub_rec["origin_host"] == "host-a"


def test_4983_review_r11_flush_and_migration_preserve_metadata_when_retry_or_canonical_open(tmp_path):
    # 1) flush_retry_queue must merge canonical metadata/reply marker into a stale queued update.
    remote = _git_remote(tmp_path, "remote-r11-flush-meta.git")
    store_a = _remote_store(tmp_path, remote, host="host-a", root="cache-r11-a")
    store_a.create({"receipt_id": "r-r11-flush", "repo": "example/agent",
                    "issue_ref": "agent-infra#4983", "pr_number": 42,
                    "t3_thread_id": "mcp:r11", "origin_thread_id": "mcp:r11",
                    "human_gate": True, "brief_submitted": True, "brief_text": "b"})
    assert store_a.mark_reply_delivered("r-r11-flush", target="target-a",
                                        delivered_at="2026-12-20T02:00:00Z")["delivered"] is True
    store_b = _remote_store(tmp_path, remote, host="host-b", root="cache-r11-b")
    store_b._queue_retry("r-r11-flush", "update", {
        "receipt_id": "r-r11-flush", "state": "OPEN", "resolution_note": "stale offline",
        "origin_host": "host-b", "origin_thread_id": "mcp:r11",
        "repo": "example/stale-repo", "pr_number": 999,
        "reply_delivered_at": "2026-12-19T00:00:00Z",
        "reply_delivery_target": "stale-target",
    })
    fl = store_b.flush_retry_queue()
    assert "r-r11-flush" in fl["flushed"], fl
    canon = store_a.lookup("r-r11-flush")["receipt"]
    assert canon["origin_host"] == "host-a"
    assert canon["repo"] == "example/agent" and canon["pr_number"] == 42
    assert canon["reply_delivered_at"] == "2026-12-20T02:00:00Z"
    assert canon["reply_delivery_target"] == "target-a"
    assert canon["resolution_note"] == "stale offline"

    # 2) Migration when both local and canonical are OPEN must import local metadata/marker
    # instead of treating canonical's empty defaults as authoritative.
    remote2 = _git_remote(tmp_path, "remote-r11-migrate-meta.git")
    store_a2 = _remote_store(tmp_path, remote2, host="host-a", root="cache-r11-m2-a")
    store_a2.create({"receipt_id": "r-r11-open", "human_gate": True,
                     "brief_submitted": True, "brief_text": "b"})
    old_root = tmp_path / "old-local-r11"
    _write_local_receipt(old_root, _synthetic_local_receipt(
        "r-r11-open", state="OPEN", repo="example/local-repo", pr_number=123,
        reply_delivered_at="2026-12-20T04:00:00Z",
        reply_delivery_target="target-local"))
    mig = qt.ReceiptStore(root=str(old_root), remote=remote2, host="host-b")
    res = mig.migrate_local_receipts()
    assert res["ok"] is True and res["updated"] == ["r-r11-open"], res
    reader = _remote_store(tmp_path, remote2, host="host-c", root="cache-r11-m2-c")
    migrated = reader.lookup("r-r11-open")["receipt"]
    assert migrated["repo"] == "example/local-repo" and migrated["pr_number"] == 123
    assert migrated["reply_delivered_at"] == "2026-12-20T04:00:00Z"
    assert migrated["reply_delivery_target"] == "target-local"
    res2 = mig.migrate_local_receipts()
    assert res2["updated"] == [] and any(s["receipt_id"] == "r-r11-open"
                                         for s in res2["skipped"])


def test_4983_review_r11_unmigrated_local_receipt_visible_before_rollout_migration(tmp_path):
    remote = _git_remote(tmp_path, "remote-r11-pending-local.git")
    root = tmp_path / "old-local-r11-pending"
    _write_local_receipt(root, _synthetic_local_receipt(
        "r-r11-pending", repo="example/agent", pr_number=55))
    store = qt.ReceiptStore(root=str(root), remote=remote, host="host-a")
    lk = store.lookup("r-r11-pending")
    assert lk["found"] is None and lk["lookup_status"] == "local_only"
    assert lk["authoritative"] is False
    assert lk["receipt"]["receipt_id"] == "r-r11-pending"
    st = qt.status(receipt_id="r-r11-pending", store=store)
    assert st["found"] is None and st["receipt"]["receipt_id"] == "r-r11-pending"
    st_ref = qt.status(issue_ref="example/agent#4983", store=store)
    assert st_ref["found"] is None and st_ref["receipt"]["receipt_id"] == "r-r11-pending"
    listed = qt.list_open_receipts(store=store)
    assert listed["exit_code"] == 3 and listed["authoritative"] is False
    assert listed["lookup_status"] == "local_only"
    assert [row["receipt_id"] for row in listed["receipts"]] == ["r-r11-pending"]
    assert not (root / "_retry" / "r-r11-pending.json").exists()
    assert "refs/owner-questions/r-r11-pending" not in _git_ls(remote)


def test_4983_review_r12_local_open_visible_even_when_canonical_has_matching_ref(tmp_path):
    remote = _git_remote(tmp_path, "remote-r12-local-match.git")
    remote_store = _remote_store(tmp_path, remote, host="host-a", root="cache-r12-remote")
    _open_gate(remote_store, "r-r12-canon-term", origin_thread_id="mcp:r12c",
               issue_ref="example/agent#4983")
    assert remote_store.transition("r-r12-canon-term", "ANSWERED")["updated"] is True
    root = tmp_path / "old-local-r12"
    _write_local_receipt(root, _synthetic_local_receipt(
        "r-r12-local-open", issue_ref="example/agent#4983",
        updated_at="2026-12-27T00:00:00Z"))
    store = qt.ReceiptStore(root=str(root), remote=remote, host="host-b")
    lf = store.lookup_find(issue_ref="example/agent#4983")
    ids = {str(r.get("receipt_id") or "") for r in lf["receipts"]}
    assert {"r-r12-canon-term", "r-r12-local-open"} <= ids
    assert lf["found"] is None and lf["authoritative"] is False
    assert lf["lookup_status"] == "local_only"
    st = qt.status(issue_ref="example/agent#4983", store=store)
    assert st["found"] is None
    assert "r-r12-local-open" in {r["receipt_id"] for r in st["receipts"]}
    listed = qt.list_open_receipts(store=store)
    assert listed["exit_code"] == 3
    assert [row["receipt_id"] for row in listed["receipts"]] == ["r-r12-local-open"]
    # Reminder lookup can still find the unmigrated OPEN local rollout gate.
    rem = qt.remind(issue_ref="example/agent#4983", store=store)
    assert rem["refused"] is False and rem["receipt_id"] == "r-r12-local-open"


def test_4983_review_r13_retry_only_open_visible_to_lookup_find_and_remind(tmp_path):
    remote = _git_remote(tmp_path, "remote-r13-retry-open.git")
    remote_store = _remote_store(tmp_path, remote, host="host-a", root="cache-r13-remote")
    _open_gate(remote_store, "r-r13-canon-term", origin_thread_id="mcp:r13c",
               issue_ref="example/agent#4983")
    assert remote_store.transition("r-r13-canon-term", "ANSWERED")["updated"] is True
    root = tmp_path / "local-r13"
    store = qt.ReceiptStore(root=str(root), remote=remote, host="host-b")
    brief = {
        "title": "Choose the rollout order",
        "gate_type": "decision",
        "context": "Two rollout orders are viable for the next release.",
        "options": ["Option 1: canary first", "Option 2: all cells first"],
        "research_and_contradiction_check": "No prior rollout decision applies.",
        "recommendation": "Option 1, because it bounds blast radius.",
    }
    retry_rec = _synthetic_local_receipt(
        "r-r13-retry-open", issue_ref="example/agent#4983", brief=brief,
        ux_prototype_required=False)
    store._queue_retry("r-r13-retry-open", "create", retry_rec)
    lf = store.lookup_find(issue_ref="example/agent#4983")
    assert lf["found"] is None and lf["lookup_status"] == "local_only"
    assert lf["authoritative"] is False
    ids = {r["receipt_id"] for r in lf["receipts"]}
    assert {"r-r13-canon-term", "r-r13-retry-open"} <= ids
    rem = qt.remind(issue_ref="example/agent#4983", store=store)
    assert rem["refused"] is False and rem["receipt_id"] == "r-r13-retry-open"
    assert rem["reminder"]
    listed = qt.list_open_receipts(store=store)
    assert listed["exit_code"] == 3
    assert [row["receipt_id"] for row in listed["receipts"]] == ["r-r13-retry-open"]


def test_4993_keys_env_fallback_for_default_receipt_store(tmp_path, monkeypatch):
    """#4993: MCP servers launched without the env still resolve the shared remote from keys.env."""
    home = os.environ["HOME"]
    keys_dir = os.path.join(home, ".pi", "agent")
    os.makedirs(keys_dir, exist_ok=True)
    remote = str(tmp_path / "keys-remote.git")
    with open(os.path.join(keys_dir, "keys.env"), "w", encoding="utf-8") as fh:
        fh.write("# comment line\n")
        fh.write("OTHER_KEY=ignored\n")
        fh.write('export ORCH_QUESTION_RECEIPT_REMOTE="%s"\n' % remote)
    store = qt.ReceiptStore()
    assert store.remote == remote
    assert store.root == os.path.join(home, ".pi", "agent", "state", "owner-questions")

    # Single quotes and a later duplicate assignment (last wins), and export -p's `declare -x` shape.
    remote2 = str(tmp_path / "keys-remote-2.git")
    with open(os.path.join(keys_dir, "keys.env"), "w", encoding="utf-8") as fh:
        fh.write("ORCH_QUESTION_RECEIPT_REMOTE='%s'\n" % remote)
        fh.write("ORCH_QUESTION_RECEIPT_REMOTE=%s\n" % remote2)
    assert qt.ReceiptStore().remote == remote2
    with open(os.path.join(keys_dir, "keys.env"), "w", encoding="utf-8") as fh:
        fh.write('declare -x ORCH_QUESTION_RECEIPT_REMOTE="%s"\n' % remote)
    assert qt.ReceiptStore().remote == remote
    # The cell-style top-level ~/keys.env also resolves when the .pi/agent file has no value.
    os.unlink(os.path.join(keys_dir, "keys.env"))
    with open(os.path.join(home, "keys.env"), "w", encoding="utf-8") as fh:
        fh.write("export ORCH_QUESTION_RECEIPT_REMOTE=%s\n" % remote2)
    assert qt.ReceiptStore().remote == remote2
    # An empty ORCH_QUESTION_RECEIPT_DIR resolves the default root, so the fallback still applies.
    monkeypatch.setenv("ORCH_QUESTION_RECEIPT_DIR", "")
    assert qt.ReceiptStore().remote == remote2
    monkeypatch.delenv("ORCH_QUESTION_RECEIPT_DIR", raising=False)
    os.unlink(os.path.join(home, "keys.env"))
    # Keep a live sentinel keys.env so the override/root guards are discriminating below.
    with open(os.path.join(keys_dir, "keys.env"), "w", encoding="utf-8") as fh:
        fh.write("ORCH_QUESTION_RECEIPT_REMOTE=%s\n" % remote)

    # Explicit empty env value disables the fallback (local-only override).
    monkeypatch.setenv("ORCH_QUESTION_RECEIPT_REMOTE", "")
    assert qt.ReceiptStore().remote == ""
    monkeypatch.delenv("ORCH_QUESTION_RECEIPT_REMOTE", raising=False)
    assert qt.ReceiptStore().remote == remote

    # A custom root (arg or ORCH_QUESTION_RECEIPT_DIR) keeps isolated tests local-only.
    assert qt.ReceiptStore(root=str(tmp_path / "custom-root")).remote == ""
    monkeypatch.setenv("ORCH_QUESTION_RECEIPT_DIR", str(tmp_path / "env-root"))
    assert qt.ReceiptStore().remote == ""
    monkeypatch.delenv("ORCH_QUESTION_RECEIPT_DIR", raising=False)


def test_4993_keys_env_malformed_or_missing_fails_soft_to_local_only(tmp_path):
    home = os.environ["HOME"]
    keys_dir = os.path.join(home, ".pi", "agent")
    os.makedirs(keys_dir, exist_ok=True)
    keys_path = os.path.join(keys_dir, "keys.env")

    # Missing file: local-only, no exception.
    if os.path.exists(keys_path):
        os.unlink(keys_path)
    store = qt.ReceiptStore()
    assert store.remote == ""

    # Malformed file: no crash, no shell execution, local-only.
    with open(keys_path, "w", encoding="utf-8") as fh:
        fh.write("this is not an assignment\n")
        fh.write("ORCH_QUESTION_RECEIPT_REMOTE\n")
        fh.write("export ORCH_QUESTION_RECEIPT_REMOTE=first\n")
        fh.write("export ORCH_QUESTION_RECEIPT_REMOTE=\n")
    store = qt.ReceiptStore()
    assert store.remote == ""

    # A shell-substitution-looking value is taken literally, never executed.
    marker = tmp_path / "must-not-exist"
    with open(keys_path, "w", encoding="utf-8") as fh:
        fh.write("ORCH_QUESTION_RECEIPT_REMOTE=$(touch %s)\n" % marker)
    store = qt.ReceiptStore()
    assert not marker.exists()
    assert store.remote == "$(touch %s)" % marker


def test_4993_keys_env_probes_home_and_rejects_writable_file(tmp_path, monkeypatch):
    cell_home = tmp_path / "cell-home"
    user_home = tmp_path / "user-home"
    cell_home.mkdir()
    (user_home / ".pi" / "agent").mkdir(parents=True)
    remote = str(tmp_path / "home-keys-remote.git")
    keys_path = user_home / ".pi" / "agent" / "keys.env"
    keys_path.write_text("ORCH_QUESTION_RECEIPT_REMOTE=%s\n" % remote, encoding="utf-8")
    monkeypatch.setenv("CELL_HOME", str(cell_home))
    monkeypatch.setenv("HOME", str(user_home))
    # A group/world-writable keys.env is refused (not trusted as a credential/config source).
    os.chmod(keys_path, 0o666)
    assert qt.ReceiptStore().remote == ""
    os.chmod(keys_path, 0o600)
    assert qt.ReceiptStore().remote == remote
    # Wrong owner is refused too.
    real_geteuid = os.geteuid
    monkeypatch.setattr(qt.os, "geteuid", lambda: os.stat(keys_path).st_uid + 1)
    assert qt.ReceiptStore().remote == ""
    monkeypatch.setattr(qt.os, "geteuid", real_geteuid)
    assert qt.ReceiptStore().remote == remote
    # A CELL_HOME-only keys.env (with no HOME keys.env) is probed independently.
    cell_remote = str(tmp_path / "cell-keys-remote.git")
    (cell_home / ".pi" / "agent").mkdir(parents=True)
    (cell_home / ".pi" / "agent" / "keys.env").write_text(
        "ORCH_QUESTION_RECEIPT_REMOTE=%s\n" % cell_remote, encoding="utf-8")
    os.unlink(keys_path)
    assert qt.ReceiptStore().remote == cell_remote


def test_4993_list_open_repo_filter_keeps_empty_repo_receipts(tmp_path):
    remote = _git_remote(tmp_path, "remote-empty-repo.git")
    store = _remote_store(tmp_path, remote, host="host-a", root="cache-empty-repo")
    _open_gate(store, "r-empty-repo", origin_thread_id="mcp:empty",
               issue_ref="agent-infra#4993")
    zero = qt.ReceiptStore(root=str(tmp_path / "empty-repo-zero"), remote=remote,
                           host="host-b")
    listed = qt.list_open_receipts(store=zero, pr="4993", repo="daniel-ospina/agent-infra")
    assert listed["exit_code"] == 10, listed
    assert [r["receipt_id"] for r in listed["receipts"]] == ["r-empty-repo"]
    assert listed["receipts"][0]["repo"] == ""
    other = qt.list_open_receipts(store=zero, pr="4993", repo="daniel-ospina/tortoise")
    assert other["receipts"] == []


def _git_batch_refs(tmp_path, remote_name="remote-batch.git", count=3):
    remote = _git_remote(tmp_path, remote_name)
    refs, contents = [], []
    for i in range(count):
        ref = "refs/owner-questions/r-batch-%d" % i
        data = ('{"receipt_id":"r-batch-%d","state":"OPEN"}' % i).encode("utf-8")
        _git_push_file(remote, ref, "receipt.json", data)
        refs.append(ref)
        contents.append(data)
    mapping, err = qt._git_ls_remote(remote, ["refs/owner-questions/*"])
    assert err is None, err
    specs = [(ref, mapping[ref], "receipt.json") for ref in refs]
    return remote, refs, contents, specs


def test_4993_git_fetch_files_batches_refspecs_into_one_fetch(tmp_path, monkeypatch):
    remote, refs, contents, specs = _git_batch_refs(tmp_path, count=3)
    real = qt._run_git
    fetch_calls = []

    def spy(args, **kw):
        if args and args[0] == "fetch":
            fetch_calls.append(list(args))
        return real(args, **kw)

    monkeypatch.setattr(qt, "_run_git", spy)
    files = qt._git_fetch_files(str(tmp_path / "cache"), remote, specs)
    assert len(fetch_calls) == 1, fetch_calls
    assert all(("+%s:refs/oq-read/" % ref) in " ".join(fetch_calls[0]) for ref in refs)
    for ref, data in zip(refs, contents):
        assert files[ref] == data

    # Chunking keeps each batch <= GIT_FETCH_BATCH_SIZE (2 here for 3 refs -> 2 fetches).
    fetch_calls.clear()
    monkeypatch.setattr(qt, "GIT_FETCH_BATCH_SIZE", 2)
    files2 = qt._git_fetch_files(str(tmp_path / "cache2"), remote, specs)
    assert len(fetch_calls) == 2, fetch_calls
    assert all(files2[ref] == data for ref, data in zip(refs, contents))


def test_4993_git_fetch_files_preserves_ref_moved(tmp_path):
    remote, refs, _contents, specs = _git_batch_refs(tmp_path, count=1)
    stale = "0" * 40
    with pytest.raises(qt._RefMoved):
        qt._git_fetch_files(str(tmp_path / "cache-stale"), remote,
                            [(refs[0], stale, "receipt.json")])


def test_4993_git_fetch_files_batch_failure_falls_back_per_ref(tmp_path, monkeypatch):
    remote, refs, contents, specs = _git_batch_refs(tmp_path, count=2)
    real = qt._run_git
    fetch_calls = []

    def fail_batches(args, **kw):
        if args and args[0] == "fetch":
            fetch_calls.append(list(args))
            if sum(1 for a in args if a.startswith("+")) > 1:
                return 128, b"", b"batch refused"
        return real(args, **kw)

    monkeypatch.setattr(qt, "_run_git", fail_batches)
    files = qt._git_fetch_files(str(tmp_path / "cache-fb"), remote, specs)
    assert len(fetch_calls) == 3, fetch_calls  # 1 failed batch + 2 per-ref fallbacks
    assert all(files[ref] == data for ref, data in zip(refs, contents))

    # Per-ref failure keeps the exact _GitOpError attribution when the ref did not move.
    monkeypatch.setattr(qt, "_ref_moved", lambda remote_, ref, sha: False)

    def fail_one(args, **kw):
        if args and args[0] == "fetch" and any("+%s:" % refs[0] in a for a in args):
            return 128, b"", b"denied"
        return real(args, **kw)

    monkeypatch.setattr(qt, "_run_git", fail_one)
    with pytest.raises(qt._GitOpError) as exc_info:
        qt._git_fetch_files(str(tmp_path / "cache-err"), remote, specs)
    assert "git fetch %s failed: denied" % refs[0] in str(exc_info.value)


# ── #5016: structural pending-decision predicate, unified contract, targeted readback ────────

def test_5016_structural_pending_decision_predicate_and_controls():
    rem = "Review finished. Feature #123 remains pending your decision. No runtime changes made."
    assert qt.is_pending_decision_reminder(rem) is True
    codes = {f["code"] for f in qt.lint_reminder(rem)}
    assert "mixed_status_and_decision" in codes
    assert "unexplained_issue_pointer" in codes
    assert "pending_ask_without_recommendation" in codes

    # Plain status controls stay completely quiet.
    assert qt.is_pending_decision_reminder("Review finished. No runtime changes made.") is False
    assert qt.lint_reminder("Review finished. No runtime changes made.") == []

    # Negated / closed / superseded decisions stay quiet.
    for quiet in (
        "Feature #123 is no longer pending your decision.",
        "Feature #123 was answered and resolved yesterday.",
        "The prior choice on #123 is superseded by the merged change.",
    ):
        assert qt.is_pending_decision_reminder(quiet) is False, quiet


def test_5016_native_handoff_contract_and_targeted_readback(tmp_path, monkeypatch):
    monkeypatch.delenv("ORCH_T3_CLI_TIMEOUT_S", raising=False)
    assert qt.T3_CLI_TIMEOUT_S == 10.0

    cli_calls = []

    def fake_cli(argv):
        cli_calls.append(list(argv))
        if argv[1:3] == ["thread", "show"]:
            return 0, json.dumps({
                "thread": {"threadId": argv[3], "projectId": "proj-1", "title": "Pricing review"},
                "messages": [], "error": None,
            }), ""
        if argv[1:3] == ["thread", "list"]:
            return 0, json.dumps([
                {"threadId": "mcp:t-a", "pinned": True},
                {"threadId": "mcp:t-b", "pinned": False},
            ]), ""
        return 1, "", "unexpected"

    no_conn = qt.T3ThreadClient(
        env={"T3CODE_THREAD_ID": "mcp:t-a", "PATH": "/usr/bin:/bin"}, run_cli=fake_cli)
    store = _store(tmp_path)
    res = qt.submit_brief(_t3_valid_brief(), route="HUMAN_APPROVAL",
                          store=store, t3_client=no_conn, prototype_shown=True)
    assert res["refused"] is False
    assert res["outcome"] == "persisted_pending_native_surface"
    assert res["persisted"] is True and res["surface_complete"] is False
    assert res["do_not_resubmit"] is True
    assert res["next_action"] == "execute_native_t3_organize_and_verify"
    assert res["t3_surface"]["status"] == "native_action_required"
    assert res["t3_surface"]["reason"] == "no-local-t3-write-connection"
    assert res["visible_reply_contract"]["do_not_relabel_choices"] is True
    assert res["native_action_required"]["verify"]["arguments"]["limit"] == 10
    if any(c[1:3] == ["thread", "show"] for c in cli_calls):
        assert res["native_action_required"]["verify"]["arguments"]["projectId"] == "proj-1"
        assert res["native_action_required"]["verify"]["arguments"]["titleContains"] == "Pricing review"

    # CLI project thread list is cached per project across multiple thread_pinned probes.
    cli_calls.clear()
    c2 = qt.T3ThreadClient(env={"PATH": "/usr/bin:/bin"}, run_cli=fake_cli)
    # Force _t3_find_cli to resolve on CI/macOS even if t3 absent.
    monkeypatch.setattr(qt, "_t3_find_cli", lambda _env=None: "/usr/bin/t3")
    assert c2.thread_pinned("mcp:t-a", project_id="proj-1") == (True, None)
    assert c2.thread_pinned("mcp:t-b", project_id="proj-1") == (False, None)
    assert sum(1 for c in cli_calls if c[1:3] == ["thread", "list"]) == 1

    # Single-receipt audit does NOT call store.scan().
    def fail_scan():
        raise AssertionError("single-receipt audit must not run full scan")

    monkeypatch.setattr(store, "scan", fail_scan)
    audit = qt.audit_open_human_gates(
        store=store, t3_client=c2, receipt_id=res["receipt_id"])
    assert audit["ok"] is True and audit["checked"] == 1 and audit["pinned"] == 1


def test_5016_reconcile_native_surface_and_confirmed_unpinned_reason(tmp_path):
    store = _store(tmp_path)
    no_conn = _FakeT3Client(mcp_configured=False, thread_id="mcp:t-rec")
    a = qt.submit_brief(_t3_valid_brief(), route="HUMAN_APPROVAL", lane_id="lane-rec",
                        store=store, t3_client=no_conn, prototype_shown=True)
    rid = a["receipt_id"]
    # Refuses wrong thread or non-boolean pinned or empty verifier.
    assert qt.reconcile_native_surface(
        rid, thread_id="mcp:wrong", pinned=True, verified_by="hook", store=store)["ok"] is False
    assert qt.reconcile_native_surface(
        rid, thread_id="mcp:t-rec", pinned="yes", verified_by="hook", store=store)["ok"] is False
    assert qt.reconcile_native_surface(
        rid, thread_id="mcp:t-rec", pinned=True, verified_by="", store=store)["ok"] is False

    # Heals OPEN receipt after verified pin readback.
    healed = qt.reconcile_native_surface(
        rid, thread_id="mcp:t-rec", pinned=True, verified_by="codex_stop_hook", store=store)
    assert healed["ok"] is True and healed["updated"] is True
    rec = store.get(rid)
    assert rec["t3_surface"]["pinned"] is True and rec["t3_surface"]["native"] is True
    assert "native_action_required" not in rec["t3_surface"]

    # Peer OPEN gate blocks unpin reconciliation cleanly.
    b = qt.submit_brief(_t3_valid_brief(), route="HUMAN_APPROVAL", lane_id="lane-rec",
                        store=store, t3_client=no_conn, prototype_shown=True)
    assert qt.status(receipt_id=rid, state="ANSWERED", store=store, t3_client=no_conn)["updated"] is True
    blocked = qt.reconcile_native_surface(
        rid, thread_id="mcp:t-rec", pinned=False, verified_by="codex_stop_hook", store=store)
    assert blocked["ok"] is False and blocked["reason"] == "non-terminal-peer"

    # Closing peer lets audit/reconcile clear pending with confirmed-unpinned reason.
    assert qt.status(receipt_id=b["receipt_id"], state="WITHDRAWN",
                     store=store, t3_client=no_conn)["updated"] is True
    cleared = qt.reconcile_native_surface(
        rid, thread_id="mcp:t-rec", pinned=False, verified_by="codex_stop_hook", store=store)
    assert cleared["ok"] is True
    rec_after = store.get(rid)
    assert rec_after["t3_unpin_pending"] is False
    assert rec_after["t3_surface"]["reason"] == "confirmed-unpinned"
    assert "guard_reason" not in rec_after["t3_surface"]


def test_5016_single_receipt_pending_unpin_recovery_and_last_open_guard(monkeypatch, tmp_path):
    store = _store(tmp_path)

    class _MetaClient(_FakeT3Client):
        def probe_thread_metadata(self, thread_id):
            return "proj-unpin", "Decision thread"

    no_conn = _MetaClient(mcp_configured=False, thread_id="mcp:t-unpin-5016", pinned=True)
    a = qt.submit_brief(_t3_valid_brief(), route="HUMAN_APPROVAL", lane_id="lane-u5016",
                        store=store, t3_client=no_conn, prototype_shown=True)
    rid = a["receipt_id"]
    assert qt.reconcile_native_surface(
        rid, thread_id="mcp:t-unpin-5016", pinned=True,
        verified_by="native-pin-test", store=store)["ok"] is True

    closed = qt.status(receipt_id=rid, state="ANSWERED", store=store, t3_client=no_conn)
    assert closed["outcome"] == "transitioned_pending_native_unpin"
    assert store.get(rid)["t3_unpin_pending"] is True

    # Single-receipt audit while still pinned fails closed, refreshes bounded verify args,
    # and never calls store.scan().
    real_scan = store.scan

    def fail_scan():
        raise AssertionError("single-receipt audit must not run full scan")

    monkeypatch.setattr(store, "scan", fail_scan)
    audit_pinned = qt.audit_open_human_gates(
        store=store, t3_client=no_conn, receipt_id=rid)
    assert audit_pinned["ok"] is False
    assert audit_pinned["violations"][0]["reason"] == "unconfirmed"
    nar = store.get(rid)["t3_surface"]["native_action_required"]
    assert nar["verify"]["arguments"]["limit"] == 10
    assert nar["verify"]["arguments"]["projectId"] == "proj-unpin"
    assert nar["verify"]["arguments"]["titleContains"] == "Decision thread"

    # Peer OPEN gate blocks unpin reconciliation cleanly and keeps t3_unpin_pending intact.
    monkeypatch.setattr(store, "scan", real_scan)
    peer = qt.submit_brief(_t3_valid_brief(), route="HUMAN_APPROVAL", lane_id="lane-u5016",
                           store=store, t3_client=no_conn, prototype_shown=True)
    blocked = qt.reconcile_native_surface(
        rid, thread_id="mcp:t-unpin-5016", pinned=False,
        verified_by="native-unpin-test", store=store)
    assert blocked["ok"] is False and blocked["reason"] == "non-terminal-peer"
    assert store.get(rid)["t3_unpin_pending"] is True

    # Closing the peer and verifying native unpin lets single-receipt audit clear cleanly.
    assert qt.status(receipt_id=peer["receipt_id"], state="WITHDRAWN",
                     store=store, t3_client=no_conn)["updated"] is True
    no_conn.pinned = False
    monkeypatch.setattr(store, "scan", fail_scan)
    audit_clear = qt.audit_open_human_gates(
        store=store, t3_client=no_conn, receipt_id=rid)
    assert audit_clear["ok"] is True and audit_clear["violations"] == []
    saved = store.get(rid)
    assert saved["t3_unpin_pending"] is False
    assert saved["t3_surface"]["reason"] == "confirmed-unpinned"
    assert saved["t3_surface"]["native"] is True
    assert "native_action_required" not in saved["t3_surface"]

def test_5015_git_fetch_files_batches_local_verify_and_falls_back(tmp_path, monkeypatch):
    remote, refs, contents, specs = _git_batch_refs(tmp_path, count=5)
    real = qt._run_git
    calls = []

    def spy(args, **kw):
        calls.append(args[0] if args else "")
        return real(args, **kw)

    monkeypatch.setattr(qt, "_run_git", spy)
    files = qt._git_fetch_files(str(tmp_path / "cache-batch"), remote, specs)
    assert all(files[ref] == data for ref, data in zip(refs, contents))
    # Exactly 1 fetch + 1 for-each-ref + 1 cat-file --batch (not 2*5=10 per-ref calls).
    assert calls.count("fetch") == 1, calls
    assert calls.count("for-each-ref") == 1, calls
    assert calls.count("cat-file") == 1, calls
    assert "rev-parse" not in calls, calls

    # Malformed/failed cat-file --batch falls back cleanly to _git_fetch_verify_one.
    def bad_batch(args, **kw):
        if args[:2] == ["cat-file", "--batch"]:
            return 0, b"corrupt header\n", b""
        return real(args, **kw)

    monkeypatch.setattr(qt, "_run_git", bad_batch)
    files_fb = qt._git_fetch_files(str(tmp_path / "cache-batch-fb"), remote, specs)
    assert all(files_fb[ref] == data for ref, data in zip(refs, contents))

    # Mismatched sha in batched verify still raises _RefMoved via fallback.
    monkeypatch.setattr(qt, "_run_git", real)
    with pytest.raises(qt._RefMoved):
        qt._git_fetch_files(str(tmp_path / "cache-batch-stale"), remote,
                            [(refs[0], "0" * 40, "receipt.json")])


def test_5016_drainer_review_fixes(tmp_path, monkeypatch):
    # P1 #1: clause-spanning negated status phrases must stay quiet, while mixed positive asks fire.
    negated = (
        "Nothing is pending your decision.",
        "All merged. No decisions are pending your approval.",
        "Merged #42. No further choices are waiting on your approval.",
        "This item is not pending your approval.",
    )
    for txt in negated:
        assert qt.is_pending_decision_reminder(txt) is False, txt
        lint_res = qt.lint_reminder(txt)
        bad_codes = {f["code"] for f in lint_res}
        assert "pending_ask_without_recommendation" not in bad_codes, (txt, lint_res)
        assert "mixed_status_and_decision" not in bad_codes, (txt, lint_res)
        if "#42" not in txt:
            assert lint_res == [], (txt, lint_res)
    positives = (
        "No code changes made; decision is still pending your approval.",
        "No code changes were made and Option A is pending your approval.",
    )
    for txt in positives:
        assert qt.is_pending_decision_reminder(txt) is True, txt

    # #5016/#5038: standalone readable unsubmitted decision detector vs rhetorical/chat/status controls.
    assert qt.is_unsubmitted_standalone_decision_ask(
        "Should I retain the logs indefinitely or keep automatic deletion after six months?"
    ) is True
    assert qt.is_unsubmitted_standalone_decision_ask(
        "Retain logs indefinitely or auto-delete after six months?"
    ) is True
    assert qt.is_unsubmitted_standalone_decision_ask(
        "Which pricing tier should we launch first: monthly or annual?"
    ) is True
    for quiet_txt in (
        "Why did the build fail? Because the lockfile was stale; I regenerated it and all checks pass.",
        "Could this race? No — the mutex serializes all writes.",
        "What changed? Three functions in auth.py were updated.",
        "Did that link open cleanly on your phone?",
        "Could you share the error log you saw?",
        "Did you mean the staging URL or the production URL for the repro?",
        "Nothing is pending your decision.",
        "All merged. No decisions are pending your approval.",
        "Merged #42. No further choices are waiting on your approval.",
        "Decision on #123 was answered and superseded by #456.",
    ):
        assert qt.is_unsubmitted_standalone_decision_ask(quiet_txt) is False, quiet_txt

    # P1 #2: reconcile_native_surface fails closed when a receipt has no thread id recorded.
    store = qt.ReceiptStore(root=str(tmp_path / "reconcile-no-tid"), remote="")
    rid = "oq-20261228T000000Z-notid001"
    store.create({
        "receipt_id": rid,
        "state": "OPEN",
        "t3_surface": {"applicable": True, "action": "pin", "status": "pending", "pinned": False},
    })
    res = qt.reconcile_native_surface(
        rid, thread_id="thr-attacker", pinned=True, verified_by="test", store=store)
    assert res["ok"] is False and res["updated"] is False and res["reason"] == "thread-mismatch"
    assert store.get(rid)["t3_surface"]["pinned"] is False

    # P2 #4: T3Surface.organize clears _project_threads_cache so CLI readback is not stale.
    calls = []

    def fake_mcp(name, args):
        calls.append((name, args))
        return {"ok": True}

    client = qt.T3ThreadClient(env={"T3CODE_THREAD_ID": "thr-cache"}, mcp_call=fake_mcp)
    client._pinned_cache["thr-cache"] = False
    client._project_threads_cache["proj-1"] = [{"threadId": "thr-cache", "pinned": False}]
    client.organize("pin", "thr-cache")
    assert "thr-cache" not in client._pinned_cache
    assert client._project_threads_cache == {}
    assert calls == [("t3_thread_organize", {"action": "pin", "threadId": "thr-cache"})]


def test_5015_git_fetch_files_batch_timeout_fails_fast(tmp_path, monkeypatch):
    remote, refs, contents, specs = _git_batch_refs(tmp_path, count=5)
    real = qt._run_git
    fetch_calls = []

    def timeout_batch(args, **kw):
        if args and args[0] == "fetch":
            fetch_calls.append(args)
            return 127, b"", b"TimeoutExpired: Command timed out after 20.0 seconds"
        return real(args, **kw)

    monkeypatch.setattr(qt, "_run_git", timeout_batch)
    with pytest.raises(qt._GitOpError) as exc_info:
        qt._git_fetch_files(str(tmp_path / "cache-batch-timeout"), remote, specs)
    assert "timed out" in str(exc_info.value)
    # Must NOT fall back into 5 sequential per-ref timeout calls.
    assert len(fetch_calls) == 1, fetch_calls


def test_5125_snapshot_uses_one_wildcard_fetch_and_one_final_ls_remote(tmp_path, monkeypatch):
    remote = _git_remote(tmp_path, "remote-5125-ops.git")
    store = _remote_store(tmp_path, remote, host="host-a", root="cache-5125-ops")
    archived = _open_gate(store, "r-5125-arch", origin_thread_id="mcp:a5125",
                          issue_ref="agent-infra#5125")
    assert store.transition("r-5125-arch", "ANSWERED")["updated"] is True
    cmp = store.compact_terminal(30, now=time.time() + 100 * 86400)
    assert cmp["ok"] is True and "r-5125-arch" in cmp["compacted"]
    open_rec = _open_gate(store, "r-5125-open", origin_thread_id="mcp:o5125",
                          issue_ref="agent-infra#5126")
    assert open_rec["persist_status"] == "persisted"

    real = qt._run_git
    ops = {"fetch": 0, "ls-remote": 0, "cat-file": 0}
    def spy(args, **kw):
        if args and args[0] in ops:
            ops[args[0]] += 1
        return real(args, **kw)
    monkeypatch.setattr(qt, "_run_git", spy)
    recs, errors = store.scan()
    assert errors == [], errors
    assert {r["receipt_id"] for r in recs} >= {"r-5125-arch", "r-5125-open"}
    # Cold call: one fresh ls-remote, one fetch of the advertised refs, one batched read.
    assert ops["fetch"] == 1 and ops["ls-remote"] == 1, ops
    assert ops["cat-file"] == 1, ops
    # Warm call: still proves freshness with a fresh ls-remote (single network round trip),
    # but reuses the mirror's objects with ZERO fetch.
    listed = qt.list_open_receipts(store=store)
    assert listed["exit_code"] == 10
    assert [r["receipt_id"] for r in listed["receipts"]] == ["r-5125-open"]
    assert ops["fetch"] == 1 and ops["ls-remote"] == 2, ops
    assert ops["cat-file"] == 2, ops


def test_5125_snapshot_movement_retries_then_accepts_complete_snapshot(tmp_path, monkeypatch):
    remote = _git_remote(tmp_path, "remote-5125-race.git")
    store = _remote_store(tmp_path, remote, host="host-a", root="cache-5125-race")
    _open_gate(store, "r-5125-first", origin_thread_id="mcp:r1",
               issue_ref="agent-infra#1")
    real_ls = qt._git_ls_remote
    state = {"raced": 0}
    def racing(remote_arg, patterns, **kw):
        if len(patterns) == 3 and state["raced"] == 0:
            state["raced"] += 1
            other = qt.ReceiptStore(root=str(tmp_path / "cache-5125-race-other"),
                                    remote=remote, host="host-a")
            _open_gate(other, "r-5125-second", origin_thread_id="mcp:r2",
                       issue_ref="agent-infra#2")
        return real_ls(remote_arg, patterns, **kw)
    monkeypatch.setattr(qt, "_git_ls_remote", racing)
    recs, errors = store.scan()
    assert errors == [], errors
    assert {r["receipt_id"] for r in recs} >= {"r-5125-first", "r-5125-second"}
    assert state["raced"] == 1


def test_5125_snapshot_movement_exhaustion_and_budget_fail_closed(tmp_path, monkeypatch):
    remote = _git_remote(tmp_path, "remote-5125-fail.git")
    store = _remote_store(tmp_path, remote, host="host-a", root="cache-5125-fail")
    _open_gate(store, "r-5125-open", origin_thread_id="mcp:o", issue_ref="agent-infra#5125")
    real_snapshot = qt._git_fetch_snapshot
    calls = {"n": 0}
    def always_moved(root, remote_arg, deadline):
        calls["n"] += 1
        return None, "moved"
    monkeypatch.setattr(qt, "_git_fetch_snapshot", always_moved)
    listed = qt.list_open_receipts(store=store)
    assert calls["n"] == qt.GIT_SNAPSHOT_ATTEMPTS
    assert listed["exit_code"] == 3
    assert listed["authoritative"] is False and listed["lookup_status"] == "unmeasured"
    assert "ref moved during read" in str(listed.get("errors"))
    # A non-movement snapshot failure (fetch timeout/unreachable) is unmeasured too,
    # never an empty canonical store.
    monkeypatch.setattr(qt, "_git_fetch_snapshot",
                        lambda root, remote_arg, deadline: (
                            None, "TimeoutExpired: receipt snapshot time budget exhausted"))
    failed = qt.list_open_receipts(store=store)
    assert failed["exit_code"] == 3 and failed["authoritative"] is False
    assert failed["lookup_status"] == "unmeasured"
    assert "budget exhausted" in str(failed.get("errors"))
    # A past deadline refuses before any remote read rather than accepting stale data
    # or spawning git operations that could overrun the outer 30 s refusal.
    assert 0 < qt.GIT_SNAPSHOT_BUDGET_S < 30
    monkeypatch.setattr(qt, "_git_fetch_snapshot", real_snapshot)
    calls_before = calls["n"]
    git_calls = {"n": 0}
    real_git = qt._run_git
    def counted_git(args, **kw):
        git_calls["n"] += 1
        return real_git(args, **kw)
    monkeypatch.setattr(qt, "_run_git", counted_git)
    blobs, err = qt._git_fetch_snapshot(str(tmp_path / "cache-5125-budget"), remote,
                                        time.monotonic() - 1)
    assert blobs is None and "budget exhausted" in err
    assert git_calls["n"] == 0, git_calls
    assert calls["n"] == calls_before


def test_5125_list_open_scan_bundle_dedups_local_reads_and_keeps_retry_visible(
        tmp_path, monkeypatch):
    remote = _git_remote(tmp_path, "remote-5125-bundle.git")
    offline = qt.ReceiptStore(root=str(tmp_path / "cache-5125-bundle"),
                              remote=str(tmp_path / "missing-5125.git"), host="host-a")
    created = offline.create({
        "receipt_id": "r-5125-off", "issue_ref": "agent-infra#5125",
        "human_gate": True, "brief_submitted": True, "brief_text": "b",
        "origin_thread_id": "mcp:off5",
    })
    assert created["persisted_remotely"] is False
    scan_locals = {"n": 0}
    retry_reads = {"n": 0}
    real_local = offline._local_scan_raw
    real_retry = offline._retry_entries
    def counted_local():
        scan_locals["n"] += 1
        return real_local()
    def counted_retry():
        retry_reads["n"] += 1
        return real_retry()
    monkeypatch.setattr(offline, "_local_scan_raw", counted_local)
    monkeypatch.setattr(offline, "_retry_entries", counted_retry)
    listed = qt.list_open_receipts(store=offline)
    assert listed["exit_code"] == 3 and listed["authoritative"] is False
    assert "r-5125-off" in [r["receipt_id"] for r in listed["receipts"]]
    assert listed.get("errors")
    assert scan_locals["n"] == 1 and retry_reads["n"] == 1, (scan_locals, retry_reads)


def test_5125_snapshot_corrupt_tombstone_fails_closed(tmp_path):
    remote = _git_remote(tmp_path, "remote-5125-bad-tomb.git")
    store = _remote_store(tmp_path, remote, host="host-a", root="cache-5125-bad-tomb")
    _open_gate(store, "r-5125-keep", origin_thread_id="mcp:kt", issue_ref="agent-infra#5125")
    _git_push_file(remote, qt.TOMBSTONE_REF, "tombstones.json", b"{not-valid-json")
    listed = qt.list_open_receipts(store=store)
    assert listed["exit_code"] == 3 and listed["authoritative"] is False
    assert listed["lookup_status"] == "unmeasured"
    assert "tombstones unreadable" in str(listed.get("errors"))


def test_5164_evidence_and_semver_not_falsely_rejected_as_mixed_status():
    brief = {
        "title": "Enable log rotation?",
        "gate_type": "decision",
        "context": "Need to choose whether log rotation runs weekly or monthly for local state.",
        "options": [
            {"label": "Weekly", "description": "Rotate every 7 days", "analysis": "Smaller files."},
            {"label": "Monthly", "description": "Rotate every 30 days", "analysis": "Longer history."},
        ],
        "research_and_contradiction_check": (
            "17 of 17 smoke tests passed, 728 of 728 supplementary tests passed; "
            "no prior decision applies."
        ),
        "recommendation": "Weekly because version 0.2.48 passed checksum checks and caps disk use.",
        "why_human": "Retention window is an owner governance choice.",
    }
    rem = qt.reminder_text(brief, receipt_id="oq-5164")
    assert qt.lint_reminder(rem, brief=brief, receipt_id="oq-5164") == []

    # Semver standalone does not falsely match `\d+ passed`.
    assert qt._STATUS_PROGRESS_LEAD.search("version 0.2.48 passed checksum checks") is None
    assert qt._STATUS_PROGRESS_LEAD.search("released v1.2.3 passed smoke verification") is None

    # Prepended status text outside the stored brief STILL fails!
    prefixed = "12 passed. " + rem
    codes_pre = {f["code"] for f in qt.lint_reminder(prefixed, brief=brief, receipt_id="oq-5164")}
    assert "mixed_status_and_decision" in codes_pre

    # Standalone unbriefed status+decision STILL fails!
    codes_bare = {f["code"] for f in qt.lint_reminder("12 passed. Still waiting on your call to ship?")}
    assert "mixed_status_and_decision" in codes_bare


def test_5168_phone_first_layout_above_divider_and_breakdown_below():
    brief = {
        "title": "Pick alert cadence",
        "gate_type": "decision",
        "context": "Notifications arrive too often during active work.",
        "options": [
            {
                "label": "Hourly",
                "description": "Send at most one digest each hour with grouped open items.",
                "analysis": "Balances timeliness with lower interruption.",
            },
            {
                "label": "Daily",
                "description": "Send one morning summary of all open items each day.",
                "analysis": "Quietest inbox but higher wait time on urgent blockers.",
            },
        ],
        "research_and_contradiction_check": "Checked last 30 days of logs: 14 of 18 alerts arrived in bursts.",
        "recommendation": "Hourly because it cuts burst noise while keeping urgent waits short.",
        "why_human": "Interruption tolerance is a personal owner preference.",
        "tortoise_decision_id": "dec-5168",
    }
    formatted = qt.format_brief(brief, receipt_id="oq-5168")
    top, sep, bottom = formatted.partition("\n---\n")
    assert sep == "\n---\n"
    assert "**Recommendation:**" in top
    assert "**Quick options:**" in top
    assert "**Reply:** Reply 'Hourly' or 'Daily'." in top
    assert "## Breakdown" in bottom
    assert "## Context" in bottom
    assert "## Options" in bottom
    assert "## Research and contradiction check" in bottom
    assert "## Why human judgment remains" in bottom
    assert "**Tortoise decision:** dec-5168" in bottom
    assert "**Receipt:** oq-5168 (`OPEN`)" in bottom

    rem = qt.reminder_text(brief, receipt_id="oq-5168")
    r_top, r_sep, r_bottom = rem.partition("\n---\n")
    assert r_sep == "\n---\n"
    assert "Recommendation:" in r_top
    assert "Reply 'Hourly' or 'Daily'." in r_top
    assert "## Breakdown" in r_bottom
    assert "Context:" in r_bottom
    assert "Evidence:" in r_bottom
    assert "Why your call:" in r_bottom
    assert "(Receipt oq-5168)" in r_bottom
    assert qt.lint_reminder(rem, brief=brief, receipt_id="oq-5168") == []


def test_5163_warm_mirror_never_serves_stale_data_when_ls_remote_fails(tmp_path, monkeypatch):
    remote = _git_remote(tmp_path, "remote-5163-fresh.git")
    store = _remote_store(tmp_path, remote, host="host-a", root="cache-5163-fresh")
    _open_gate(store, "r-5163-open", origin_thread_id="mcp:o5163",
               issue_ref="agent-infra#5163")
    warm = store.scan()
    assert warm[1] == [] and [r["receipt_id"] for r in warm[0]] == ["r-5163-open"]
    # Add a new receipt so a stale served snapshot would visibly miss it.
    other = qt.ReceiptStore(root=str(tmp_path / "cache-5163-other"), remote=remote, host="host-b")
    _open_gate(other, "r-5163-new", origin_thread_id="mcp:n5163",
               issue_ref="agent-infra#5164")

    calls = {"cat-file": 0, "fetch": 0}
    real_git = qt._run_git
    def spy(args, **kw):
        if args and args[0] in calls:
            calls[args[0]] += 1
        return real_git(args, **kw)
    monkeypatch.setattr(qt, "_run_git", spy)

    for error in ("ls-remote failed rc=128: offline",
                  "ls-remote failed rc=127: TimeoutExpired: Command timed out"):
        monkeypatch.setattr(qt, "_git_ls_remote",
                            lambda remote_arg, patterns, **kw: (None, error))
        listed = qt.list_open_receipts(store=store)
        assert listed["exit_code"] == 3, listed
        assert listed["authoritative"] is False and listed["found"] is None
        assert listed["lookup_status"] == "unmeasured", listed
        assert error in str(listed.get("errors")), listed
    # A failed freshness proof must return BEFORE touching the mirror's cached objects.
    assert calls == {"cat-file": 0, "fetch": 0}, calls


def test_5163_snapshot_exact_sha_verification_retries_moved_and_fails_closed(
        tmp_path, monkeypatch):
    remote = _git_remote(tmp_path, "remote-5163-move.git")
    store = _remote_store(tmp_path, remote, host="host-a", root="cache-5163-move")
    rec = _open_gate(store, "r-5163-move", origin_thread_id="mcp:m5163",
                     issue_ref="agent-infra#5163")
    real_ls = qt._git_ls_remote
    state = {"lied": 0, "stale_map": None}

    def racing_after_ls(remote_arg, patterns, **kw):
        mapping, err = real_ls(remote_arg, patterns, **kw)
        if err is None and len(patterns) == 3 and state["lied"] == 0:
            state["lied"] += 1
            state["stale_map"] = dict(mapping)
            # Move the receipt ref AND tombstone ref AFTER the advertisement, before fetch.
            changed = dict(rec, brief_text="moved-after-ls-remote")
            _git_push_file(remote, qt.RECEIPT_REF_PREFIX + "r-5163-move", "receipt.json",
                           json.dumps(changed, sort_keys=True))
            _git_push_file(remote, qt.TOMBSTONE_REF, "tombstones.json",
                           json.dumps({"epoch": 2, "last_op": "raced", "tombstones": {}}))
            return state["stale_map"], None
        return mapping, err

    monkeypatch.setattr(qt, "_git_ls_remote", racing_after_ls)
    recs, errors = store.scan()
    assert errors == [], errors
    assert state["lied"] == 1
    moved = next(r for r in recs if r["receipt_id"] == "r-5163-move")
    assert moved["brief_text"] == "moved-after-ls-remote"

    # If the remote keeps moving so no fetch matches any fresh advertisement, the loop
    # exhausts GIT_SNAPSHOT_ATTEMPTS and fails closed instead of returning partial data.
    monkeypatch.setattr(qt, "_git_ls_remote",
                        lambda remote_arg, patterns, **kw: (dict(state["stale_map"]), None))
    exhausted = qt.list_open_receipts(store=store)
    assert exhausted["exit_code"] == 3
    assert exhausted["authoritative"] is False
    assert exhausted["lookup_status"] == "unmeasured"
    assert "ref moved during read" in str(exhausted.get("errors"))


def test_5163_snapshot_timeout_retries_within_budget_then_succeeds(tmp_path, monkeypatch):
    remote = _git_remote(tmp_path, "remote-5163-retry.git")
    store = _remote_store(tmp_path, remote, host="host-a", root="cache-5163-retry")
    _open_gate(store, "r-5163-retry", origin_thread_id="mcp:t5163",
               issue_ref="agent-infra#5163")
    real_ls = qt._git_ls_remote
    calls = {"n": 0}

    def once_timeout(remote_arg, patterns, **kw):
        calls["n"] += 1
        if calls["n"] == 1:
            return None, "ls-remote failed rc=127: TimeoutExpired: Command timed out after 20.0 seconds"
        return real_ls(remote_arg, patterns, **kw)

    monkeypatch.setattr(qt, "_git_ls_remote", once_timeout)
    recs, errors = store.scan()
    assert errors == [], errors
    assert calls["n"] == 2
    assert [r["receipt_id"] for r in recs] == ["r-5163-retry"]


def test_5163_snapshot_mirror_concurrent_reads_and_lock_wait_fail_closed(
        tmp_path, monkeypatch):
    remote = _git_remote(tmp_path, "remote-5163-conc.git")
    root = str(tmp_path / "cache-5163-conc")
    seed = qt.ReceiptStore(root=str(tmp_path / "cache-5163-conc-seed"),
                           remote=remote, host="host-a")
    _open_gate(seed, "r-5163-conc", origin_thread_id="mcp:c5163",
               issue_ref="agent-infra#5163")
    fetch_lock = threading.Lock()
    fetch_count = {"n": 0}
    real_git = qt._run_git

    def counting_git(args, **kw):
        if args and args[0] == "fetch":
            with fetch_lock:
                fetch_count["n"] += 1
        return real_git(args, **kw)

    monkeypatch.setattr(qt, "_run_git", counting_git)
    results = []
    errors = []

    def run_one():
        try:
            st = qt.ReceiptStore(root=root, remote=remote, host="host-a")
            recs, errs = st.scan()
            results.append([r["receipt_id"] for r in recs])
            errors.extend(errs)
        except Exception as exc:  # noqa: BLE001
            errors.append(str(exc))

    threads = [threading.Thread(target=run_one) for _ in range(6)]
    for th in threads:
        th.start()
    for th in threads:
        th.join(20)
    assert errors == [], errors
    assert all(rows == ["r-5163-conc"] for rows in results), results
    assert len(results) == 6 and fetch_count["n"] == 1, (results, fetch_count)

    # A held mirror lock past the caller's deadline fails closed (never an unlocked read).
    mirror_root = os.path.join(root, qt.GIT_SNAPSHOT_MIRROR_DIR)
    key = qt._snapshot_remote_key(remote)
    lock_path = os.path.join(mirror_root, key + ".lock")
    fd = os.open(lock_path, os.O_CREAT | os.O_RDWR, 0o600)
    try:
        fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
        blobs, err = qt._git_fetch_snapshot(root, remote, time.monotonic() + 0.25)
        assert blobs is None, blobs
        assert "mirror lock busy" in err or "budget exhausted" in err, err
    finally:
        fcntl.flock(fd, fcntl.LOCK_UN)
        os.close(fd)


def test_5163_snapshot_corrupt_mirror_recovers_and_missing_blob_fails_closed(tmp_path):
    remote = _git_remote(tmp_path, "remote-5163-corrupt.git")
    root = str(tmp_path / "cache-5163-corrupt")
    store = qt.ReceiptStore(root=root, remote=remote, host="host-a")
    _open_gate(store, "r-5163-corrupt", origin_thread_id="mcp:x5163",
               issue_ref="agent-infra#5163")
    assert store.scan()[1] == []
    mirror = os.path.join(root, qt.GIT_SNAPSHOT_MIRROR_DIR,
                          qt._snapshot_remote_key(remote) + ".git")
    # Replace the mirror with a garbage file: the next call resets and refetches it.
    import shutil
    shutil.rmtree(mirror)
    with open(mirror, "w", encoding="utf-8") as fh:
        fh.write("not a git repository")
    recs, errors = store.scan()
    assert errors == [], errors
    assert [r["receipt_id"] for r in recs] == ["r-5163-corrupt"]
    # A remote ref whose commit lacks the expected blob path fails closed (never cached/pass).
    remote2 = _git_remote(tmp_path, "remote-5163-noblob.git")
    store2 = qt.ReceiptStore(root=str(tmp_path / "cache-5163-noblob"),
                             remote=remote2, host="host-a")
    _git_push_file(remote2, qt.RECEIPT_REF_PREFIX + "r-5163-noblob", "other.txt", b"{}")
    listed = qt.list_open_receipts(store=store2)
    assert listed["exit_code"] == 3 and listed["authoritative"] is False
    assert "snapshot blob missing" in str(listed.get("errors"))


def test_5163_http_auth_is_env_only_cache_and_falls_back(monkeypatch):
    real_run = qt._run_git
    qt._GIT_HTTP_AUTH_CACHE.clear()
    calls = []

    def fake_cred(args, **kw):
        calls.append(args)
        if args[:2] == ["credential", "fill"]:
            return 0, b"protocol=https\nhost=github.com\nusername=u\npassword=p\n\n", b""
        return 1, b"", b""

    monkeypatch.setattr(qt, "_run_git", fake_cred)
    cfg = qt._git_http_auth_config("https://github.com/o/private.git")
    expected = "Authorization: Basic " + base64.b64encode(b"u:p").decode("ascii")
    assert cfg == [("http.extraHeader", expected)], cfg
    # Cached within the TTL: no second credential-helper round trip.
    assert qt._git_http_auth_config("https://github.com/o/private.git") == cfg
    assert len(calls) == 1, calls
    # Any credential failure falls back to git's own auth path (no header).
    qt._GIT_HTTP_AUTH_CACHE.clear()
    monkeypatch.setattr(qt, "_run_git", lambda args, **kw: (1, b"", b"denied"))
    assert qt._git_http_auth_config("https://github.com/o/private.git") == []
    # Local/SSH remotes never invoke the credential helper.
    qt._GIT_HTTP_AUTH_CACHE.clear()
    calls.clear()
    monkeypatch.setattr(qt, "_run_git", fake_cred)
    assert qt._git_http_auth_config("/tmp/local.git") == []
    assert calls == [], calls
    # Config items are applied through GIT_CONFIG_COUNT env, never prepended to argv.
    rc, out, err = real_run(["config", "--get", "http.extraHeader"],
                            config_items=[("http.extraHeader", "marker-only")])
    assert rc == 0 and out.strip() == b"marker-only", (rc, out, err)
    qt._GIT_HTTP_AUTH_CACHE.clear()


def test_5163_http_auth_lookup_is_deadline_bounded_and_negative_cached(monkeypatch):
    qt._GIT_HTTP_AUTH_CACHE.clear()
    seen = []

    def fake_ok(args, **kw):
        seen.append(kw.get("timeout"))
        return 0, b"username=u\npassword=p\n\n", b""

    monkeypatch.setattr(qt, "_run_git", fake_ok)
    deadline = time.monotonic() + 0.25
    cfg = qt._git_http_auth_config("https://github.com/o/private.git", deadline=deadline)
    assert cfg and seen and seen[0] <= 0.3, (cfg, seen)
    # Negative result is cached briefly so a hanging helper cannot add its timeout on
    # every snapshot retry within the same budget.
    qt._GIT_HTTP_AUTH_CACHE.clear()
    failures = []

    def fake_fail(args, **kw):
        failures.append(kw.get("timeout"))
        return 1, b"", b"helper failed"

    monkeypatch.setattr(qt, "_run_git", fake_fail)
    url = "https://github.com/o/private.git"
    assert qt._git_http_auth_config(url, deadline=time.monotonic() + 1) == []
    assert qt._git_http_auth_config(url, deadline=time.monotonic() + 1) == []
    assert len(failures) == 1, failures
    qt._GIT_HTTP_AUTH_CACHE.clear()


def test_5163_warm_mirror_survives_revparse_timeout_and_prunes_obsolete_refs(
        tmp_path, monkeypatch):
    remote = _git_remote(tmp_path, "remote-5163-keep.git")
    root = str(tmp_path / "cache-5163-keep")
    store = qt.ReceiptStore(root=root, remote=remote, host="host-a")
    _open_gate(store, "r-5163-a", origin_thread_id="mcp:ka", issue_ref="agent-infra#5163")
    _open_gate(store, "r-5163-b", origin_thread_id="mcp:kb", issue_ref="agent-infra#5163")
    assert store.scan()[1] == []
    mirror = os.path.join(root, qt.GIT_SNAPSHOT_MIRROR_DIR,
                          qt._snapshot_remote_key(remote) + ".git")

    real_git = qt._run_git

    def timeout_revparse(args, **kw):
        if args and args[0] == "rev-parse":
            return 127, b"", b"TimeoutExpired: Command timed out"
        return real_git(args, **kw)

    monkeypatch.setattr(qt, "_run_git", timeout_revparse)
    blobs, err = qt._git_fetch_snapshot(root, remote, time.monotonic() + 2.0)
    assert blobs is None and "mirror check failed" in err, err
    assert os.path.isdir(mirror), "a rev-parse timeout must not destroy the warm mirror"

    monkeypatch.setattr(qt, "_run_git", real_git)
    # Removing a remote ref prunes its stale mirror ref; the next snapshot stays fresh.
    subprocess.run(["git", "--git-dir", remote, "update-ref", "-d",
                    qt.RECEIPT_REF_PREFIX + "r-5163-b"], check=True)
    recs, errors = store.scan()
    assert errors == [], errors
    assert [r["receipt_id"] for r in recs] == ["r-5163-a"]
    refs = subprocess.check_output(
        ["git", "--git-dir", mirror, "for-each-ref", "--format=%(refname)"],
        text=True).splitlines()
    dests = [r for r in refs if r.startswith("refs/oq-mirror/")]
    assert len(dests) == 2, dests  # receipt + tombstones, never the deleted receipt
    # Old gc stamp triggers bounded maintenance under the lock.
    gc_calls = []

    def spy_gc(args, **kw):
        if args and args[0] == "gc":
            gc_calls.append(args)
        return real_git(args, **kw)

    stamp = os.path.join(root, qt.GIT_SNAPSHOT_MIRROR_DIR,
                         qt._snapshot_remote_key(remote) + ".gc")
    os.utime(stamp, (0, 0))
    monkeypatch.setattr(qt, "_run_git", spy_gc)
    assert store.scan()[1] == []
    assert gc_calls, "hourly maintenance should run under the mirror lock"
    assert os.stat(stamp).st_mtime > 0, "successful gc records its stamp"

    # A failed gc must not record success (which would suppress maintenance for an hour).
    def failing_gc(args, **kw):
        if args and args[0] == "gc":
            return 1, b"", b"gc failed"
        return real_git(args, **kw)

    os.utime(stamp, (0, 0))
    monkeypatch.setattr(qt, "_run_git", failing_gc)
    assert store.scan()[1] == []
    assert os.stat(stamp).st_mtime == 0.0

    monkeypatch.setattr(qt, "_run_git", real_git)
    # A remote with no matching refs still prunes the old mirror refs.
    for ref in (qt.RECEIPT_REF_PREFIX + "r-5163-a", qt.TOMBSTONE_REF):
        subprocess.run(["git", "--git-dir", remote, "update-ref", "-d", ref], check=True)
    recs_empty, errors_empty = store.scan()
    assert errors_empty == [] and recs_empty == []
    refs_after = subprocess.check_output(
        ["git", "--git-dir", mirror, "for-each-ref", "--format=%(refname)"],
        text=True).splitlines()
    assert [r for r in refs_after if r.startswith("refs/oq-mirror/")] == []


def test_5163_corrupt_mirror_object_self_heals_within_budget(tmp_path, monkeypatch):
    remote = _git_remote(tmp_path, "remote-5163-heal.git")
    root = str(tmp_path / "cache-5163-heal")
    store = qt.ReceiptStore(root=root, remote=remote, host="host-a")
    _open_gate(store, "r-5163-heal", origin_thread_id="mcp:heal",
               issue_ref="agent-infra#5163")
    assert store.scan()[1] == []
    key = qt._snapshot_remote_key(remote)
    mirror = os.path.join(root, qt.GIT_SNAPSHOT_MIRROR_DIR, key + ".git")
    ref = qt.RECEIPT_REF_PREFIX + "r-5163-heal"
    dest = "refs/oq-mirror/%s/%s" % (key, hashlib.sha256(ref.encode()).hexdigest()[:16])
    blob = subprocess.check_output(
        ["git", "--git-dir", mirror, "rev-parse", dest + ":receipt.json"],
        text=True).strip()
    obj = os.path.join(mirror, "objects", blob[:2], blob[2:])
    assert os.path.isfile(obj)
    os.chmod(obj, 0o644)
    with open(obj, "wb") as fh:
        fh.write(b"corrupt-loose-object")
    recs, errors = store.scan()
    assert errors == [], errors
    assert [r["receipt_id"] for r in recs] == ["r-5163-heal"]


def test_5163_freshness_advertisement_is_taken_after_lock_wait(tmp_path):
    remote = _git_remote(tmp_path, "remote-5163-wait.git")
    root = str(tmp_path / "cache-5163-wait")
    store = qt.ReceiptStore(root=root, remote=remote, host="host-a")
    _open_gate(store, "r-5163-first", origin_thread_id="mcp:w1",
               issue_ref="agent-infra#5163")
    assert store.scan()[1] == []
    mirror_root = os.path.join(root, qt.GIT_SNAPSHOT_MIRROR_DIR)
    lock_path = os.path.join(mirror_root, qt._snapshot_remote_key(remote) + ".lock")
    fd = os.open(lock_path, os.O_CREAT | os.O_RDWR, 0o600)
    fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
    result = {}

    def waiter():
        result["scan"] = qt.ReceiptStore(root=root, remote=remote, host="host-a").scan()

    th = threading.Thread(target=waiter)
    try:
        th.start()
        time.sleep(0.2)
        other = qt.ReceiptStore(root=str(tmp_path / "cache-5163-wait-other"),
                                remote=remote, host="host-b")
        _open_gate(other, "r-5163-second", origin_thread_id="mcp:w2",
                   issue_ref="agent-infra#5163")
    finally:
        fcntl.flock(fd, fcntl.LOCK_UN)
        os.close(fd)
    th.join(10)
    assert not th.is_alive()
    recs, errors = result["scan"]
    assert errors == [], errors
    assert {r["receipt_id"] for r in recs} == {"r-5163-first", "r-5163-second"}


def test_5163_snapshot_warm_scale_many_refs_single_round_trip(tmp_path, monkeypatch):
    remote = _git_remote(tmp_path, "remote-5163-scale.git")
    root = str(tmp_path / "cache-5163-scale")
    count = 120
    with tempfile.TemporaryDirectory() as td:
        subprocess.run(["git", "init", "--bare", "-q", td], check=True)
        updates = []
        for i in range(count):
            data = json.dumps({
                "receipt_id": "r-scale-%03d" % i, "state": "OPEN", "repo": "agent-infra",
                "issue_ref": "agent-infra#%d" % (6000 + i), "human_gate": True,
                "brief_submitted": True, "brief_text": "b",
                "origin_host": "host-a", "origin_thread_id": "mcp:s%03d" % i,
                "updated_at": "2027-01-01T00:00:%02dZ" % (i % 60),
            }, sort_keys=True).encode("utf-8")
            sha = _git_commit_tree_file(td, "receipt.json", data, "seed")
            updates.append((qt.RECEIPT_REF_PREFIX + "r-scale-%03d" % i, sha, ""))
        tomb = json.dumps({"epoch": 1, "last_op": "seed", "tombstones": {}}).encode()
        tsha = _git_commit_tree_file(td, "tombstones.json", tomb, "seed-tomb")
        updates.append((qt.TOMBSTONE_REF, tsha, ""))
        args = ["git", "-C", td, "push", "--quiet", "--atomic", remote]
        args.extend("%s:%s" % (sha, ref) for ref, sha, _old in updates)
        subprocess.run(args, check=True, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    store = qt.ReceiptStore(root=root, remote=remote, host="host-a")
    real_git = qt._run_git
    ops = {"fetch": 0, "ls-remote": 0, "cat-file": 0}

    def spy(args, **kw):
        if args and args[0] in ops:
            ops[args[0]] += 1
        return real_git(args, **kw)

    monkeypatch.setattr(qt, "_run_git", spy)
    t0 = time.monotonic()
    recs, errors = store.scan()
    elapsed = time.monotonic() - t0
    assert errors == [], errors
    assert len(recs) == count
    assert ops["fetch"] == 1 and ops["ls-remote"] == 1 and ops["cat-file"] == 1, ops
    ops.update(fetch=0, **{"ls-remote": 0, "cat-file": 0})
    t1 = time.monotonic()
    listed = qt.list_open_receipts(store=store)
    warm_elapsed = time.monotonic() - t1
    assert listed["exit_code"] == 10 and listed["count"] == count
    assert ops == {"fetch": 0, "ls-remote": 1, "cat-file": 1}, ops
    assert elapsed < qt.GIT_SNAPSHOT_BUDGET_S and warm_elapsed < qt.GIT_SNAPSHOT_BUDGET_S, (
        elapsed, warm_elapsed)
