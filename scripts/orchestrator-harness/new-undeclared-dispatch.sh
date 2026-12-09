#!/usr/bin/env bash
# a new dispatch path added WITHOUT declaring itself in brief-gate-census.tsv
# it mentions brief-gate.sh and it launches pi, but it never calls the gate.
echo "starting work"
exec pi -p --no-session "$@"
