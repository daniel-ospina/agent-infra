#!/usr/bin/env python3
"""models-api-key.py — resolve ONE provider credential out of `models.json`, or refuse by NAME.

WHY THIS FILE EXISTS (agent-infra#3488, the defect not just the code)
---------------------------------------------------------------------
`models.json` declares provider credentials with pi's own config-value syntax
(`pi/docs/models.md` § "value resolution"):

    "$NAME"                an environment reference — pi RESOLVES it at load
    "${NAME}_${SUFFIX}"    interpolation inside a larger literal
    "$$" / "$!"            escapes for a literal `$` / `!`
    "!cmd"                 a shell command
    "sk-…"                 a literal credential

pi itself never sends the reference: it resolves the template, and when the variable is
unset it stops with a NAMED failure rather than a 401 (`dist/core/resolve-config-value.js`
→ `resolveConfigValueOrThrow`, measured 2026-11-05 on pi 0.85.1: `$FAKE_KEY_FOR_TESTS`
unset → `No API key found for fakey.`, no request on the wire).

**Every consumer that is NOT pi does not inherit that safety.** A script that reads
`providers.<p>.apiKey` out of the JSON and puts it in an `Authorization: Bearer` header
sends the 17-character string `$DEEPSEEK_API_KEY` AS THE KEY — the provider answers
`401 … "Your api key … is invalid"`, which is indistinguishable from a revoked key, so the
natural remedy (re-login, rotate the key) is the wrong one and does not help. That is
exactly the failure this file exists to remove: **a config error must not travel as an
authentication error.** The three 17/12/15/24-character values in
`pi-bootstrap/pi-config/models.json` are the measured instance.

So: ONE resolver, used by every repo-owned sender, with three properties the ad-hoc
`case "$ref" in \$*) …` guards it replaces did not have:

  1. it RESOLVES what pi would resolve (same template rules, `$$`/`$!` escapes included),
     so a box that configures a key by environment behaves the same in the scripts and in pi;
  2. an unresolvable reference exits **2** with the provider and the MISSING VARIABLE NAME
     on stderr — never the literal, never an empty string that reads as "not configured";
  3. it NEVER executes a `!command` value. Executing a shell command read out of a config
     file on a launchd timer is a decision this file does not take; it refuses by name.

`--name` prints the env var names a provider's apiKey references (nothing for a literal,
nothing for a command) — the "cannot say" answer the spawn gate's `key_gate_var` uses, and
what a reader needs to know WHICH variable to provision.

Usage
    models-api-key.py [--models PATH] [--name] [PROVIDER]

    --models PATH   models.json to read (default: $MODELS_JSON, else ~/.pi/agent/models.json)
    --name          print the referenced env var name(s) instead of the value
    PROVIDER        provider key under `providers` (default: $PI_LANE_PROVIDER, else deepseek)

Exit
    0  a credential was printed (or, with --name, the answer was printed — possibly empty)
    2  no credential: an unresolvable reference (NAMED), a `!command`, an empty resolution,
       a provider that declares no apiKey, or a provider absent from the file
    3  usage error, or the file is missing/unreadable/not JSON

stdout carries ONLY the value (or the names). Every diagnostic goes to stderr, and no
diagnostic ever echoes a resolved credential.
"""

import json
import os
import re
import sys

ENV_VAR_NAME_RE = re.compile(r"^[A-Za-z_][A-Za-z0-9_]*$")
ENV_VAR_NAME_PREFIX_RE = re.compile(r"^[A-Za-z_][A-Za-z0-9_]*")


def parse_template(config):
    """Split a pi config value into template parts, mirroring
    `dist/core/resolve-config-value.js::parseConfigValueTemplate`.

    Returns a list of ("literal", text) / ("env", NAME) tuples. `$$` and `$!` are the
    documented escapes for a literal `$` / `!`; `${NAME}` and `$NAME` are references;
    anything else after a `$` is a literal `$`.
    """
    parts = []

    def append_literal(value):
        if not value:
            return
        if parts and parts[-1][0] == "literal":
            parts[-1] = ("literal", parts[-1][1] + value)
            return
        parts.append(("literal", value))

    index = 0
    while index < len(config):
        dollar = config.find("$", index)
        if dollar < 0:
            append_literal(config[index:])
            break
        append_literal(config[index:dollar])
        nxt = config[dollar + 1:dollar + 2]
        if nxt in ("$", "!"):
            append_literal(nxt)
            index = dollar + 2
            continue
        if nxt == "{":
            end = config.find("}", dollar + 2)
            if end < 0:
                append_literal("$")
                index = dollar + 1
                continue
            name = config[dollar + 2:end]
            if ENV_VAR_NAME_RE.match(name):
                parts.append(("env", name))
            else:
                append_literal(config[dollar:end + 1])
            index = end + 1
            continue
        match = ENV_VAR_NAME_PREFIX_RE.match(config[dollar + 1:])
        if match:
            parts.append(("env", match.group(0)))
            index = dollar + 1 + len(match.group(0))
            continue
        append_literal("$")
        index = dollar + 1
    return parts


