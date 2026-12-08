#!/usr/bin/env python3
"""merge-models.py — reconcile the shipped `pi-config/models.json` into a live
`~/.pi/agent/models.json` WITHOUT dropping entries that exist only live (#682).

WHY THIS FILE EXISTS (the defect, not just the code)
----------------------------------------------------
`setup.sh` used to merge with ONE per-provider dict replacement:

    merged["providers"] = {**dst["providers"], **src["providers"]}

Shipped (src) won per PROVIDER KEY, so the whole provider object was replaced —
including its `models[]` array. Any model id the live file carried and the shipped
file did not was deleted, silently, with a success message ("local providers
preserved") that was true only at provider-key granularity. Measured case
(2026-09-09): live carried `deepseek-v4.1-flash-expires-on-0910` with 1,733
recorded calls; one sync removed it, changing model resolution and cost accounting
with no error and no warning. `models.json.bak-bootstrap` is written only on the
FIRST bootstrap, so the loss was unrecoverable.

THE PRECEDENCE RULE (deliberately explicit)
-------------------------------------------
  * providers         — shipped wins per provider KEY; a provider that exists only
                        live is preserved untouched.
  * models[]          — shipped wins per model `id`. A live entry whose id shipped
                        does not declare is APPENDED after the shipped models, in
                        live order. A shipped entry wins WHOLESALE (never a field-
                        level merge): the shipped definition is a coherent unit and
                        is the thing a sync exists to refresh.
  * modelOverrides    — shipped wins per override KEY; a live-only key is preserved.
                        (The same per-provider replacement dropped these too.)
  * apiKey — shipped wins UNLESS the shipped value is an env-REFERENCE (`$NAME`/`${NAME}`, or a
                        `!command`) while the live one is a LITERAL credential. A reference is not
                        a credential, so letting it overwrite a working literal key would DEGRADE
                        the box on every sync — and it is silent, since `pi` then answers "No API
                        key found" and the operator's natural remedy (re-login) is for a different
                        problem (agent-infra#3488). Kept live literals are NAMED in the report, and
                        `apiKey` is the only field with this exception; a live reference still
                        takes the shipped reference.
  * any other provider field — shipped wins. (`apiKey` is NOT one of these: it is the row
                        above, and the reference/literal test it applies is the resolver's own,
                        imported and never re-implemented. This table used to list "any other
                        provider field" ABOVE the exception, so it read as contradicting itself.)

PRESERVE, AND STILL FAIL CLOSED
-------------------------------
Preserving is the right default: sync runs on every session and a drop is
unrecoverable. But `lost_entries()` re-derives the invariant independently of the
merge — every provider, model id and override key present live must be present
after — and if it ever is not, this script writes NOTHING and exits 1 naming the
entries. So "preserved" is enforced, not merely printed.

Usage:  python3 merge-models.py <shipped.json> <live.json>
Exit:   0 = merged (the live path was written); 1 = refused (nothing written);
        2 = usage error.
"""

import json
import os
import shutil
import sys
import tempfile


# ── apiKey: an env-REFERENCE is not a credential (#3488) ────────────────────────────────────
# The shipped file declares credentials as pi config values: `$NAME` / `${NAME}` (interpolated),
# `$$` and `$!` (escapes for a literal `$` / `!`), or `!cmd` (a shell command). pi resolves those
# at load; anything else is a literal credential.
#
# ⛔ THIS MODULE DOES NOT CLASSIFY THEM — it IMPORTS the classification from
# `scripts/lib/models-api-key.py`, the same function the senders use. It used to carry its own
# hand-written copy ("strip `$$`/`$!`, then does a `$` remain?"), and that copy disagreed with the
# resolver on 178 of the 1,110 values of length <= 3 over `$ ! { } A 1 - _ ' ' a` — always in the
# same direction, "the live value is a reference", which made the exception below NOT FIRE for a
# live literal credential containing a `$` and REPLACED it on every sync: the producer defect
# #3488 closes, restored for that shape (#3488 review B2). The suite's ten-value comparison table
# could not see it, because all ten values sat in the intersection of the two predicates.
#
# The import is a real deployment dependency, and it fails CLOSED: a tree without the resolver
# refuses to merge rather than classify with a second, divergent implementation.
_RESOLVER_REL = os.path.join("scripts", "lib", "models-api-key.py")
_RESOLVER = {"module": None, "error": None, "tried": []}


class ResolverUnavailable(RuntimeError):
    """The ONE classifier could not be loaded — refuse rather than re-implement it."""


