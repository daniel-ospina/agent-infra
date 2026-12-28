# Plan — `#5015` Mac owner-question relay activation

## Problem
`tools/fleet/owner_question_watch.py` shipped as a one-shot CLI (`poll`/`reply`, mode `0644`) with no durable macOS `launchd` trigger, no single-instance lock, no `keys.env` fallback for `OWNER_QUESTION_WATCH_T3_THREAD_ID`, no `watch`/`health` commands, no ordinary inbox reply intake, and CLI-heavy phone messages. In addition, `question_triage._git_fetch_files()` ran per-ref `git rev-parse` + `git cat-file -p` processes after batched fetch, taking ~25–33s per Mac `list-open`.

## Design
1. **Managed macOS daemon (`templates/launchd/com.eldato.owner-question-watch.plist`):** runs `~/.pi/agent/scripts/fleet/owner_question_watch.py watch --mac-only` (`100755`) every 60s (`RunAtLoad=true`, `ProcessType=Background`, self-logging capped `0600` JSONL log). Non-Darwin platforms exit `0` cleanly under `--mac-only`.
2. **Serialization & config (`tools/fleet/owner_question_watch.py`):** `fcntl.flock` prevents overlapping `poll`/`watch` passes (exits `0` with `skipped: "busy"`) and serializes `reply` (bounded wait). `resolve_watch_config()` reads trusted `keys.env` (regular file, owned by uid, not group/other writable) only when the default state file is used, and respects explicit env vars including `""` opt-out.
3. **Phone-sized copy & ordinary reply intake:** `build_mac_question_message()` removes all raw CLI commands, flags, and internal tool names. `ingest_inbox_replies()` reads `t3 thread show <tid> --messages 50 --json`, baselines existing messages on first activation so historical chat is never replayed, ignores non-user/agent-sent/watcher-posted messages, disambiguates explicit `Ref: oq-...` / `#issue` / `PR #N`, routes plain replies iff exactly one active foreign entry exists, posts a single disambiguation notice on ambiguity, and leaves transient send failures retryable.
4. **Shared-inbox last-open Mac unpin guard:** closing one foreign group keeps the shared Mac inbox thread pinned while any peer foreign group or local open gate shares that `mac_thread_id`.
5. **Health & batched local blob reads:** `health --json` verifies `last_poll.status == "ok"` within `--max-age-seconds` (default 300s). `_git_fetch_files()` verifies chunks with one `git for-each-ref` + one `git cat-file --batch`, falling back to `_git_fetch_verify_one` on any mismatch or error.

## Constraints
- Preserves `#4952` zero cell->Mac peer links (outbound-only `cmux vm exec` and shared Git CAS store).
- No private inbox thread IDs, remote URLs, or VM IDs in git, logs, or tests.
- No live test alerts or pins to the owner.

## Verification
- `pytest scripts/test_owner_question_watch.py mcp-servers/orchestrator/test_question_triage.py -q`
- `plutil -lint templates/launchd/com.eldato.owner-question-watch.plist`
- `bash scripts/install-launchd.test.sh`
- `bash scripts/fleet-schedule.test.sh`
- `bash scripts/check-no-sigpipe-grep.sh`
- Post-merge Mac rollout: `install-launchd.sh --status`, `launchctl print`, `owner_question_watch.py health --json`, timed `list-open`, and isolated `env -i` deployed-binary synthetic E2E check.
