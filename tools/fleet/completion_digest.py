#!/usr/bin/env python3
"""Refresh one T3 sidebar digest from independently verified, settled completions."""
import argparse
import base64
import fcntl
import json
import os
import re
import sys
import tempfile
from datetime import datetime, timezone
from pathlib import Path
from urllib.request import Request, urlopen

sys.path.insert(0, str(Path(__file__).resolve().parents[2] / "scripts"))
from t3_completion import STATE, digest, questions

TITLE = "Done without you"
HEADING = "# Verified completions"
LIMIT = 10
READ_LIMIT = 12000
RENDER_LIMIT = 9000
END_POSITION = (1 << 53) - 1
HEX = re.compile(r"[0-9a-f]{64}")
HOSTED_LINK = re.compile(r"https://app\.t3\.codes/threads/[^/\s()<>]+/[^/\s()<>]+")
THREAD_LINK = re.compile(r"\[[^\n]*\]\((t3-thread://[^\s()<>]+)\)")


def read_thread(call, thread_id, environment=None):
    # Use an explicit tail cursor across thread-scoped and standalone clients.
    args = {"threadId": thread_id, "view": "messages", "limit": 10,
            "maxCharsPerItem": READ_LIMIT, "beforePosition": END_POSITION}
    if environment:
        args["environmentId"] = environment
    result = call("t3_thread_read", args)
    if result["thread"]["threadId"] != thread_id or not isinstance(result["items"], list):
        raise ValueError("Mismatched T3 readback")
    return result


def assistant_text(result):
    thread = result["thread"]
    replies = [item for item in result["items"] if item["type"] == "assistant_message"]
    if not replies:
        return None
    item = max(replies, key=lambda reply: reply["position"])
    if (item["sourceThreadId"] == thread["threadId"] and item["visibility"] == "local"
            and item["runId"] == thread["latestRunId"] and item["status"] == "completed"
            and item["textTruncated"] is False):
        return item["text"]
    return None


def settled_threads(call, environment):
    args = {"allProjects": True, "settled": True, "limit": 100}
    if environment:
        args["environmentId"] = environment
    rows = {}
    cursors = set()
    while True:
        page = call("t3_thread_list", args)
        if not isinstance(page["threads"], list):
            raise ValueError("Invalid settled thread list")
        for row in page["threads"]:
            if row["settled"] is not True or row["threadId"] in rows:
                raise ValueError("Inconsistent settled thread list")
            rows[row["threadId"]] = row
        cursor = page["nextCursor"]
        if cursor is None:
            return rows
        if type(cursor) is not int or cursor in cursors or not page["threads"]:
            raise ValueError("Incomplete settled thread list")
        cursors.add(cursor)
        args["cursor"] = cursor


def collect(call, sources, target, since):
    entries = {}
    gaps = 0
    for environment, directory in sources:
        settled = settled_threads(call, environment)
        for path in sorted(directory.iterdir()):
            if not HEX.fullmatch(path.name):
                continue
            proof = json.loads(path.read_text())
            if "verifiedAt" not in proof:
                continue  # Earlier verifier records lack a thread/run binding.
            verified = datetime.fromisoformat(proof["verifiedAt"])
            if verified.utcoffset() is None:
                raise ValueError("Verifier timestamp requires a UTC offset")
            verified = verified.astimezone(timezone.utc)
            row = settled.get(proof["threadId"])
            if row is None or proof["threadId"] == target or verified <= since:
                continue
            if (proof["revision"] != path.name or not HEX.fullmatch(proof["objective"])
                    or not proof["message"].strip() or " Evidence at " not in proof["message"]
                    or row["latestRunId"] != proof["runId"]):
                gaps += 1
                continue
            result = read_thread(call, row["threadId"], environment)
            thread = result["thread"]
            if (thread["settled"] is not True or thread["archived"] is not False
                    or thread["projectId"] != proof["projectId"]
                    or thread["createdAt"] != proof["threadCreatedAt"]
                    or thread["latestRunId"] != proof["runId"]
                    or assistant_text(result) != proof["message"]):
                gaps += 1
                continue
            raw_link = thread.get("link") or ""
            native = THREAD_LINK.fullmatch(raw_link)
            link = native[1] if native else raw_link if HOSTED_LINK.fullmatch(raw_link) else ""
            if not link or not row["title"].strip():
                gaps += 1
                continue
            entry = (verified.isoformat(), proof["objective"], row["title"],
                     proof["message"], path.name, link)
            if entry > entries.get(proof["objective"], ()):
                entries[proof["objective"]] = entry
    return sorted(entries.values(), reverse=True), gaps


def single_line(value, limit):
    value = " ".join(value.split())
    value = value[:limit - 1] + "…" if len(value) > limit else value
    return re.sub(r"([\\`*_{}\[\]<>])", r"\\\1", value)


