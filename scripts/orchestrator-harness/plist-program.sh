#!/usr/bin/env bash
# plist-program.sh — the ONE parser for a launchd job's program (agent-infra#4865).
#
# Sourced by install.sh and mac-self-pin.sh so the installer and the stale-plist repair
# cannot disagree about which program an installed job executes. No top-level side effects.
# ⛔ Flatten the file and match each <string> element with an awk loop (no word splitting): two
# earlier parsers broke on one-line ProgramArguments arrays and on program paths containing spaces.
plist_program() { # <plist> -> the program the job execs (first non-interpreter element, else `Program`)
  local flat args prog
  [ -f "$1" ] || return 0
  flat="$(tr '\n' ' ' < "$1" 2>/dev/null || true)"
  args="$(printf '%s' "$flat" | sed -n 's:.*<key>ProgramArguments</key>[[:space:]]*<array>\(.*\)</array>.*:\1:p')"
  prog="$(printf '%s' "$args" | awk '
    { s = $0
      while (match(s, /<string>[^<]*<\/string>/)) {
        v = substr(s, RSTART + 8, RLENGTH - 17)
        print v
        s = substr(s, RSTART + RLENGTH)
      } }' \
    | awk '!(/^-/) && !/(^|\/)(ba|z|k)?sh$/ && !/\/env$/ { print; exit }')"
  if [ -z "$prog" ]; then
    prog="$(printf '%s' "$flat" | sed -n 's:.*<key>Program</key>[[:space:]]*<string>\([^<]*\)<\/string>.*:\1:p')"
  fi
  printf '%s' "$prog"
}

plist_env_value() { # <plist> <key> -> the <string> value in EnvironmentVariables (flattened match)
  local flat
  [ -f "$1" ] || return 0
  flat="$(tr '\n' ' ' < "$1" 2>/dev/null || true)"
  printf '%s' "$flat" | sed -n "s:.*<key>$2</key>[[:space:]]*<string>\([^<]*\)<\/string>.*:\1:p"
}
