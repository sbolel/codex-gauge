#!/usr/bin/env python3
"""Check new Conventional Commit messages, excluding true Git merge nodes."""
import argparse
import re
import subprocess
import sys
from pathlib import Path

TYPES = "build|chore|ci|docs|feat|fix|perf|refactor|revert|style|test"
HEADER = re.compile(rf"^(?:{TYPES})(?:\([A-Za-z0-9][A-Za-z0-9._/-]*\))?!?: \S.*$")


def git(*args):
    return subprocess.check_output(["git", *args], text=True).strip()


def subject(message):
    return next((line for line in message.splitlines() if line.strip() and not line.startswith("#")), "")


def valid(message):
    return bool(HEADER.fullmatch(subject(message)))


def check_range(base, head):
    for ref in (base, head):
        if not re.fullmatch(r"[0-9a-f]{40}", ref):
            raise ValueError("Expected complete Git commit SHAs")
    git("cat-file", "-e", head + "^{commit}")
    if base == "0" * 40:
        # A new public history starts at a root commit; validate it too.
        revision_range = head
    else:
        git("cat-file", "-e", base + "^{commit}")
        subprocess.run(["git", "merge-base", "--is-ancestor", base, head], check=True)
        revision_range = f"{base}..{head}"
    invalid = []
    for commit in git("rev-list", "--no-merges", revision_range).splitlines():
        if not valid(git("show", "-s", "--format=%B", commit)):
            invalid.append(commit)
    if invalid:
        print("Nonconforming commit(s): " + ", ".join(invalid), file=sys.stderr)
    return not invalid


def main():
    parser = argparse.ArgumentParser()
    sub = parser.add_subparsers(dest="command", required=True)
    message = sub.add_parser("message")
    message.add_argument("path", type=Path)
    message.add_argument("--allow-real-merge", action="store_true")
    refs = sub.add_parser("range")
    refs.add_argument("base")
    refs.add_argument("head")
    sub.add_parser("title")
    args = parser.parse_args()
    try:
        if args.command == "range":
            ok = check_range(args.base, args.head)
        elif args.command == "message":
            content = args.path.read_text(encoding="utf-8")
            # Only a real merge state may use Git's generated merge header.
            merging = (
                args.allow_real_merge and subject(content).startswith("Merge ")
                and subprocess.run(["git", "rev-parse", "-q", "--verify", "MERGE_HEAD"],
                                   capture_output=True).returncode == 0
            )
            ok = merging or valid(content)
        else:
            ok = valid(sys.stdin.read())
    except (ValueError, OSError, subprocess.CalledProcessError) as error:
        print(f"Could not validate commits: {error}", file=sys.stderr)
        return 1
    if not ok:
        print("Use Conventional Commits: feat(scope): description, fix: description, "
              "or feat!: breaking change", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