def render(entries):
    lines = [HEADING]
    if not entries:
        return f"{HEADING}\n\nNo verified completions in this window.", 0
    included = 0
    units = len(lines[0])
    for when, _, objective, message, revision, link in entries[:LIMIT]:
        outcome, evidence = message.rsplit(" Evidence at ", 1)
        entry = (f"\n\n- **{single_line(objective, 180)}** · {when}"
                 f"\n  {single_line(outcome, 240)}"
                 f"\n  Independent verification at {single_line(evidence, 350)}"
                 f"\n  [Verified thread]({link}) · proof `{revision}`")
        entry_units = len(entry.encode("utf-16-le")) // 2
        # Keep complete entries and reserve space for the omitted-count footer.
        if units + entry_units > RENDER_LIMIT - 100:
            break
        lines.append(entry)
        units += entry_units
        included += 1
    if included < len(entries):
        lines.append(f"\n\n{len(entries) - included} older completions omitted.")
    return "".join(lines), included


def publish_state(path, value):
    with tempfile.NamedTemporaryFile(dir=path.parent, mode="w", delete=False) as file:
        temporary = Path(file.name)
        try:
            json.dump(value, file)
            file.flush()
            os.fsync(file.fileno())
            os.replace(temporary, path)
        finally:
            temporary.unlink(missing_ok=True)


def read_state(path, target):
    try:
        state = json.loads(path.read_text())
    except FileNotFoundError:
        return {}
    if state["threadId"] != target:
        raise ValueError("Digest state belongs to a different thread")
    return state


def refresh(call, trigger, path, target, sources, since):
    path.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
    pending_path = path.with_suffix(".pending.json")
    with path.with_suffix(".lock").open("a") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        state = read_state(path, target)
        pending = read_state(pending_path, target)
        entries, gaps = ([], pending["gaps"]) if pending else collect(call, sources, target, since)
        if not entries and not state and not pending:
            return {"status": "empty", "gaps": gaps}
        result = read_thread(call, target)
        thread = result["thread"]
        if (thread["title"] != TITLE or thread["archived"] is not False
                or thread.get("pinned") is True or thread.get("readOnly")
                or thread["pendingRequestCount"] != 0 or thread.get("waitingForInput")
                or thread.get("pendingQuestionRequestIds")):
            raise ValueError("Digest thread is unavailable or has pending input")
        current = assistant_text(result)
        if pending and current == pending["message"] and thread["activeRunId"] is None:
            publish_state(path, {key: value for key, value in pending.items() if key != "message"})
            pending_path.unlink()
            return {"status": "published", "gaps": gaps}
        if thread["activeRunId"] is not None:
            return {"status": "awaiting_readback", "gaps": gaps}
        if not pending:
            message, included = render(entries)
            if digest(message) == state.get("content") and current == message:
                return {"status": "unchanged", "gaps": gaps}
            generation = state.get("generation", 0) + 1
            pending = {"threadId": target, "generation": generation,
                       "batch": digest([target, generation, message]),
                       "content": digest(message), "message": message, "gaps": gaps,
                       "objectives": [row[1] for row in entries[:included]]}
            # Reserve one immutable payload before any potentially ambiguous POST.
            publish_state(pending_path, pending)
        encoded = base64.b64encode(pending["message"].encode()).decode()
        trigger({"batch": pending["batch"], "digestBase64": encoded})
        return {"status": "awaiting_readback", "gaps": gaps}


def post_webhook(data):
    request = Request(os.environ["T3_DIGEST_WEBHOOK_URL"], json.dumps(data).encode(),
                      {"Content-Type": "application/json"}, method="POST")
    with urlopen(request, timeout=15) as response:
        if not 200 <= response.status < 300:
            raise ValueError("T3 webhook did not accept the digest")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--thread", required=True, help="ID of the dedicated digest thread")
    parser.add_argument("--state", type=Path, default=STATE.parent / "completion-digest.json")
    parser.add_argument("--source", nargs=2, action="append", metavar=("ENVIRONMENT", "PROOF_DIR"),
                        help="Linked T3 environment and its trusted verifier proof directory; use - for local")
    parser.add_argument("--since", type=datetime.fromisoformat,
                        default=datetime.min.replace(tzinfo=timezone.utc),
                        help="Optional last-visit cutoff with UTC offset")
    args = parser.parse_args()
    if args.since.utcoffset() is None:
        parser.error("--since requires a UTC offset")
    sources = [(None if env == "-" else env, Path(path))
               for env, path in args.source] if args.source else [(None, STATE)]
    os.umask(0o077)
    try:
        result = refresh(questions.T3ThreadClient()._call_tool, post_webhook,
                         args.state, args.thread, sources, args.since)
    except (OSError, ValueError, KeyError, TypeError, AttributeError, questions.T3SurfaceError) as exc:
        print(json.dumps({"status": "unknown", "error": type(exc).__name__}))
        return 1
    print(json.dumps(result))
    return 0


if __name__ == "__main__":
    sys.exit(main())
