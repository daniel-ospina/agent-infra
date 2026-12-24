#!/usr/bin/env bash
# sync-tortoise-skills.test.sh — CI wrapper discovered by scripts/run-bash-shards.sh (#4672).
set -euo pipefail
REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
node --test "$REPO_ROOT/scripts/sync-tortoise-skills.test.mjs"
node --test "$REPO_ROOT/pi-bootstrap/tests/test-tortoise-skills-loader.mjs"
