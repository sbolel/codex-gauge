"""Offline tests for the repository's staged-only secret scan hook."""
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[3]


class PreCommitTests(unittest.TestCase):
    def setUp(self):
        self.temporary = tempfile.TemporaryDirectory(prefix="quota-hook-test-")
        self.addCleanup(self.temporary.cleanup)
        self.root = Path(self.temporary.name)
        self.repo = self.root / "repo"
        self.repo.mkdir()
        self.bin = self.root / "bin"
        self.bin.mkdir()
        self.environment = os.environ.copy()
        self.environment["PATH"] = str(self.bin) + os.pathsep + "/usr/bin:/bin"
        self.environment["GIT_CONFIG_NOSYSTEM"] = "1"
        self.environment["GIT_CONFIG_GLOBAL"] = os.devnull
        self.environment["HOOK_TEST_LOG"] = str(self.root / "scan-args")
        self.environment["TMPDIR"] = str(self.root)
        self.environment["GITLEAKS_CONFIG"] = "must-not-pass"
        self.environment["GITLEAKS_CONFIG_TOML"] = "must-not-pass"
        self.git("init", "-q")
        self.git("config", "user.email", "test@example.invalid")
        self.git("config", "user.name", "Offline Test")
        self.git("config", "core.hooksPath", ".githooks")
        shutil.copytree(ROOT / ".githooks", self.repo / ".githooks")
        (self.repo / "scripts/ci").mkdir(parents=True)
        shutil.copy(ROOT / "scripts/ci/check_commits.py",
                    self.repo / "scripts/ci/check_commits.py")
        shutil.copy(ROOT / ".gitignore", self.repo / ".gitignore")
        # Force the hook to exercise the PATH fallback, regardless of host setup.
        self.write_tool("mise", "#!/bin/sh\nexit 1\n")

    def git(self, *args, check=True):
        return subprocess.run(
            ["git", *args], cwd=self.repo, env=self.environment,
            capture_output=True, text=True, check=check,
        )

    def write_tool(self, name, content):
        path = self.bin / name
        path.write_text(content, encoding="utf-8")
        path.chmod(0o700)

    def stage(self, text="safe"):
        (self.repo / "document.txt").write_text(text, encoding="utf-8")
        self.git("add", "document.txt")

    def mock_scanner(self, version="8.30.1", result=0):
        self.write_tool(
            "gitleaks",
            f"""#!/bin/sh
if [ "$1" = version ]; then
    echo '{version}'
    exit 0
fi
[ "${{MISE_AUTO_INSTALL:-}}" = 0 ] || exit 90
[ -z "${{GITLEAKS_CONFIG:-}}" ] || exit 91
[ -z "${{GITLEAKS_CONFIG_TOML:-}}" ] || exit 92
[ "$PWD" != "$GIT_WORK_TREE" ] || exit 94
[ -d "$GIT_DIR" ] || exit 95
[ -f "$GIT_INDEX_FILE" ] || exit 96
printf '%s\\n' "$@" > "$HOOK_TEST_LOG"
while [ "$#" -gt 0 ]; do
    case "$1" in
        --config) shift; cp "$1" "$HOOK_TEST_LOG.config";;
        --gitleaks-ignore-path) shift; [ ! -s "$1" ] || exit 93;;
    esac
    shift
done
exit {result}
""",
        )

    def test_commit_allowed_with_pinned_scanner_and_required_flags(self):
        self.mock_scanner()
        self.stage()
        self.git("commit", "-qm", "test: safe fixture")
        arguments = (self.root / "scan-args").read_text().splitlines()
        self.assertEqual(arguments[:8], [
            "git", "--pre-commit", "--staged", "--no-banner", "--no-color",
            "--redact=100", "--ignore-gitleaks-allow", "--config",
        ])
        config = Path(arguments[8])
        ignore = Path(arguments[10])
        self.assertEqual(arguments[9], "--gitleaks-ignore-path")
        self.assertEqual(arguments[11:], ["."])
        self.assertEqual(config.parent, ignore.parent)
        self.assertNotEqual(config.parent, self.repo)
        self.assertEqual((self.root / "scan-args.config").read_text(),
                         "[extend]\nuseDefault = true\n")
        self.assertFalse(config.parent.exists())

    def test_nonconventional_message_blocked_after_passing_secret_scan(self):
        self.mock_scanner()
        self.stage()
        result = self.git("commit", "-qm", "invalid message", check=False)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("Use Conventional Commits", result.stderr)
        self.assertTrue((self.root / "scan-args").exists())

    def test_commit_blocked_when_scanner_missing(self):
        self.stage()
        result = self.git("commit", "-qm", "test: safe fixture", check=False)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("Commit blocked", result.stderr)

    def test_commit_blocked_for_wrong_scanner_version(self):
        self.mock_scanner(version="8.29.0")
        self.stage()
        result = self.git("commit", "-qm", "test: safe fixture", check=False)
        self.assertNotEqual(result.returncode, 0)
        self.assertFalse((self.root / "scan-args").exists())

    def test_commit_blocked_for_scanner_finding_or_failure(self):
        self.stage()
        for code in (1, 2):
            with self.subTest(code=code):
                self.mock_scanner(result=code)
                self.assertNotEqual(
                    self.git("commit", "-qm", "test: blocked fixture", check=False).returncode, 0,
                )
                arguments = (self.root / "scan-args").read_text().splitlines()
                self.assertFalse(Path(arguments[8]).parent.exists())

    def test_ignore_local_secrets_but_not_examples(self):
        for path in (".env", "nested/.env.local", "auth/private.pem",
                     "id_ed25519", "credentials.json", "secrets.yaml"):
            with self.subTest(path=path):
                self.assertEqual(self.git("check-ignore", path, check=False).returncode, 0)
        for path in (".env.example", "nested/.env.example", "nested/.env.sample",
                     ".env.template", "README.md"):
            with self.subTest(path=path):
                self.assertEqual(self.git("check-ignore", path, check=False).returncode, 1)


if __name__ == "__main__":
    unittest.main()
