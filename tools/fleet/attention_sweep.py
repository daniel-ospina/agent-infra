#!/usr/bin/env python3
"""Detect ordinary T3 turns that may need attention (#5148)."""

import argparse
import datetime
import json
import os
import re
import time
from functools import lru_cache

from owner_question_watch import (
    _default_receipt_dir,
    _keys_env_path,
    load_question_triage,
    parse_keys_env,
    resolve_host,
    resolve_watch_config,
)

PAGE_SIZE = 20
QUIET_SECONDS = 300
STOPPED_SHORT = {"interrupted", "failed"}
FINAL_ITEM = {"completed", "cancelled"} | STOPPED_SHORT
TERMINAL = FINAL_ITEM | {"rolled_back"}
APPROVAL = re.compile(r"^(?:please (?:approve|authorize)|i need your approval)\b", re.I)
REPLY_INSTRUCTIONS = re.compile(r"^(?:please )?reply (?:with|yes\b|no\b)", re.I)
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
    if not isinstance(value, str):
        raise ValueError("Missing T3 timestamp")
    parsed = datetime.datetime.fromisoformat(value.replace("Z", "+00:00"))
    if parsed.tzinfo is None:
        raise ValueError("T3 timestamp has no offset")
    return parsed.timestamp()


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
        if (last["status"] not in FINAL_ITEM or last["visibility"] != "local" or last["sourceThreadId"] != tid
                or last["runId"] != latest or last["textTruncated"] is not False):
            return "unknown"
        kind = last["type"]
        if kind == "user_message" and run["status"] != "completed" and last["status"] == "completed":
            # The run ended before the assistant produced a message. The user's
            # request is evidence of the run, not assistant decision prose.
            body = ""
        elif kind == "assistant_message":
            text = last["text"]
            body = "" if text is None else text.strip()
        else:
            return "unknown"
        if not body and run["status"] == "completed":
            return "unknown"
    except (KeyError, IndexError, TypeError, ValueError, AttributeError, OverflowError):
        return "unknown"

    if verified:
        return "verified_complete"

    qt = questions()
    paragraphs = [p.strip() for p in re.split(r"\n\s*\n", qt._strip_reported_prose(body)) if p.strip()]
    while paragraphs and REPLY_INSTRUCTIONS.match(paragraphs[-1]):
        paragraphs.pop()
    # A cancellation or rollback alone does not imply work should resume.
    fallback = "unfinished_candidate" if run["status"] in STOPPED_SHORT else "ambiguous"
    if not paragraphs:
        return fallback
    if any(EXTERNAL_WAIT.match(paragraph) for paragraph in paragraphs):
        return "waiting"
    tail = paragraphs[-1]
    guarded = qt.text_guard_flags(tail) or qt.spend_destructive_flags(tail)
    if not guarded and qt.is_routine_auto_dispatch_ask(tail):
        return "routine"
    if APPROVAL.match(tail) or qt.is_unsubmitted_standalone_decision_ask(tail):
        return "missed_gate"
    if UNFINISHED.match(tail):
        return "unfinished_candidate"
    return fallback