def _resolver_candidates():
    """Where the resolver can be, most authoritative first.

    `setup.sh` — this module's only production caller — runs it from
    `<repo>/pi-bootstrap/lib/`, so two levels up IS the repo root. `AGENT_INFRA_PATH` (a checkout
    elsewhere) is the fallback for a caller invoked from a copy.
    """
    here = os.path.dirname(os.path.abspath(__file__))
    yield os.path.join(here, os.pardir, os.pardir, _RESOLVER_REL)
    infra = os.environ.get("AGENT_INFRA_PATH") or ""
    if infra.strip():
        yield os.path.join(infra, _RESOLVER_REL)


def _load_resolver():
    import importlib.util

    for candidate in _resolver_candidates():
        path = os.path.normpath(candidate)
        if path in _RESOLVER["tried"]:
            continue
        _RESOLVER["tried"].append(path)
        if not os.path.isfile(path):
            continue
        spec = importlib.util.spec_from_file_location("models_api_key", path)
        if spec is None or spec.loader is None:
            continue
        module = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(module)
        if not hasattr(module, "is_reference"):
            continue
        _RESOLVER["module"] = module
        _RESOLVER["error"] = None
        return module
    _RESOLVER["error"] = (
        "scripts/lib/models-api-key.py could not be loaded (tried: %s)"
        % (", ".join(_RESOLVER["tried"]) or "nothing")
    )
    return None


def _resolver():
    module = _RESOLVER["module"]
    if module is not None:
        return module
    module = _load_resolver()
    if module is None:
        raise ResolverUnavailable(_RESOLVER["error"])
    return module


def _is_credential_reference(value):
    """True when pi would RESOLVE this value rather than send it (`$NAME`, `${NAME}`, `!cmd`).

    An ALIAS of the resolver's `is_reference`, not a re-implementation — that is the point.
    Note what it deliberately answers for a MALFORMED `$` value (`${FOO`, `sk-abc$`): False, i.e.
    "pi would send this". So a live value of that shape is a LIVE LITERAL here and is KEPT —
    while the resolver, which is the thing that actually transmits it, refuses to send it.
    """
    return bool(_resolver().is_reference(value))


def _keep_live_literal_key(prov, live, shipped):
    """Restore a LIVE literal `apiKey` the shipped env-reference just overwrote.

    Returns True when the live credential was kept. The exception is deliberately narrow: it
    fires only on (shipped is a reference) AND (live is a non-empty literal). Every other pair
    keeps the documented "shipped wins" rule, including reference-over-reference, so a box
    that legitimately configures providers by environment sees no change at all.
    """
    live_key = live.get("apiKey")
    shipped_key = shipped.get("apiKey")
    if not isinstance(live_key, str) or live_key.strip() == "":
        return False
    if not _is_credential_reference(shipped_key):
        return False
    if _is_credential_reference(live_key):
        return False
    prov["apiKey"] = live_key
    return True


def _str_id(entry):
    """The entry's `id` when it is a string, else None (malformed ids are kept, not matched)."""
    if not isinstance(entry, dict):
        return None
    mid = entry.get("id")
    return mid if isinstance(mid, str) else None


def _model_ids(models):
    """The set of string ids a `models[]` array declares (empty for anything else)."""
    if not isinstance(models, list):
        return set()
    return {mid for mid in (_str_id(m) for m in models) if mid is not None}


def _label(provider, entry):
    mid = _str_id(entry)
    return "%s:%s" % (provider, mid if mid is not None else "<no-id>")


