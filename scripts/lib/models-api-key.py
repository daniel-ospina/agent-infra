#!/usr/bin/env python3
r"""models-api-key.py — resolve ONE provider credential out of `models.json`, or refuse by NAME.

WHY THIS FILE EXISTS (agent-infra#3488, the defect not just the code)
---------------------------------------------------------------------
`models.json` declares provider credentials with pi's own config-value syntax
(`pi/docs/models.md` § "value resolution"):

    "$NAME"                an environment reference — pi RESOLVES it at load
    "${NAME}_${SUFFIX}"    interpolation inside a larger literal
    "$$" / "$!"            escapes for a literal `$` / `!`
    "!cmd"                 a shell command
    "sk-…"                 a literal credential

There is a FIFTH class, and it is the one that bites: a value carrying a `$` that pi's
parser cannot consume as an escape or a reference and that yields NO env name — `${FOO`
(unclosed), `${DEEPSEEK-API-KEY}` (a dash is not a legal NAME character), `pre$-x`, `$1`,
`sk-abc$`. pi degrades each to a literal and sends it, so a caller that mirrors pi would
send it too. **This file refuses it by name (exit 2)**, because for a non-pi consumer the
only alternatives are worse: send a string that a healthy account answers 401 to (a config
error dressed as an auth error), or guess the author's intent. `$$` is pi's documented
escape for a literal `$`, so the remedy is one keystroke and the refusal says so.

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
nothing for a command) — the "cannot say" answer, and what a READER needs to know WHICH
variable to provision. It is a reader's aid and nothing pretends otherwise: the spawn
gate's `key_gate_var` (`scripts/orchestrator-harness/key-gate.sh`) runs its own parse and
does not call this script, so a change here does not move the gate. Every "cannot say"
shape — an absent provider, a missing or unreadable file, a literal, a command — prints
NOTHING and exits 0; only a real credential question exits non-zero.

Usage
    models-api-key.py [--models PATH] [--name] [PROVIDER]

    --models PATH   models.json to read (default: $MODELS_JSON, else ~/.pi/agent/models.json)
    --name          print the referenced env var name(s) instead of the value
    PROVIDER        provider key under `providers` (default: $PI_LANE_PROVIDER, else deepseek)

Exit
    0  a credential was printed (or, with --name, the answer was printed — possibly empty)
    2  no credential: an unresolvable reference (NAMED), a MALFORMED `$` value (NAMED), a
       `!command`, an empty resolution, a provider that declares no apiKey, a provider
       absent from the file, or a models.json that does not exist
    3  usage error, or the file exists but is unreadable / not JSON

(2 for a MISSING file and 3 for an UNREADABLE one is deliberate: both senders branch on
2 vs 3, and "the box has no models.json" is the "no credential, skip" case, not a fault.)

stdout carries ONLY the value (or the names). Every diagnostic goes to stderr, and no
diagnostic ever echoes a resolved credential.
"""

import json
import os
import re
import sys

ENV_VAR_NAME_RE = re.compile(r"^[A-Za-z_][A-Za-z0-9_]*$")
ENV_VAR_NAME_PREFIX_RE = re.compile(r"^[A-Za-z_][A-Za-z0-9_]*")


def _tokenize(config):
    """Yield (kind, text) tokens for a pi config value — the ONE scanner in this repo.

    Mirrors `dist/core/resolve-config-value.js::parseConfigValueTemplate`. Kinds:

      literal    text pi sends verbatim (including the `$$` / `$!` escapes, unescaped)
      env        a reference pi RESOLVES at load (`$NAME` / `${NAME}`)
      u    a `$` pi's parser could not consume and degrades to a literal `$`

    The `u` token is the whole reason this is a generator rather than a list of parts: that
    `$` is a literal to pi, but it is also the only way a value MEANT as a reference can
    miss — see `classify()`. Collapsing it into the neighbouring literal (which
    `parse_template` does, faithfully) loses the one bit the refusal needs, and re-scanning
    for it with a second hand-written loop is how the two predicates in this repo drifted
    apart in the first place (#3488 review B2).
    """
    index = 0
    while index < len(config):
        dollar = config.find("$", index)
        if dollar < 0:
            yield ("literal", config[index:])
            return
        if dollar > index:
            yield ("literal", config[index:dollar])
        nxt = config[dollar + 1:dollar + 2]
        if nxt in ("$", "!"):
            yield ("literal", nxt)
            index = dollar + 2
            continue
        if nxt == "{":
            end = config.find("}", dollar + 2)
            if end < 0:
                yield ("u", "$")
                index = dollar + 1
                continue
            name = config[dollar + 2:end]
            if ENV_VAR_NAME_RE.match(name):
                yield ("env", name)
            else:
                # `${NOT A NAME}` — pi takes the whole token as a literal, but the leading
                # `$` was NOT consumed as a reference or an escape, so this is the malformed
                # class, not a literal credential (`${DEEPSEEK-API-KEY}` is the measured
                # shape: a dash is not a legal name character). Emit the `$` as unconsumed
                # and hand the rest over as literal text — `parse_template` folds them back
                # into the byte-identical part pi produces.
                yield ("u", "$")
                yield ("literal", config[dollar + 1:end + 1])
            index = end + 1
            continue
        match = ENV_VAR_NAME_PREFIX_RE.match(config[dollar + 1:])
        if match:
            yield ("env", match.group(0))
            index = dollar + 1 + len(match.group(0))
            continue
        yield ("u", "$")
        index = dollar + 1


