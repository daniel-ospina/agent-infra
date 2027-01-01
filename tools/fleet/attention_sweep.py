#!/usr/bin/env python3
"""Detect ordinary T3 turns that may need attention (#5148)."""

import datetime
import re
from functools import lru_cache

from owner_question_watch import load_question_triage

TERMINAL = {"completed", "interrupted", "failed", "cancelled"}
APPROVAL = re.compile(r"^(?:please (?:approve|authorize|confirm)|i need your approval)\b", re.I)
EXTERNAL_WAIT = re.compile(
    r"^(?:(?:i(?:'m| am) |currently )?(?:waiting (?:for|on)|blocked (?:by|on))) "
    r"(?:the )?(?:ci\b|checks\b|pr (?:review|merge)\b|deployment\b|external dependency\b)",
    re.I,
)
UNFINISHED = re.compile(
    r"^(?:i stopped before \S|(?:remaining work|unfinished work):\s+\S)", re.I
)
questions = lru_cache(maxsize=1)(load_question_triage)


def timestamp(value):
    return datetime.datetime.fromisoformat(value.replace("Z", "+00:00")).timestamp()


def inspect_turn(snapshot, *, now, quiet_seconds, held, managed, verified=False):
    """Classify a single observed turn. Evidence and authorization are caller-owned."""
    try:
        thread = snapshot["thread"]
        tid = thread["threadId"]
        if not isinstance(tid, str) or not tid:
            return "unknown"
        # Positive ordinary-thread provenance. Managed dispositions belong to #5085.
        if (tid in managed or thread["createdBy"] != "user"
                or thread["creationSource"] not in {"web", "mobile"}
                or thread.get("readOnly") or thread.get("delegatedFrom")
                or thread["parentThreadId"] is not None
                or thread["relationshipToParent"] is not None
                or thread["archived"] is True or thread["settled"] is True):
            return "skip"
        if thread["archived"] is not False or thread["settled"] is not False:
            return "unknown"
        if thread["activeRunId"] is not None or thread["status"] not in TERMINAL | {"idle"}:
            return "skip"
        if timestamp(thread["updatedAt"]) + quiet_seconds > now:
            return "skip"
        requests = thread["pendingRequestCount"]
        if type(requests) is not int or requests < 0:
            return "unknown"
        if (tid in held or requests or thread.get("waitingForInput")
                or thread.get("pendingQuestionRequestIds")
                or thread.get("blockedOnThreadWait") or thread.get("pendingBackgroundTasks")
                or any(pr["watching"] is True for pr in thread.get("pullRequests", []))):
            return "waiting"

        run = snapshot["recentRuns"][0]
        latest = thread["latestRunId"]
        if not latest or run["runId"] != latest or run["status"] not in TERMINAL:
            return "unknown"
        if timestamp(run["completedAt"]) + quiet_seconds > now:
            return "skip"
        last = max(snapshot["items"], key=lambda item: item["position"])
        if (last["type"] != "assistant_message" or last["status"] != "completed"
                or last["visibility"] != "local" or last["sourceThreadId"] != tid
                or last["runId"] != latest or last["textTruncated"] is not False):
            return "unknown"
        body = last["text"].strip()
        if not body:
            return "unknown"
    except (KeyError, IndexError, TypeError, ValueError, AttributeError, OverflowError):
        return "unknown"

    if verified:
        return "verified_complete"

    tail = body.split("\n\n")[-1].strip()
    if EXTERNAL_WAIT.match(tail):
        return "waiting"

    qt = questions()
    guarded = qt.text_guard_flags(tail) or qt.spend_destructive_flags(tail)
    if not guarded and qt.is_routine_auto_dispatch_ask(tail):
        return "routine"
    if APPROVAL.match(tail) or qt.is_unsubmitted_standalone_decision_ask(tail):
        return "missed_gate"
    if UNFINISHED.match(tail):
        return "unfinished_candidate"
    return "ambiguous"
