#!/bin/bash
set -euo pipefail

bootstrap="$(cd "$(dirname "$0")/.." && pwd)"
sandbox="$(mktemp -d)"
trap 'rm -rf "$sandbox"' EXIT
workspace="$sandbox/workspace"
mkdir "$workspace"
check="$bootstrap/lib/check-desktop-research.py"

cat > "$workspace/.mcp.json" <<'JSON'
{"mcpServers":{"exa":{},"tortoise":{"command":"legacy","env":{"TOKEN":"fake-secret-marker"}}}}
JSON
if output="$(python3 "$check" "$workspace" 2>&1)"; then
  echo "drift passed unexpectedly" >&2
  exit 1
fi
for finding in "exa is retired" "tortoise uses legacy stdio" "seo-intelligence is missing"; do
  [[ "$output" == *"$workspace/.mcp.json: $finding"* ]]
done
[[ "$output" != *fake-secret-marker* ]]

printf '%s\n' '{"mcpServers":{"tortoise":{"url":"http://localhost:8765"},"seo-intelligence":{}}}' > "$workspace/.mcp.json"
python3 "$check" "$workspace"
if output="$(python3 "$check" "$workspace" "$sandbox" 2>&1)"; then
  echo "missing config passed unexpectedly" >&2
  exit 1
fi
[[ "$output" == *"$sandbox/.mcp.json: seo-intelligence is missing"* ]]

printf '%s\n' '{"mcpServers": []}' > "$workspace/.mcp.json"
if output="$(python3 "$check" "$workspace" 2>&1)"; then
  echo "invalid config passed unexpectedly" >&2
  exit 1
fi
[[ "$output" == *"mcpServers must be an object"* ]]

if [[ ! -x /bin/zsh ]]; then
  echo "Workspace checks passed. Shell and stdio fixtures require /bin/zsh."
  exit 0
fi

export HOME="$sandbox/home" ZDOTDIR="$sandbox/home"
export PERPLEXITY_API_KEY=fake-secret-marker
mkdir "$HOME"
printf '%s\n' 'export PERPLEXITY_API_KEY=fake-secret-marker' > "$HOME/.zshrc"

server="$sandbox/mcp-servers/seo-intelligence"
mkdir -p "$sandbox/pi-bootstrap/lib" "$server/node_modules/.bin"
cp "$check" "$sandbox/pi-bootstrap/lib/"
check="$sandbox/pi-bootstrap/lib/check-desktop-research.py"
cat > "$server/node_modules/.bin/tsx" <<'PY'
#!/usr/bin/env python3
import json
import os
import sys

assert os.environ["PERPLEXITY_API_KEY"] == "fake-secret-marker"

def receive(method):
    request = json.loads(sys.stdin.readline())
    assert request["method"] == method
    return request

def reply(request, result):
    print(json.dumps(dict(jsonrpc="2.0", id=request["id"], result=result)), flush=True)

request = receive("initialize")
reply(request, {"protocolVersion": request["params"]["protocolVersion"]})
receive("notifications/initialized")
request = receive("tools/list")
names = ["perplexity_search", "perplexity_research"]
if os.path.exists("missing-tool"):
    names.pop()
reply(request, {"tools": [{"name": name} for name in names]})
PY
chmod +x "$server/node_modules/.bin/tsx"

expect_verify_failure() {
  if output="$(python3 "$check" --verify 2>&1)"; then
    echo "desktop verification passed unexpectedly" >&2
    exit 1
  fi
  [[ "$output" == *"$1"* && "$output" != *fake-secret-marker* ]]
}

expect_verify_failure "present=false"
cp "$HOME/.zshrc" "$HOME/.zshenv"
chmod 644 "$HOME/.zshenv"
expect_verify_failure "set mode 0600"
chmod 600 "$HOME/.zshenv"
output="$(python3 "$check" --verify 2>&1)"
[[ "$output" == *"stdio OK"* && "$output" != *fake-secret-marker* ]]
touch "$server/missing-tool"
expect_verify_failure "stdio check failed"

echo "Desktop workspace, clean-shell credential, and MCP stdio checks passed."
