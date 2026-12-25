#!/usr/bin/env python3
"""Local Git-history scan without transmitting or printing candidate secrets."""

import argparse
import collections
import json
from pathlib import Path
import re
import subprocess
import sys


def scan(root: Path, scanner: str) -> int:
    command = [
        scanner, "git", root.resolve().as_uri(), "--json", "--no-verification",
        "--no-update", "--fail", "--fail-on-scan-errors", "--no-color",
        "--no-ignore-tag", "--results=unverified,unknown,verified",
    ]
    findings = collections.Counter()
    locations = set()
    malformed = False
    # TruffleHog JSON can contain Raw/RawV2 secret fields. Never echo it, store it
    # as a report, or print raw stderr. No online verification is permitted.
    with subprocess.Popen(command, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL) as process:
        for raw in process.stdout:
            try:
                record = json.loads(raw)
                if not isinstance(record, dict) or "DetectorName" not in record:
                    malformed = True
                    continue
                detector = str(record["DetectorName"])
                if not re.fullmatch(r"[A-Za-z0-9_. -]{1,80}", detector):
                    detector = "Unknown detector"
                findings[detector] += 1
                git = record.get("SourceMetadata", {}).get("Data", {}).get("Git", {})
                commit = str(git.get("commit", ""))
                line = git.get("line")
                if re.fullmatch(r"[0-9a-f]{40}", commit):
                    locations.add((commit[:12], line if isinstance(line, int) else None))
            except (json.JSONDecodeError, UnicodeError, AttributeError, TypeError):
                malformed = True
        exit_code = process.wait()
    if findings:
        print(f"TruffleHog: {sum(findings.values())} potential secret(s), values withheld.")
        for detector, count in sorted(findings.items()):
            print(f"  {detector}: {count}")
        for commit, line in sorted(locations, key=lambda x: (x[0], x[1] or -1))[:30]:
            print(f"  Commit {commit}" + (f", line {line}" if line is not None else ""))
        print("Review candidates privately before publication; no online verification was performed.")
        return 1
    if exit_code or malformed:
        print(f"TruffleHog scan incomplete (exit {exit_code}); publication review must stop.", file=sys.stderr)
        return 1
    print("TruffleHog Git history: no potential secrets detected (offline verification).")
    return 0


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--scanner", default="trufflehog")
    parser.add_argument("--root", default=".", type=Path)
    args = parser.parse_args()
    try:
        return scan(args.root, args.scanner)
    except (OSError, ValueError):
        print("TruffleHog could not complete; install locked tools and retry.", file=sys.stderr)
        return 1


if __name__ == "__main__":
    sys.exit(main())