def merge(src, dst):
    """Merge shipped `src` over live `dst`.

    Returns `(merged, report)`, where `report` records what the merge did:
    `replaced` (shipped entries that overwrote a live entry of the same id),
    `added` (shipped entries with no live counterpart), `models` (labels of live-only
    models preserved) and `overrides` (labels of live-only modelOverrides keys preserved).
    """
    merged = {**dst, **src} if isinstance(dst, dict) else dict(src or {})
    report = {"replaced": 0, "added": 0, "models": [], "overrides": [], "kept_literal_keys": []}

    src_providers = src.get("providers") if isinstance(src, dict) else None
    dst_providers = dst.get("providers") if isinstance(dst, dict) else None
    if not isinstance(src_providers, dict) or not isinstance(dst_providers, dict):
        # No provider map to reconcile on one side. The top-level union above already
        # keeps every live provider when shipped declares none, and `lost_entries()`
        # re-checks the invariant regardless, so this is not a silent-drop path.
        return merged, report

    providers = {**dst_providers, **src_providers}
    for name, sp in src_providers.items():
        dp = dst_providers.get(name)
        if not isinstance(sp, dict) or not isinstance(dp, dict):
            continue
        # Shipped wins per provider KEY here — but a key shipped does not carry at all
        # (e.g. a live provider that ships only `modelOverrides`, or a `models[]`
        # array on such a provider) survives from `dp` and is reconciled below.
        prov = {**dp, **sp}
        if _keep_live_literal_key(prov, dp, sp):
            report["kept_literal_keys"].append(name)

        shipped_models = sp.get("models")
        live_models = dp.get("models")
        live_list = live_models if isinstance(live_models, list) else []
        if isinstance(shipped_models, list):
            shipped_ids = _model_ids(shipped_models)
            live_ids = _model_ids(live_models)
            live_only = [m for m in live_list if isinstance(m, dict) and _str_id(m) not in shipped_ids]
            prov["models"] = list(shipped_models) + live_only
            report["replaced"] += len(shipped_ids & live_ids)
            report["added"] += len(shipped_ids - live_ids)
        else:
            # Shipped declares no `models[]` for this provider (openrouter and the
            # qwen-token-plan family are `modelOverrides`-only in the shipped file):
            # `prov` already carries the live array, so every live entry is preserved.
            live_only = [m for m in live_list if isinstance(m, dict)]
        report["models"].extend(_label(name, m) for m in live_only)

        shipped_mo = sp.get("modelOverrides")
        live_mo = dp.get("modelOverrides")
        if isinstance(shipped_mo, dict) and isinstance(live_mo, dict):
            prov["modelOverrides"] = {**live_mo, **shipped_mo}
            report["overrides"].extend("%s:%s" % (name, k) for k in live_mo if k not in shipped_mo)
        elif isinstance(live_mo, dict):
            report["overrides"].extend("%s:%s" % (name, k) for k in live_mo)
        providers[name] = prov

    # A provider that exists only live is preserved by the union above; name what it carries.
    for name, dp in dst_providers.items():
        if name in src_providers or not isinstance(dp, dict):
            continue
        for m in (dp.get("models") if isinstance(dp.get("models"), list) else []):
            if isinstance(m, dict):
                report["models"].append(_label(name, m))
        if isinstance(dp.get("modelOverrides"), dict):
            report["overrides"].extend("%s:%s" % (name, k) for k in dp["modelOverrides"])

    merged["providers"] = providers
    return merged, report


def lost_entries(dst, merged):
    """Live entries that did NOT survive the merge — the #682 defect. Must always be empty.

    Derived independently of `merge()`: it reads only the live file and the produced
    result, so a merge that is edited into dropping something is caught here even if its
    own bookkeeping says otherwise.
    """
    lost = []
    dst_providers = dst.get("providers") if isinstance(dst, dict) else None
    if not isinstance(dst_providers, dict):
        return lost
    merged_providers = merged.get("providers") if isinstance(merged, dict) else None
    if not isinstance(merged_providers, dict):
        return ["providers:<all>"]

    for name, dp in dst_providers.items():
        if not isinstance(dp, dict) or name not in merged_providers:
            lost.append("provider:%s" % name)
            continue
        mp = merged_providers[name]
        if not isinstance(mp, dict):
            lost.append("provider:%s" % name)
            continue

        merged_models = mp.get("models") if isinstance(mp.get("models"), list) else []
        have_ids = _model_ids(merged_models)
        for m in (dp.get("models") if isinstance(dp.get("models"), list) else []):
            mid = _str_id(m)
            if mid is None:
                if m not in merged_models:
                    lost.append(_label(name, m))
            elif mid not in have_ids:
                lost.append(_label(name, m))

        if isinstance(dp.get("modelOverrides"), dict):
            have_mo = mp.get("modelOverrides") if isinstance(mp.get("modelOverrides"), dict) else {}
            for k in dp["modelOverrides"]:
                if k not in have_mo:
                    lost.append("override:%s:%s" % (name, k))
    return lost


def _unpreservable_shapes(live):
    """Live provider `models` values this merge would DROP rather than extend.

    A non-list `models` (an old id->definition MAP, a string, a number) is not something the merge can
    extend, and coercing it to `[]` both drops it and hides the drop from `lost_entries`. Named
    explicitly so the refusal says what to fix.
    """
    out = []
    if not isinstance(live, dict):
        return out
    providers = live.get("providers")
    if not isinstance(providers, dict):
        return out
    for name, dp in providers.items():
        if not isinstance(dp, dict):
            continue
        if "models" in dp and dp["models"] is not None and not isinstance(dp["models"], list):
            out.append("provider:%s: models is %s, not an array" % (name, type(dp["models"]).__name__))
    return out


def _read_json(path):
    with open(path) as fh:
        text = fh.read().strip()
    return json.loads(text) if text else {}


