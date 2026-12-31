"""Canonical permission and pre-dispatch red triage. Run trusted code against Git objects only."""
import argparse
import json
import os
from pathlib import Path
import re
import subprocess
import sys

import yaml


MANIFEST = "scripts/orchestrator-harness/canonical-paths.tsv"
GATE = "scripts/orchestrator-harness/red-triage.py"


def git(*args):
    return subprocess.check_output(["git", "--no-replace-objects", *args])


def policy(base):
    raw = git("cat-file", "blob", f"{base}:{MANIFEST}").decode()
    paths = {MANIFEST, GATE}
    required = {"document", "roster", "contract"}
    seen = set()
    for line in raw.splitlines():
        if not line or line.startswith("#"):
            continue
        kind, path = line.split("\t")
        if (kind not in required or path in paths or path.strip() != path
                or any(part in ("", ".", "..") for part in path.split("/"))
                or any(c in path for c in "*?[]\\")):
            raise ValueError(f"invalid canonical path entry {line!r}")
        paths.add(path)
        seen.add(kind)
    if seen != required:
        raise ValueError("incomplete canonical path manifest")
    return paths


class Frontmatter(yaml.SafeLoader):
    def construct_mapping(self, node, deep=False):
        self.flatten_mapping(node)
        if sum(key.value == "canonical" for key, _ in node.value) > 1:
            raise ValueError("duplicate canonical declaration")
        return super().construct_mapping(node, deep)


def marked(blob):
    # Only the YAML header counts. A body can include examples of the marker.
    blob = blob.removeprefix(b"\xef\xbb\xbf")
    if not blob.startswith(b"---") or blob.partition(b"\n")[0].rstrip() != b"---":
        return False
    lines = blob.split(b"\n")
    for end in range(1, len(lines)):
        if lines[end].rstrip() in (b"---", b"..."):
            header = yaml.load(b"\n".join(lines[1:end]), Loader=Frontmatter)
            if not isinstance(header, dict) or "canonical" not in header:
                return False
            if type(header["canonical"]) is not bool:
                raise ValueError("canonical must be a boolean")
            return header["canonical"]
    raise ValueError("unterminated frontmatter")


def protected_changes(paths, before, after):
    # Raw records carry both object IDs. Never follow a symlink in an untrusted tree.
    raw = git("diff", "--raw", "--no-abbrev", "--no-renames", "--no-ext-diff",
              "--ignore-submodules=none", "-z", before, after, "--")
    records = iter(raw.split(b"\0"))
    for meta in records:
        if not meta:
            break
        path = os.fsdecode(next(records))
        old_mode, new_mode, old, new, _ = meta[1:].split()
        if path in paths:
            yield path
            continue
        if new_mode.startswith(b"100") and marked(git("cat-file", "blob", new)):
            yield path
            continue
        if old_mode.startswith(b"100"):
            previous = git("cat-file", "blob", old)
            try:
                was_marked = marked(previous)
            except (ValueError, yaml.YAMLError):
                # An owner can authorize repair of an ambiguous historical header.
                was_marked = True
            if was_marked:
                yield path


def canonical_paths(base, head):
    paths = policy(base)
    fork, = git("merge-base", "--all", base, head).decode().splitlines()
    protected = set(protected_changes(paths, fork, head))
    if fork != base:
        # Git can carry the PR's edit across an upstream rename onto a canonical path.
        merged, = git("merge-tree", "--write-tree", base, head).decode().splitlines()
        protected.update(protected_changes(paths, base, merged))
    return sorted(protected)


def approved(args):
    if not args.signers or not args.signature:
        return False
    message = f"canonical-approval-v1 {args.repo} {args.pr} {args.base} {args.head}\n"
    result = subprocess.run(
        ["ssh-keygen", "-Y", "verify", "-f", args.signers, "-I", "owner",
         "-n", "canonical-paths", "-s", args.signature],
        input=message.encode(), stdout=subprocess.DEVNULL)
    return result.returncode == 0


