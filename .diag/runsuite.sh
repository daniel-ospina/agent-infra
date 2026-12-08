#!/usr/bin/env bash
cd "$1" || exit 1
shift
bash scripts/ci_runner_pool.test.sh > "$1" 2>&1
echo "RC=$?" >> "$1"
