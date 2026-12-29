#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
fixture="$(mktemp -d)"
trap 'rm -rf "$fixture"' EXIT
cell="$fixture/cell"
agent_bin="$cell/.pi/agent/bin"
mkdir -p "$agent_bin" "$fixture/bin"
cp "$ROOT/scripts/orchestrator-harness/spawn-gate.sh" "$agent_bin/pi"
cp "$ROOT/pi-bootstrap/lib/cell-research-env.sh" "$agent_bin/"
cat > "$fixture/bin/pi" <<'PI'
#!/usr/bin/env bash
[[ ${CELL_RESEARCH_LAUNCH:-} = 1 && -z ${OTHER_ENV:-} ]] || exit 1
printf 'key_length=%d arg=%s\n' "${#PERPLEXITY_API_KEY}" "$1"
PI
chmod +x "$agent_bin/pi" "$fixture/bin/pi"

export HOME="$cell" PATH="$agent_bin:$fixture/bin:$PATH"
export AGENT_INFRA_PATH="$ROOT" MAX_LOAD=999999 MEM_MIN_AVAIL_MB=1
unset O O_WORK
unset PERPLEXITY_API_KEY ENV_FILE CELL_RESEARCH_LAUNCH OTHER_ENV
fixture_value="$(printf '%013d' "$$")"
umask 077
printf 'PERPLEXITY_API_KEY=%q\nOTHER_ENV=isolated\n' "$fixture_value" > "$cell/keys.env"

[[ "$(pi probe)" = 'key_length=13 arg=probe' ]]
[[ "$(PERPLEXITY_API_KEY=0 pi probe)" = 'key_length=1 arg=probe' ]]
printf 'declare -x PERPLEXITY_API_KEY=%q\n' "$fixture_value" > "$cell/override.env"
[[ "$(ENV_FILE="$cell/override.env" pi probe)" = 'key_length=13 arg=probe' ]]
[[ "$(ENV_FILE="$cell/absent.env" pi probe)" = 'key_length=0 arg=probe' ]]
printf 'exit 0\n' > "$cell/empty.env"
[[ "$(ENV_FILE="$cell/empty.env" pi probe)" = 'key_length=0 arg=probe' ]]
trace="$(bash -x "$agent_bin/pi" probe 2>&1)"
[[ "$trace" = *'key_length=13 arg=probe'* && "$trace" != *"$fixture_value"* ]]
chmod 666 "$cell/keys.env"
[[ "$(pi probe)" = 'key_length=0 arg=probe' ]]
printf 'cell research launch tests passed\n'
