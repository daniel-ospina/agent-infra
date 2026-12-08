#!/usr/bin/env bash
# N-run of the SAME race arm, on the tree at the EXACT sha CI red ed on (rep4363 = b9fe10247).
cd /home/cmux/agent-infra/.worktrees/rep4363 || exit 1
N="${1:-40}"; out=/home/cmux/agent-infra/.worktrees/lm4363/.diag/nrun.txt
: >"$out"
hits=0; other=0; green=0
for i in $(seq 1 "$N"); do
  o="$(bash scripts/race-arm.sh 2>&1)"
  if grep -q 'got: 2, want: 1' <<<"$o"; then
    hits=$((hits+1)); printf '%s\n' "$o" > "/home/cmux/agent-infra/.worktrees/lm4363/.diag/HIT-$i.txt"
    printf 'run %s: HIT got:2\n' "$i" >>"$out"
  elif ! grep -q 'RESULT pass=5 fail=0' <<<"$o"; then
    other=$((other+1)); printf '%s\n' "$o" > "/home/cmux/agent-infra/.worktrees/lm4363/.diag/OTHER-$i.txt"
    printf 'run %s: OTHER (not clean)\n' "$i" >>"$out"
  else
    green=$((green+1))
  fi
done
printf 'TOTAL n=%s green=%s got2=%s other=%s\n' "$N" "$green" "$hits" "$other" >>"$out"