def sweep_page(call, receipt_snapshot, *, now, managed, cursor=0, quiet_seconds=QUIET_SECONDS):
    """Observe one bounded page. An uncertain page has no checkpoint to commit."""
    try:
        if receipt_snapshot["authoritative"] is not True or receipt_snapshot.get("errors"):
            return {"status": "unknown", "reason": "owner-receipts"}
        receipts = receipt_snapshot["receipts"]
        if not isinstance(receipts, list):
            raise ValueError
        held = set()
        unattributed = 0
        for receipt in receipts:
            candidates = [receipt.get(key, "") for key in
                          ("t3_thread_id", "origin_thread_id", "lane_id")]
            if any(not isinstance(tid, str) for tid in candidates):
                raise ValueError
            identities = {tid.strip() for tid in candidates if tid.strip()}
            held.update(identities)
            unattributed += not identities
        if unattributed:
            return {"status": "partial", "observations": [], "nextCursor": None,
                    "unattributedReceipts": unattributed}
    except (AttributeError, KeyError, TypeError, ValueError):
        return {"status": "unknown", "reason": "owner-receipts"}

    try:
        page = call("t3_thread_list", {
            "allProjects": True, "includeSubagents": False, "settled": False,
            "limit": PAGE_SIZE, "cursor": cursor, "statuses": sorted(TERMINAL | {"idle"}),
        })
        rows, following = page["threads"], page["nextCursor"]
        if (page.get("error") or not isinstance(rows, list) or len(rows) > PAGE_SIZE
                or following is not None and (type(following) is not int
                                              or following <= cursor or not rows)):
            raise ValueError
        observations, seen = [], set()
        for row in rows:
            tid = row["threadId"]
            if not isinstance(tid, str) or not tid or tid in seen:
                raise ValueError
            seen.add(tid)
            if (tid in managed or tid in held or row["createdBy"] != "user"
                    or row["creationSource"] not in {"web", "mobile"}
                    or row.get("parentThreadId") is not None
                    or row.get("relationshipToParent") is not None
                    or row.get("readOnly") or row.get("delegatedFrom") or row["settled"] is True
                    or row["status"] not in TERMINAL | {"idle"} or row.get("waitingForInput")
                    or row.get("blockedOnThreadWait") or row.get("pendingBackgroundTasks")
                    or not row["latestRunId"] or timestamp(row["updatedAt"]) + quiet_seconds > now):
                continue
            count = row["itemCount"]
            if type(count) is not int or count <= 0:
                raise ValueError
            snapshot = call("t3_thread_read", {
                "threadId": tid, "view": "messages", "limit": 4, "runLimit": 1,
                "maxCharsPerItem": 8000, "beforePosition": count,
            })
            thread = snapshot["thread"]
            if any(thread[k] != row[k] for k in ("threadId", "latestRunId", "updatedAt", "status", "itemCount")):
                raise ValueError
            # The list may carry PR watch details that the native read omits.
            thread = {**row, **thread, "pullRequests": [
                *(row.get("pullRequests") or []), *(thread.get("pullRequests") or []),
            ]}
            items = snapshot["items"]
            positions = [item["position"] for item in items]
            if (snapshot.get("error") or not 0 < len(positions) <= 4 or type(snapshot["hasMore"]) is not bool
                    or type(snapshot["nextPosition"]) is not int
                    or snapshot["nextPosition"] != positions[-1]
                    or any(type(pos) is not int or not 0 <= pos < count for pos in positions)
                    or positions != sorted(set(positions))):
                raise ValueError
            category = inspect_turn({**snapshot, "thread": thread}, now=now,
                                    quiet_seconds=quiet_seconds, held=held, managed=managed)
            if snapshot["hasMore"]:
                category = "unknown"
            observations.append({
                "threadId": tid, "runId": row["latestRunId"], "classification": category,
            })
    except (IndexError, KeyError, OSError, RuntimeError, TypeError, ValueError, OverflowError):
        return {"status": "unknown", "reason": "t3-observation"}
    partial = unattributed or any(r["classification"] == "unknown" for r in observations)
    return {"status": "partial" if partial else "observed", "observations": observations,
            "nextCursor": None if partial else following, "unattributedReceipts": unattributed}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--cursor", type=int, default=0)
    parser.add_argument("--quiet-seconds", type=int, default=QUIET_SECONDS)
    parser.add_argument("--managed-thread", action="append", default=[])
    args = parser.parse_args()
    if args.cursor < 0 or args.quiet_seconds < 0:
        parser.error("cursor and quiet window must be nonnegative")

    qt = questions()
    config = resolve_watch_config()
    remote = config["ORCH_QUESTION_RECEIPT_REMOTE"]
    env = {**parse_keys_env(_keys_env_path(os.environ)), **os.environ}
    client = qt.T3ThreadClient(env=env)
    if not remote or not client.context()["mcp_configured"]:
        print(json.dumps({"status": "unknown", "reason": "missing-configuration"}))
        return 3

    receipt_dir = os.environ.get("ORCH_QUESTION_RECEIPT_DIR") or _default_receipt_dir()
    store = qt.ReceiptStore(root=receipt_dir, remote=remote, host=resolve_host())
    receipts = qt.list_open_receipts(store=store)
    managed = set(args.managed_thread)
    managed.add(config["OWNER_QUESTION_WATCH_T3_THREAD_ID"])
    client.set_deadline(time.monotonic() + 30)
    result = sweep_page(client._call_tool, receipts, now=time.time(), managed=managed,
                        cursor=args.cursor, quiet_seconds=args.quiet_seconds)
    print(json.dumps(result))
    return 0 if result["status"] == "observed" else 3


if __name__ == "__main__":
    raise SystemExit(main())
