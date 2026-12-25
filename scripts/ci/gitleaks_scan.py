#!/usr/bin/env python3
"""Gitleaks scans with fixed default rules, redaction, and no repository overrides."""
import argparse
from contextlib import contextmanager
import os
from pathlib import Path
import subprocess
import shutil
import tempfile


@contextmanager
def scanner_policy():
    with tempfile.TemporaryDirectory(prefix="quota-gitleaks-policy-") as directory:
        root = Path(directory)
        config = root / "config.toml"
        config.write_text("[extend]\nuseDefault = true\n")
        ignore = root / "empty.ignore"
        ignore.write_text("")
        env = dict(os.environ)
        env.pop("GITLEAKS_CONFIG", None)
        env.pop("GITLEAKS_CONFIG_TOML", None)
        flags = ["--config", str(config), "--gitleaks-ignore-path", str(ignore),
                 "--ignore-gitleaks-allow", "--redact=100", "--no-banner"]
        yield flags, env, root


def resolve_scanner(scanner: str, repo: Path) -> str:
    if scanner == "gitleaks" and shutil.which("mise"):
        result = subprocess.run(["mise", "which", "gitleaks"], cwd=repo, capture_output=True, text=True,
                                env={**os.environ, "MISE_AUTO_INSTALL": "0"})
        if result.returncode == 0 and Path(result.stdout.strip()).is_file():
            return str(Path(result.stdout.strip()).resolve())
    return shutil.which(scanner) or scanner


def scan_history(root: Path, scanner: str):
    scanner = resolve_scanner(scanner, root)
    git_dir = subprocess.check_output(["git", "rev-parse", "--absolute-git-dir"], cwd=root, text=True).strip()
    with scanner_policy() as (flags, env, scratch):
        # Gitleaks checks its target directory for .gitleaksignore regardless of
        # an explicit ignore path. Scan the real Git object database from an
        # isolated target directory, exactly as the pre-commit hook does.
        history_env = {**env, "GIT_DIR": git_dir, "GIT_WORK_TREE": str(root)}
        subprocess.run([scanner, "git", *flags, "--log-opts=--all", "."], cwd=scratch, env=history_env, check=True)
        messages = subprocess.check_output(["git", "log", "--all", "--format=commit %H%n%B"], cwd=root)
        tags = subprocess.check_output(["git", "for-each-ref", "--format=%(refname)%0a%(contents)", "refs/tags"], cwd=root)
        subprocess.run([scanner, "stdin", *flags], input=messages + b"\n" + tags, cwd=scratch, env=env, check=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--root", default=".", type=Path)
    parser.add_argument("--scanner", default="gitleaks")
    args = parser.parse_args()
    scan_history(args.root.resolve(), args.scanner)


if __name__ == "__main__":
    main()