def is_command(config):
    """pi's `!cmd` form — a shell command, not a credential."""
    return isinstance(config, str) and config.startswith("!")


def env_names(config):
    """The distinct env var names a config value references, in first-seen order."""
    if not isinstance(config, str) or is_command(config):
        return []
    names = []
    for kind, value in parse_template(config):
        if kind == "env" and value not in names:
            names.append(value)
    return names


def is_reference(config):
    """True when pi would RESOLVE this value rather than send it.

    The same predicate `pi-bootstrap/lib/merge-models.py` applies (a shipped reference must
    never overwrite a live literal credential); `pi-bootstrap/tests/test-models-apikey.sh`
    pins the two implementations against one table so they cannot drift apart silently.
    """
    return is_command(config) or bool(env_names(config))


def resolve(config, env=None):
    """Resolve a config value to its literal string, or None when a reference is unresolvable.

    `env` overrides the process environment (tests). A reference whose variable is unset
    yields None — the caller names it from `missing()` rather than receiving the reference.
    """
    source = os.environ if env is None else env
    if is_command(config):
        return None
    out = ""
    for kind, value in parse_template(config):
        if kind == "literal":
            out += value
            continue
        resolved = source.get(value)
        if resolved is None or resolved == "":
            return None
        out += resolved
    return out


def missing(config, env=None):
    """The env var names a value needs but cannot find — the NAMED part of the refusal."""
    source = os.environ if env is None else env
    return [n for n in env_names(config) if not source.get(n)]


def _fail(code, message):
    sys.stderr.write(message.rstrip("\n") + "\n")
    return code


def main(argv):
    models_path = os.environ.get("MODELS_JSON") or os.path.join(
        os.path.expanduser("~"), ".pi", "agent", "models.json"
    )
    provider = os.environ.get("PI_LANE_PROVIDER") or "deepseek"
    want_names = False

    args = list(argv[1:])
    positional = []
    while args:
        arg = args.pop(0)
        if arg == "--models":
            if not args:
                return _fail(3, "usage: models-api-key.py [--models PATH] [--name] [PROVIDER]")
            models_path = args.pop(0)
        elif arg.startswith("--models="):
            models_path = arg.split("=", 1)[1]
        elif arg == "--name":
            want_names = True
        elif arg in ("-h", "--help"):
            sys.stdout.write(__doc__.split("Usage", 1)[1].split("Exit", 1)[0])
            return 0
        elif arg.startswith("-"):
            return _fail(3, "usage: models-api-key.py [--models PATH] [--name] [PROVIDER]")
        else:
            positional.append(arg)
    if len(positional) > 1:
        return _fail(3, "usage: models-api-key.py [--models PATH] [--name] [PROVIDER]")
    if positional:
        provider = positional[0]

    try:
        with open(models_path) as fh:
            text = fh.read().strip()
        doc = json.loads(text) if text else {}
    except FileNotFoundError:
        # A box with no models.json has no declared provider — that is "no credential", not
        # a crash: the senders turn this into their documented SKIP, never a placeholder.
        return _fail(2, 'no credential for provider "%s": %s does not exist' % (provider, models_path))
    except (OSError, ValueError) as exc:
        return _fail(3, 'cannot read provider credentials from %s: %s' % (models_path, exc))

    providers = doc.get("providers") if isinstance(doc, dict) else None
    entry = providers.get(provider) if isinstance(providers, dict) else None
    config = entry.get("apiKey") if isinstance(entry, dict) else None

    if want_names:
        # "Cannot say" prints NOTHING and exits 0: a literal, an absent provider and an
        # unreadable value all mean there is no variable name to report.
        if isinstance(config, str):
            for name in env_names(config):
                sys.stdout.write(name + "\n")
        return 0

    if not isinstance(config, str) or config.strip() == "":
        return _fail(
            2,
            'no credential for provider "%s": %s declares no apiKey (set it in auth.json, '
            "in the provider's environment variable, or with `pi /login`)" % (provider, models_path),
        )

    value = resolve(config)
    if value is None:
        if is_command(config):
            return _fail(
                2,
                'no credential for provider "%s": %s apiKey is a shell command ("!"); this '
                "resolver does not execute config-file commands" % (provider, models_path),
            )
        needed = missing(config) or ["?"]
        return _fail(
            2,
            'no credential for provider "%s": %s apiKey references %s, which is UNSET — '
            "refusing to send the reference as a key"
            % (provider, models_path, ", ".join("$" + n for n in needed)),
        )
    if value.strip() == "":
        return _fail(2, 'no credential for provider "%s": its apiKey resolves to an EMPTY value' % provider)

    sys.stdout.write(value)
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
