"""Synthetic T3 and receipt snapshots for #5148."""
import unittest

from attention_sweep import inspect_turn, sweep_page

NOW = 1735690200
TID = "ordinary"
RUN = "finished"


def fixture(message="Should I merge the PR?", **overrides):
    thread = {
        "threadId": TID, "latestRunId": RUN, "activeRunId": None,
        "updatedAt": "2025-01-01T00:00:00Z", "status": "completed",
        "createdBy": "user", "creationSource": "web",
        "parentThreadId": None, "relationshipToParent": None,
        "archived": False, "settled": False, "pendingRequestCount": 0,
        "pendingBackgroundTasks": [], "pullRequests": [],
    }
    thread.update(overrides)
    return {
        "thread": thread,
        "recentRuns": [{"runId": RUN, "status": "completed",
                        "completedAt": "2025-01-01T00:00:00Z"}],
        "items": [{"type": "assistant_message", "status": "completed", "runId": RUN,
                   "sourceThreadId": TID, "visibility": "local", "text": message,
                   "textTruncated": False, "position": 3}],
    }


class AttentionTest(unittest.TestCase):
    def classify(self, snapshot, *, held=(), managed=(), verified=False):
        return inspect_turn(snapshot, now=NOW, quiet_seconds=300, held=set(held),
                            managed=set(managed), verified=verified)

    def test_finished_unsubmitted_owner_decision(self):
        self.assertEqual(self.classify(fixture()), "missed_gate")

    def test_reply_instructions_after_question_preserve_the_gate(self):
        snapshot = fixture("Should I merge the PR?\n\nReply with YES or NO.")
        self.assertEqual(self.classify(snapshot), "missed_gate")

    def test_explicit_ci_wait_preempts_a_later_question(self):
        snapshot = fixture("I am waiting for CI.\n\nShould I merge the PR?")
        self.assertEqual(self.classify(snapshot), "waiting")

    def test_resolved_question_and_factual_confirmation_are_ambiguous(self):
        self.assertEqual(self.classify(fixture("Should I merge it?\n\nI merged it.")), "ambiguous")
        self.assertEqual(self.classify(fixture("Please confirm that the docs are visible.")), "ambiguous")

    def test_declarative_approval_is_a_gate(self):
        self.assertEqual(self.classify(fixture("Please approve deleting the production data.")),
                         "missed_gate")

    def test_routine_question_stays_with_existing_owner(self):
        self.assertEqual(self.classify(fixture("Should I file a bug for this?")), "routine")

    def test_explicit_remaining_work_is_only_a_candidate(self):
        self.assertEqual(self.classify(fixture("I stopped before running the requested tests.")),
                         "unfinished_candidate")

    def test_watched_pr_takes_precedence_over_question(self):
        self.assertEqual(self.classify(fixture(pullRequests=[{"watching": True}])), "waiting")

    def test_verified_completion_requires_independent_evidence(self):
        self.assertEqual(self.classify(fixture("Done."), verified=True), "verified_complete")
        self.assertEqual(self.classify(fixture("Done.")), "ambiguous")

    def test_recent_activity_is_ignored(self):
        self.assertEqual(self.classify(fixture(updatedAt="2025-01-01T00:05:01Z")), "skip")

    def test_quiet_window_exact_boundary_is_eligible(self):
        self.assertEqual(self.classify(fixture(updatedAt="2025-01-01T00:05:00Z")),
                         "missed_gate")

    def test_active_run_is_excluded_regardless_of_age(self):
        self.assertEqual(self.classify(fixture(status="running", activeRunId=RUN)), "skip")

    def test_queued_run_is_excluded_without_an_active_run_id(self):
        self.assertEqual(self.classify(fixture(status="queued")), "skip")

    def test_archived_and_settled_threads_are_excluded(self):
        self.assertEqual(self.classify(fixture(archived=True)), "skip")
        self.assertEqual(self.classify(fixture(settled=True)), "skip")

    def test_new_human_message_invalidates_the_previous_assistant_ask(self):
        snapshot = fixture()
        snapshot["items"].insert(0, {"type": "user_message", "position": 4,
                                    "sourceThreadId": TID, "visibility": "local"})
        self.assertEqual(self.classify(snapshot), "unknown")

    def test_subagent_and_managed_lane_are_excluded(self):
        self.assertEqual(self.classify(fixture(relationshipToParent="subagent")), "skip")
        self.assertEqual(self.classify(fixture(), managed={TID}), "skip")
        self.assertEqual(self.classify(fixture(createdBy="user", creationSource="mcp")), "skip")

    def test_open_receipt_preempts_the_sweep(self):
        self.assertEqual(self.classify(fixture(), held={TID}), "waiting")

    def test_pending_input_preempts_the_sweep(self):
        self.assertEqual(self.classify(fixture(pendingRequestCount=1)), "waiting")

    def test_pending_question_ids_preempt_even_if_request_count_is_zero(self):
        self.assertEqual(self.classify(fixture(pendingQuestionRequestIds=["gate"])), "waiting")

    def test_truncated_or_stale_turn_abstains(self):
        snapshot = fixture()
        snapshot["items"][0]["textTruncated"] = True
        self.assertEqual(self.classify(snapshot), "unknown")
        self.assertEqual(self.classify(fixture(latestRunId="different")), "unknown")

    def test_malformed_or_missing_snapshot_abstains(self):
        self.assertEqual(self.classify({}), "unknown")