def main(argv):
    if len(argv) != 3:
        sys.stderr.write("usage: merge-models.py <shipped.json> <live.json>\n")
        return 2
    src_path, dst_path = argv[1], argv[2]
    src = _read_json(src_path)
    dst = _read_json(dst_path) if os.path.exists(dst_path) else {}
    # ⛔ FAIL CLOSED ON THE CLASSIFIER (#3488 review B2). If the resolver cannot be loaded, the
    # honest answer is not "classify with a second copy" — that copy is exactly what destroyed
    # live credentials — but "nothing was written; fix the tree".
    try:
        _resolver()
    except ResolverUnavailable as exc:
        sys.stderr.write("ERROR: refusing to write %s — %s\n" % (dst_path, exc))
        sys.stderr.write(
            "       The merge's reference-vs-literal test IS the resolver's (one implementation),\n"
            "       so without it a shipped reference could replace a live literal credential.\n"
            "       Nothing was written; the live file is unchanged.\n"
        )
        return 1
    merged, report = merge(src, dst)

    # ⛔ A live `models` that is not a list cannot be MERGED, only replaced — and both the merge and
    # `lost_entries` coerced it to `[]`, so the guard re-derived the invariant with the same coercion
    # the merge used and could never see the loss (#1878 review P2). Refuse the shape rather than
    # silently replace it: the docstring's contract is "every model id present live is present after",
    # and for this shape the honest answer is that the merge cannot honour it.
    unpreservable = _unpreservable_shapes(dst)
    if unpreservable:
        sys.stderr.write(
            "ERROR: refusing to write %s — the live file holds model entries this merge cannot preserve (#682):\n"
            % dst_path
        )
        for item in unpreservable:
            sys.stderr.write("  - %s\n" % item)
        sys.stderr.write(
            "       `models` is an ARRAY in pi's schema; this file has a different shape, so a merge\n"
            "       would replace it rather than extend it. Nothing was written; fix the live file.\n"
        )
        return 1

    lost = lost_entries(dst, merged)
    if lost:
        sys.stderr.write(
            "ERROR: refusing to write %s — this merge would DROP live-only entries (#682):\n" % dst_path
        )
        for item in lost:
            sys.stderr.write("  - %s\n" % item)
        sys.stderr.write("       Nothing was written; the live file is unchanged.\n")
        return 1

    # ⛔ ATOMIC, and this is the whole point of the guard above (#1878 review P0). `open(path, "w")`
    # TRUNCATES: the live file is the ONLY copy (the `.bak-bootstrap` snapshot is first-run-only), so a
    # write that dies part-way left it truncated and unparseable — after `lost_entries()` had already
    # approved the content. Two distinct losses followed, both unrecoverable: a truncated-but-nonempty
    # file makes every later setup.sh run abort inside `_read_json`, and a file truncated to ZERO makes
    # the NEXT run read `{}`, find nothing to preserve, and exit 0 having dropped the live state for
    # good. Serialise to a sibling temp, fsync, then `os.replace` — a rename is atomic within a
    # filesystem, so a reader sees the old file or the new one, never a prefix.
    payload = json.dumps(merged, indent=2)
    dst_dir = os.path.dirname(os.path.abspath(dst_path)) or "."
    tmp_path = None
    try:
        fd, tmp_path = tempfile.mkstemp(prefix=".models.json.", suffix=".tmp", dir=dst_dir)
        with os.fdopen(fd, "w") as fh:
            fh.write(payload)
            fh.flush()
            os.fsync(fh.fileno())
        # Keep the live file's permissions: mkstemp creates 0600, and a models.json that suddenly is
        # not group/world readable would break every consumer running as another user.
        try:
            shutil.copymode(dst_path, tmp_path)
        except OSError:
            pass
        os.replace(tmp_path, dst_path)
        tmp_path = None
    except OSError as exc:
        sys.stderr.write("ERROR: could not write %s (%s) — the live file is UNCHANGED.\n" % (dst_path, exc))
        return 1
    finally:
        if tmp_path:
            try:
                os.unlink(tmp_path)
            except OSError:
                pass

    print("    models.json merged (shipped wins per provider/model/override key; live-only entries preserved)")
    print(
        "    models.json: replaced %d model(s) with shipped definitions, added %d shipped-only model(s)"
        % (report["replaced"], report["added"])
    )
    models = sorted(report["models"])
    print(
        "    models.json: preserved %d live-only model(s)%s"
        % (len(models), ": " + ", ".join(models) if models else "")
    )
    overrides = sorted(report["overrides"])
    if overrides:
        print(
            "    models.json: preserved %d live-only modelOverrides key(s): %s"
            % (len(overrides), ", ".join(overrides))
        )
    kept = sorted(report["kept_literal_keys"])
    if kept:
        # LOUD by design: the operator needs to know the box is on a hand-set credential that the
        # shipped file describes only as a reference, and that env/auth.json is NOT what is feeding it.
        print(
            "    models.json: kept %d live LITERAL apiKey(s) the shipped env-reference would have "
            "replaced: %s" % (len(kept), ", ".join(kept))
        )
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
