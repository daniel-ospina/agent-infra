#!/usr/bin/env bash
# install-tortoise-skills.sh — retired legacy installer notice.
#
# This file no longer installs or updates anything. It keeps existing files,
# explains where each kind of user goes next, and performs no I/O, profile
# reads, external invocations or argument reflection.
set -euo pipefail

notice() {
  printf '%s\n' \
    'This installer has retired. No files changed.' \
    '' \
    'Keep existing files. If a separate package manager installed them, update through' \
    'that manager. If you used this script or are unsure which installer wrote your' \
    'files, avoid saved copies and compare your files before migrating. The official' \
    'Tortoise product installer owns migration for existing installs.' \
    '' \
    'For a new setup, inspect https://app.premiselabs.co/install-tortoise-skills.sh and' \
    'the tools it requests first. This retired script installs nothing and changes no' \
    'files.' \
    '' \
    'Codex uses .agents/skills and can change AGENTS.md. Keep .codex/skills intact.'
}

if [ "$#" -eq 1 ]; then
  case "$1" in
    -h|--help)
      notice
      exit 0
      ;;
  esac
fi

if [ "$#" -eq 2 ]; then
  if [ "$1" = "--harness" ]; then
    case "$2" in
      claude|codex|cursor|pi)
        printf '%s\n' 'This legacy installer has retired and did not install or update skills. No files changed. Run with --help for the next safe action.' >&2
        notice
        exit 1
        ;;
    esac
  fi
fi

printf '%s\n' 'Unrecognized invocation. No files changed. This installer is retired; run with --help for guidance.' >&2
notice
exit 2
