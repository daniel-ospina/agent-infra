"""Synthetic T3 and receipt snapshots for #5148."""
import unittest

from attention_sweep import inspect_turn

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


if __name__ == "__main__":
    unittest.main()