class SweepTest(unittest.TestCase):
    def setUp(self):
        self.snapshot = fixture()
        self.summary = self.snapshot["thread"].copy()
        self.receipts = {"authoritative": True, "errors": [], "receipts": []}
        self.calls = []
        self.next_cursor = 20

    def call(self, name, args):
        self.calls.append((name, args))
        if name == "t3_thread_list":
            return {"threads": [self.summary], "nextCursor": self.next_cursor}
        if name == "t3_thread_read":
            return self.snapshot
        self.fail(f"Unexpected tool call {name}")

    def sweep(self, *, managed=(), cursor=0):
        return sweep_page(self.call, self.receipts, now=NOW, managed=set(managed), cursor=cursor)

    def test_observes_bounded_page_and_returns_next_cursor(self):
        result = self.sweep()
        self.assertEqual(result["nextCursor"], 20)
        self.assertEqual(result["observations"], [
            {"threadId": TID, "runId": RUN, "classification": "missed_gate"},
        ])
        self.assertEqual([name for name, _ in self.calls], ["t3_thread_list", "t3_thread_read"])
        self.assertEqual(self.calls[0][1]["includeSubagents"], False)
        self.assertEqual(self.calls[0][1]["limit"], 20)
        self.assertEqual(self.calls[1][1]["limit"], 4)

    def test_resumes_at_the_explicit_cursor(self):
        self.next_cursor = None
        self.assertIsNone(self.sweep(cursor=20)["nextCursor"])
        self.assertEqual(self.calls[0][1]["cursor"], 20)

    def test_truncated_turn_does_not_hide_other_reads_on_the_page(self):
        self.snapshot["items"][0]["textTruncated"] = True
        other = fixture(threadId="other")
        other["items"][0]["sourceThreadId"] = "other"

        def call(name, args):
            if name == "t3_thread_list":
                return {"threads": [self.summary, other["thread"]], "nextCursor": 20}
            if name == "t3_thread_read" and args["threadId"] == "other":
                return other
            return self.call(name, args)

        result = sweep_page(call, self.receipts, now=NOW, managed=set())
        self.assertEqual(result["observations"], [
            {"threadId": TID, "runId": RUN, "classification": "unknown"},
            {"threadId": "other", "runId": RUN, "classification": "missed_gate"},
        ])
        self.assertEqual(result["nextCursor"], 20)
        self.assertEqual(result["status"], "partial")

    def test_restart_reports_same_identity_without_writing(self):
        first, second = self.sweep(), self.sweep()
        self.assertEqual(first, second)
        self.assertEqual(len(self.calls), 4)

    def test_owned_threads_do_not_trigger_history_reads(self):
        self.receipts["receipts"] = [{"t3_thread_id": TID}]
        self.assertEqual(self.sweep()["observations"], [])
        self.receipts["receipts"] = []
        self.assertEqual(self.sweep(managed={TID})["observations"], [])
        self.assertEqual([name for name, _ in self.calls], ["t3_thread_list", "t3_thread_list"])

    def test_unattributed_receipt_marks_a_page_partial(self):
        self.receipts["receipts"] = [{"t3_thread_id": ""}]
        result = self.sweep()
        self.assertEqual(result["status"], "partial")
        self.assertEqual(result["unattributedReceipts"], 1)
        self.assertEqual(result["observations"][0]["classification"], "missed_gate")

    def test_incomplete_receipt_store_blocks_the_batch(self):
        self.receipts["authoritative"] = False
        self.assertEqual(self.sweep()["status"], "unknown")
        self.assertEqual(self.calls, [])

    def test_t3_timeout_does_not_advance_cursor(self):
        def unavailable(name, args):
            self.calls.append((name, args))
            raise TimeoutError("synthetic outage")

        result = sweep_page(unavailable, self.receipts, now=NOW, managed=set())
        self.assertEqual(result, {"status": "unknown", "reason": "t3-observation"})
        self.assertEqual([name for name, _ in self.calls], ["t3_thread_list"])

    def test_missing_list_timestamp_returns_unobserved_page(self):
        self.summary["updatedAt"] = None
        self.assertEqual(self.sweep(), {"status": "unknown", "reason": "t3-observation"})

    def test_changed_run_between_list_and_read_does_not_advance_cursor(self):
        self.snapshot["thread"]["latestRunId"] = "newer-run"
        result = self.sweep()
        self.assertEqual(result, {"status": "unknown", "reason": "t3-observation"})


if __name__ == "__main__":
    unittest.main()
