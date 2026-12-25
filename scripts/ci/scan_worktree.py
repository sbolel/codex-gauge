#!/usr/bin/env python3
"""Scan current repo files while excluding ignored local build artifacts.

The separate Gitleaks git scan checks the complete committed history. This scan
also includes staged and unignored working-tree changes. Never follow symlinks
outside the checkout or expose secret values in scanner output.
"""

import argparse
import os
from pathlib import Path
import shutil
import stat
import subprocess
import tempfile

from gitleaks_scan import scanner_policy, resolve_scanner


def copy_worktree(root: Path, destination: Path):
    names = subprocess.check_output(
        ["git", "ls-files", "-z", "--cached", "--others", "--exclude-standard"], cwd=root
    )
    for name in sorted(set(names.split(b"\0")) - {b""}):
        relative = Path(os.fsdecode(name))
        if relative.is_absolute() or ".." in relative.parts:
            raise ValueError("Git returned a path outside the checkout")
        source = root / relative
        target = destination / relative
        if any(p.is_symlink() for p in source.parents if p != root and root in p.parents):
            raise ValueError(f"Refusing to follow symlink parent: {relative}")
        try:
            mode = source.lstat().st_mode
        except FileNotFoundError:
            continue  # Deleted in the working tree; git-history scan still covers it.
        target.parent.mkdir(parents=True, exist_ok=True)
        if stat.S_ISLNK(mode):
            target.write_text(os.readlink(source))  # Check link text, not linked content.
        elif stat.S_ISREG(mode):
            shutil.copyfile(source, target)
        else:
            raise ValueError(f"Non-regular repository file: {relative}")


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--scanner", default="gitleaks")
    args = parser.parse_args()
    root = Path(subprocess.check_output(["git", "rev-parse", "--show-toplevel"], text=True).strip()).resolve()
    with tempfile.TemporaryDirectory(prefix="quota-secret-scan-") as temporary:
        container = Path(temporary)
        destination = container / "snapshot"
        destination.mkdir()
        copy_worktree(root, destination)
        scanner = resolve_scanner(args.scanner, root)
        # Scan the enclosing directory so a copied .gitleaksignore is merely
        # candidate data, never the target directory's scanner configuration.
        with scanner_policy() as (flags, env, scratch):
            subprocess.run([scanner, "dir", *flags, str(container)], cwd=scratch, env=env, check=True)


if __name__ == "__main__":
    main()