def verdict(status, outcome, action, paths=()):
    print(json.dumps(dict(outcome=outcome, action=action, paths=paths)), flush=True)
    return status


def triage(args):
    if args.rerun_head != args.head:
        raise ValueError("rerun is for a different head")
    if args.rerun == "inconsistent":
        return verdict(3, "flake", "quarantine")
    if not args.assertion:
        raise ValueError("missing assertion kind")
    # Deletion recommendations require affirmative evidence this is not a protected test.
    incidental = args.test_kind == "incidental"
    if args.assertion != "behavior":
        return verdict(3, "change-detector", "delete-change-detector" if incidental else "preserve-test")
    paths = canonical_paths(args.base, args.head)
    if paths:
        return verdict(4, "canonical", "owner-approval", paths)
    if not args.mutant:
        raise ValueError("missing mutation result")
    if args.mutant == "survived":
        return verdict(3, "vacuous", "delete-vacuous-test" if incidental else "preserve-test")
    return verdict(0, "product-defect", "fix-product")


class Once(argparse.Action):
    def __call__(self, parser, namespace, values, option_string=None):
        if getattr(namespace, self.dest) is not None:
            parser.error(f"repeated {option_string}")
        setattr(namespace, self.dest, values)


def main():
    parser = argparse.ArgumentParser(description=__doc__, allow_abbrev=False)
    common = argparse.ArgumentParser(add_help=False)
    for field in ("repo", "pr", "base", "head"):
        common.add_argument("--" + field, required=True, action=Once)
    commands = parser.add_subparsers(dest="mode", required=True)
    gate = commands.add_parser("gate", parents=[common], allow_abbrev=False)
    gate.add_argument("--signers", action=Once)
    gate.add_argument("--signature", action=Once)
    red = commands.add_parser("triage", parents=[common], allow_abbrev=False)
    red.add_argument("--rerun-head", required=True, action=Once)
    red.add_argument("--rerun", choices=["consistent", "inconsistent"], required=True, action=Once)
    red.add_argument("--assertion", choices=["shape", "text", "line", "format", "prose", "behavior"], action=Once)
    red.add_argument("--test-kind", choices=["incidental", "product", "anchor"], action=Once)
    red.add_argument("--mutant", choices=["survived", "killed"], action=Once)
    red.add_argument("command", nargs=argparse.REMAINDER)
    args = parser.parse_args()
    if not re.fullmatch(r"[\w.-]+/[\w.-]+", args.repo) or not re.fullmatch(r"[1-9][0-9]*", args.pr):
        raise ValueError("expected owner/repo and positive PR number")
    for rev in (args.base, args.head):
        if not re.fullmatch(r"[a-f0-9]{40}(?:[a-f0-9]{24})?", rev) or git("cat-file", "-t", rev) != b"commit\n":
            raise ValueError("expected full commit IDs")
    if args.mode == "gate":
        paths = canonical_paths(args.base, args.head)
        if not paths:
            return verdict(0, "non-canonical", "allow")
        if approved(args):
            return verdict(0, "owner-approved", "allow", paths)
        return verdict(4, "canonical", "owner-approval", paths)

    if args.command and (args.command[0] != "--" or len(args.command) == 1):
        raise ValueError("expected -- followed by a trusted dispatcher")
    status = triage(args)
    if status or not args.command:
        return status
    governor = Path(__file__).with_name("spend-governor.sh")
    result = subprocess.run(["bash", governor, "decide", "--class", "remediation", "--pr", args.pr])
    if result.returncode:
        return result.returncode
    os.environ["TASK_DISPATCH_CLASS"] = "remediation"
    os.execvp(args.command[1], args.command[1:])


if __name__ == "__main__":
    try:
        sys.exit(main())
    except (OSError, ValueError, subprocess.CalledProcessError, yaml.YAMLError) as exc:
        print(f"error: {exc}", file=sys.stderr)
        sys.exit(2)
