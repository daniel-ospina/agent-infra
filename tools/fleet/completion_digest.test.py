#!/usr/bin/env python3
"""Synthetic completion proof, T3 scheduled webhook and thread readback tests."""
import base64
import json
from datetime import datetime, timezone
from pathlib import Path
import tempfile
import unittest

from completion_digest import assistant_text, refresh, render, END_POSITION, LIMIT, RENDER_LIMIT, TITLE

BEGINNING = datetime.min.replace(tzinfo=timezone.utc)
PROOF_TEXT = "Shipped the fix. Evidence at abc123 — src/fix.py:12"


class DigestTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.path = Path(temp.name)
        self.proofs = self.path / "proofs"
        self.proofs.mkdir()
        self.state = self.path / "digest.json"
        self.threads = {}
        self.published = None
        self.calls = []
        self.webhooks = []
        self.read_overrides = {}
        self.replies = {}

    def proof(self, thread, key, date):
        self.threads[thread] = {"threadId": thread, "title": f"Original {thread}", "latestRunId": "r1",
                                "settled": True, "projectId": "p", "createdAt": "created",
                                "archived": False, "link": f"[{thread}](t3-thread://v2/environment/{thread})"}
        revision = f"{len(list(self.proofs.iterdir())) + 1:064x}"
        (self.proofs / revision).write_text(json.dumps(
            {"revision": revision, "objective": key * 64,
             "threadId": thread, "runId": "r1", "message": PROOF_TEXT, "projectId": "p",
             "threadCreatedAt": "created", "verifiedAt": f"2027-01-{date:02}T00:00:00+00:00"}))
        return revision

    def call(self, name, args):
        self.calls.append((name, args))
        if name == "t3_thread_list":
            self.assertTrue(args["settled"])
            return {"threads": list(self.threads.values()), "nextCursor": None}
        self.assertEqual(name, "t3_thread_read")
        tid = args["threadId"]
        thread = self.threads.get(tid) or {
            "threadId": tid, "title": TITLE, "archived": False,
            "pendingRequestCount": 0, "activeRunId": None, "latestRunId": "r1"}
        thread = dict(thread, **self.read_overrides.get(tid, {}))
        message = self.replies.get(tid, self.published if tid == "digest" else PROOF_TEXT)
        template = {"type": "assistant_message", "status": "completed", "textTruncated": False,
                    "sourceThreadId": tid, "visibility": "local"}
        items = [dict(template, position=n, runId="old", text="Older message") for n in range(15)]
        if message is not None:
            items.append(dict(template, position=18, runId=thread["latestRunId"], text=message))
        limit = args.get("limit", 10)
        if "beforePosition" in args:
            items = [item for item in items if item["position"] < args["beforePosition"]][-limit:]
        else:
            items = items[:limit]
        return {"thread": thread, "items": items}


    def sweep(self, trigger=None, cutoff=BEGINNING):
        return refresh(self.call, trigger or self.webhooks.append, self.state, "digest",
                       [("linked-cell", self.proofs)], cutoff)

    def delivered(self):
        return base64.b64decode(self.webhooks[-1]["digestBase64"]).decode()

    def test_fields_order_and_replay_after_readback(self):
        older = self.proof("older", "a", 1)
        self.proof("newer", "b", 2)
        self.assertEqual(self.sweep()["status"], "awaiting_readback")
        self.assertFalse(self.state.exists())
        self.published = self.delivered()
        self.assertLess(self.published.index("Original newer"), self.published.index("Original older"))
        for text in ("Shipped the fix.", "src/fix.py:12", "2027-01-02", older, "t3-thread://v2/environment/older"):
            self.assertIn(text, self.published)
        self.assertEqual(self.sweep()["status"], "published")
        self.assertEqual(self.sweep()["status"], "unchanged")
        self.assertEqual(len(self.webhooks), 1)
        self.assertEqual({name for name, _ in self.calls}, {"t3_thread_list", "t3_thread_read"})
        self.assertEqual(self.calls[0][1]["environmentId"], "linked-cell")

    def test_outside_client_hosted_thread_link(self):
        self.proof("hosted", "a", 1)
        url = "https://app.t3.codes/threads/environment/hosted"
        self.threads["hosted"]["link"] = url
        self.sweep()
        self.assertIn(f"[Verified thread]({url})", self.delivered())
        self.assertTrue(self.delivered().startswith("# Verified completions\n"))

    def test_unverified_and_empty_do_not_trigger(self):
        self.assertEqual(self.sweep(), {"status": "empty", "gaps": 0})
        revision = self.proof("unverified", "a", 1)
        path = self.proofs / revision
        proof = json.loads(path.read_text())
        legacy = dict(proof)
        del legacy["verifiedAt"]
        path.write_text(json.dumps(legacy))
        self.assertEqual(self.sweep()["status"], "empty")
        path.write_text(json.dumps(dict(proof, message="A finish claim without evidence")))
        self.assertEqual(self.sweep(), {"status": "empty", "gaps": 1})
        self.assertFalse(self.state.exists())
        self.assertEqual(self.webhooks, [])

    def test_settled_thread_must_match_verified_run(self):
        self.proof("changed", "a", 1)
        self.threads["changed"]["latestRunId"] = "human-followup"
        self.assertEqual(self.sweep(), {"status": "empty", "gaps": 1})
        self.assertEqual(self.webhooks, [])

    def test_readback_must_match_verified_reply_and_settled_identity(self):
        self.proof("settled", "a", 1)
        for field, value in (("settled", False), ("archived", True), ("projectId", "other"),
                             ("createdAt", "recreated"), ("latestRunId", "changed")):
            with self.subTest(field=field):
                self.read_overrides["settled"] = {field: value}
                self.assertEqual(self.sweep(), {"status": "empty", "gaps": 1})
        self.read_overrides.clear()
        self.replies["settled"] = "An unverified replacement"
        self.assertEqual(self.sweep(), {"status": "empty", "gaps": 1})
        self.assertEqual(self.webhooks, [])

    def test_target_never_contributes_to_its_own_digest(self):
        self.proof("digest", "a", 1)
        self.threads["digest"]["title"] = TITLE
        self.published = PROOF_TEXT
        self.assertEqual(self.sweep(), {"status": "empty", "gaps": 0})
        self.assertEqual(self.webhooks, [])
        self.assertTrue(all(name == "t3_thread_list" for name, _ in self.calls))

    def test_delivery_refuses_non_dedicated_or_attention_seeking_target(self):
        self.proof("settled", "a", 1)
        for field, value in (("title", "Work lane"), ("archived", True), ("pinned", True),
                             ("readOnly", True), ("pendingRequestCount", 1),
                             ("waitingForInput", True), ("pendingQuestionRequestIds", ["question"])):
            with self.subTest(field=field):
                self.read_overrides["digest"] = {field: value}
                with self.assertRaisesRegex(ValueError, "unavailable or has pending input"):
                    self.sweep()
        self.assertEqual(self.webhooks, [])
        self.assertFalse(self.state.exists())

    def test_same_objective_and_cutoff(self):
        self.proof("older", "a", 2)
        self.proof("duplicate", "a", 3)
        self.proof("before-visit", "b", 1)
        self.sweep(cutoff=datetime(2027, 1, 1, tzinfo=timezone.utc))
        self.assertIn("Original duplicate", self.delivered())
        self.assertNotIn("Original older", self.delivered())
        self.assertNotIn("Original before-visit", self.delivered())

    def test_send_failure_preserves_previous_state(self):
        self.proof("prior", "a", 1)
        self.sweep()
        self.published = self.delivered()
        self.sweep()
        previous = self.state.read_bytes()
        self.proof("new", "b", 2)

        def failed(_):
            raise OSError("webhook unavailable")

        with self.assertRaises(OSError):
            self.sweep(failed)
        self.assertEqual(self.state.read_bytes(), previous)

    def test_readback_uses_latest_assistant_position(self):
        self.proof("newest", "a", 1)
        result = self.call("t3_thread_read", {"threadId": "newest", "beforePosition": END_POSITION})
        verified = result["items"][-1]
        self.assertEqual(assistant_text(result), PROOF_TEXT)
        result["items"].append(dict(verified, position=19, text="Superseded"))
        self.assertEqual(assistant_text(result), "Superseded")

    def test_pending_snapshot_keeps_its_identity_across_new_sources(self):
        self.proof("first", "a", 1)
        self.sweep()
        first = self.webhooks[-1]
        self.proof("second", "b", 2)
        self.sweep()
        self.assertEqual(self.webhooks[-1], first)
        self.published = self.delivered()
        self.assertEqual(self.sweep()["status"], "published")
        self.sweep()
        self.assertNotEqual(self.webhooks[-1]["batch"], first["batch"])
        self.assertIn("Original second", self.delivered())

    def test_pending_snapshot_preserves_reported_gaps(self):
        self.proof("valid", "a", 1)
        self.proof("changed", "b", 1)
        self.threads["changed"]["latestRunId"] = "different"
        self.assertEqual(self.sweep()["gaps"], 1)
        self.assertEqual(self.sweep()["gaps"], 1)
        self.published = self.delivered()
        self.assertEqual(self.sweep(), {"status": "published", "gaps": 1})

    def test_changed_readback_can_restore_previous_content(self):
        self.proof("first", "a", 1)
        self.sweep()
        first = self.webhooks[-1]
        self.published = self.delivered()
        self.sweep()
        self.published = "Different reply"
        self.assertEqual(self.sweep()["status"], "awaiting_readback")
        self.assertNotEqual(self.webhooks[-1]["batch"], first["batch"])
        self.assertEqual(self.webhooks[-1]["digestBase64"], first["digestBase64"])

    def test_render_limit(self):
        entries = [("time", "key", f"Objective {n}", PROOF_TEXT, "proof", "link")
                   for n in range(LIMIT + 1)]
        text, included = render(entries)
        self.assertEqual(text.count("Independent verification"), LIMIT)
        self.assertEqual(included, LIMIT)
        self.assertIn("1 older completions omitted.", text)

    def test_render_limit_includes_markdown_escaping_and_utf16(self):
        long_proof = ("*" * 240 + " Evidence at " + "[" * 350)
        entries = [("time", "key", "😀" * 180, long_proof, "f" * 64, "t3-thread://v2/e/t")
                   for _ in range(LIMIT)]
        text, included = render(entries)
        shown = text.count("[Verified thread]")
        self.assertIn(r"\*\*", text)
        self.assertIn(r"\[\[", text)
        self.assertEqual(included, shown)
        self.assertGreater(shown, 0)
        self.assertLess(shown, LIMIT)
        self.assertIn(f"{LIMIT - shown} older completions omitted.", text)
        self.assertLessEqual(len(text.encode("utf-16-le")) // 2, RENDER_LIMIT)

    def test_retry_unconfirmed_payload_has_same_replay_key(self):
        self.proof("retry", "a", 1)
        self.sweep()
        self.sweep()
        self.assertEqual(self.webhooks[0], self.webhooks[1])
        self.assertFalse(self.state.exists())


if __name__ == "__main__":
    unittest.main()
