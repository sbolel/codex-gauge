#!/usr/bin/env python3
"""Summarize SwiftPM's LLVM line coverage without publishing absolute paths."""

import argparse
import json
from pathlib import Path


def summarize(root: Path, report: dict) -> dict:
    expected = {p.relative_to(root).as_posix() for p in (root / "Sources").rglob("*.swift")}
    files = {}
    for group in report["data"]:
        for entry in group["files"]:
            path = Path(entry["filename"]).resolve()
            try:
                name = path.relative_to(root).as_posix()
            except ValueError:
                continue
            if name not in expected:
                continue
            lines = entry["summary"]["lines"]
            count, covered = lines["count"], lines["covered"]
            if not isinstance(count, int) or not isinstance(covered, int) or not 0 <= covered <= count:
                raise ValueError(f"Invalid line coverage: {name}")
            record = {"lines": count, "covered": covered}
            if name in files and files[name] != record:
                raise ValueError(f"Conflicting coverage entries: {name}")
            files[name] = record
    missing = expected - files.keys()
    if missing or not files:
        raise ValueError(f"Missing production source coverage: {', '.join(sorted(missing))}")

    def aggregate(names):
        count = sum(files[name]["lines"] for name in names)
        covered = sum(files[name]["covered"] for name in names)
        if count == 0:
            raise ValueError("No instrumented lines in coverage scope")
        return {"lines": count, "covered": covered, "percent": 100 * covered / count}

    # Native view rendering and application startup need a separate UI test
    # harness. Report them honestly, but gate the core and state-management code.
    business_logic = [n for n in files if n.startswith("Sources/QuotaCore/") or n == "Sources/CodexQuota/QuotaStore.swift"]
    return {"overall": aggregate(files), "business_logic": aggregate(business_logic), "files": files}


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--root", required=True, type=Path)
    parser.add_argument("--report", required=True, type=Path)
    parser.add_argument("--minimum", required=True, type=float)
    args = parser.parse_args()
    if not 0 <= args.minimum <= 100:
        parser.error("minimum must be between 0 and 100")
    root = args.root.resolve()
    try:
        result = summarize(root, json.loads(args.report.read_text()))
    except (OSError, ValueError, KeyError, TypeError) as error:
        parser.exit(1, f"Coverage report invalid or unavailable: {error}\n")
    result["minimum_business_logic_percent"] = args.minimum
    destination = root / ".build/coverage/source-coverage.json"
    destination.parent.mkdir(parents=True, exist_ok=True)
    destination.write_text(json.dumps(result, indent=2) + "\n")
    for name, value in sorted(result["files"].items()):
        percent = 100 * value["covered"] / value["lines"] if value["lines"] else 0
        print(f"{percent:6.2f}%  {name}")
    overall = result["overall"]["percent"]
    logic = result["business_logic"]["percent"]
    print(f"Overall production: {overall:.2f}%")
    print(f"Core + state management: {logic:.2f}% (minimum {args.minimum:.2f}%)")
    if logic < args.minimum:
        parser.exit(1, "Business-logic line coverage below threshold.\n")


if __name__ == "__main__":
    main()