def parse_template(config):
    """Split a pi config value into template parts, mirroring
    `dist/core/resolve-config-value.js::parseConfigValueTemplate`.

    Returns a list of ("literal", text) / ("env", NAME) tuples — pi's own view of the
    value, in which a `$` it cannot consume is just a literal `$`. That is faithful to pi
    and is NOT the classification this file acts on; `classify()` is.
    """
    parts = []

    def append_literal(value):
        if not value:
            return
        if parts and parts[-1][0] == "literal":
            parts[-1] = ("literal", parts[-1][1] + value)
            return
        parts.append(("literal", value))

    for kind, value in _tokenize(config):
        if kind == "env":
            parts.append(("env", value))
        else:
            append_literal(value)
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


# The five classes of an `apiKey` value. Declared as strings (not an enum) so a caller can
# print the one it got, and so the corpus pin in `pi-bootstrap/tests/test-models-apikey.sh`
# can read them without importing an enum member per value.
ABSENT = "absent"        # no apiKey at all, or whitespace only
COMMAND = "command"      # `!cmd` — pi executes it; this file never does
REFERENCE = "reference"  # `$NAME` / `${NAME}` somewhere in the value — pi resolves it
MALFORMED = "malformed"  # a `$` pi degrades to a literal and NO env name — refused here
LITERAL = "literal"      # a credential pi sends verbatim


def classify(config):
    """The ONE classification of a config value this repo takes decisions on.

    `pi-bootstrap/lib/merge-models.py` IMPORTS this (it does not re-implement it), and the
    suite pins the corpus; so "shipped reference vs live literal" and "may I send this"
    cannot disagree.

    MALFORMED is separated from LITERAL deliberately, and the reason is the asymmetry
    between pi and every other consumer. pi would send `sk-abc$` as-is; a sender in this
    repo must not, because a value that half-looks like a reference is far more likely a
    typo'd `${NAME}` than a credential with a `$` in it — and getting it wrong costs a 401
    on a healthy account. So `is_reference()` answers pi's question ("would pi resolve
    this?") and MALFORMED answers pi's way — False — while `main()` refuses to transmit it.
    """
    if not isinstance(config, str) or config.strip() == "":
        return ABSENT
    if is_command(config):
        return COMMAND
    kinds = [kind for kind, _ in _tokenize(config)]
    if "env" in kinds:
        return REFERENCE
    if "u" in kinds:
        return MALFORMED
    return LITERAL


def is_reference(config):
    """True when pi would RESOLVE this value rather than send it.

    THE single implementation: `pi-bootstrap/lib/merge-models.py` imports this very
    function (a shipped reference must never overwrite a live literal credential). It used
    to carry its own hand-written copy of the test, and the copy disagreed with this one on
    178 of the 1,110 values of length <= 3 over `$ ! { } A 1 - _ ' ' a` — every divergence
    in the direction that DESTROYED a live credential (#3488 review B2). A test table of
    ten hand-picked values could not see it, because all ten sat in the intersection.
    """
    return classify(config) in (COMMAND, REFERENCE)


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
        # Under --name it is the "cannot say" answer, which is exit 0 with no output (#3488
        # review F1: the read used to run before the want_names branch, so a reader asking
        # "which variable should I provision" got exit 2 on the box most in need of it).
        if want_names:
            return 0
        return _fail(2, 'no credential for provider "%s": %s does not exist' % (provider, models_path))
    except (OSError, ValueError) as exc:
        if want_names:
            return 0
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

    if classify(config) == ABSENT:
        # ⛔ NAME ONLY REMEDIES THAT WORK FOR THIS CONSUMER (#3488 review F4). The previous
        # wording offered `auth.json` and `pi /login`; this file never reads `auth.json`, so
        # those send an operator to a fix that leaves the sender skipping forever — the
        # unnamed-skip failure mode in a different costume.
        return _fail(
            2,
            'no credential for provider "%s": %s declares no apiKey — nothing for this '
            "consumer to resolve (it reads the environment only; export the provider's "
            "variable, or declare `\"apiKey\": \"$VAR\"` in the file)"
            % (provider, models_path),
        )

    if classify(config) == MALFORMED:
        # ⛔ THE CLASS pi ITSELF SENDS (#3488 review B1). pi degrades an unconsumable `$` to a
        # literal; a caller that is not pi must not, because the two things it could be
        # (a typo'd reference, a credential that happens to contain `$`) have opposite
        # fixes and neither one is a 401 on a healthy account. The remedy is pi's own escape.
        return _fail(
            2,
            'no credential for provider "%s": %s apiKey carries a `$` that is not a '
            "well-formed reference (a legal name is `[A-Za-z_][A-Za-z0-9_]*`) and names no "
            "variable, so it is neither resolvable nor a literal this resolver will send — "
            "refusing to guess. Write `$$` where a literal `$` was meant, or `${NAME}` to "
            "reference a variable" % (provider, models_path),
        )

    value = resolve(config)
    if value is None:
        if classify(config) == COMMAND:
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
