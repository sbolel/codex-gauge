"""Conventional Commit policy regression tests using synthetic histories."""
import importlib.util
import os
from pathlib import Path
import subprocess
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[3]
SCRIPT = ROOT / "scripts/ci/check_commits.py"
SPEC = importlib.util.spec_from_file_location("check_commits", SCRIPT)
MODULE = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(MODULE)


class CommitTests(unittest.TestCase):
    def test_supported_headers(self):
        for message in ("feat: add feature", "fix(quota): handle stale value",
                        "feat(menu)!: remove setting", "docs: describe app\n\nDetails",
                        "perf: reduce overhead", "revert: roll back faulty change",
                        "chore(deps): bump package", "chore(deps-dev): bump tool",
                        "fix(deps): bump runtime"):
            with self.subTest(message=message):
                self.assertTrue(MODULE.valid(message))

    def test_invalid_headers(self):
        for message in ("", "Initial commit", "FEAT: feature", "feat: ",
                        "fix(quota):no space", "Merge branch 'main'", "wip: changes"):
            with self.subTest(message=message):
                self.assertFalse(MODULE.valid(message))

    def test_new_commit_range_does_not_reject_legacy_ancestor(self):
        with tempfile.TemporaryDirectory() as folder:
            env = {**os.environ, "GIT_CONFIG_GLOBAL": os.devnull,
                   "GIT_CONFIG_NOSYSTEM": "1"}
            def git(*args):
                return subprocess.check_output(["git", *args], cwd=folder, env=env,
                                               stderr=subprocess.DEVNULL, text=True).strip()
            def check(base, head):
                return subprocess.run(["python3", str(SCRIPT), "range", base, head],
                                      cwd=folder, env=env, capture_output=True).returncode
            git("init", "-q", "-b", "main")
            git("config", "user.email", "fixture@example.invalid")
            git("config", "user.name", "Fixture")
            git("commit", "--allow-empty", "-qm", "Legacy commit")
            base = git("rev-parse", "HEAD")
            git("commit", "--allow-empty", "-qm", "feat: new feature")
            good = git("rev-parse", "HEAD")
            self.assertEqual(check(base, good), 0)
            git("commit", "--allow-empty", "-qm", "bad message")
            bad = git("rev-parse", "HEAD")
            self.assertNotEqual(check(base, bad), 0)
            self.assertNotEqual(check("0" * 40, bad), 0)

    def test_first_push_checks_every_commit_including_root(self):
        with tempfile.TemporaryDirectory() as folder:
            env = {**os.environ, "GIT_CONFIG_GLOBAL": os.devnull,
                   "GIT_CONFIG_NOSYSTEM": "1"}
            def git(*args):
                return subprocess.check_output(["git", *args], cwd=folder, env=env,
                                               stderr=subprocess.DEVNULL, text=True).strip()
            def check(head):
                return subprocess.run(["python3", str(SCRIPT), "range", "0" * 40, head],
                                      cwd=folder, env=env, capture_output=True).returncode
            git("init", "-q", "-b", "main")
            git("config", "user.email", "fixture@example.invalid")
            git("config", "user.name", "Fixture")
            git("commit", "--allow-empty", "-qm", "feat: initial source release")
            root = git("rev-parse", "HEAD")
            self.assertEqual(check(root), 0)
            git("commit", "--allow-empty", "-qm", "fix: follow up")
            self.assertEqual(check(git("rev-parse", "HEAD")), 0)
            git("commit", "--allow-empty", "-qm", "bad message")
            self.assertNotEqual(check(git("rev-parse", "HEAD")), 0)

    def test_local_hook_rejects_bad_message(self):
        with tempfile.TemporaryDirectory() as folder:
            path = Path(folder) / "message"
            path.write_text("bad message\n", encoding="utf8")
            result = subprocess.run([str(ROOT / ".githooks/commit-msg"), str(path)],
                                    cwd=ROOT, capture_output=True)
            self.assertNotEqual(result.returncode, 0)
            path.write_text("fix: correct issue\n", encoding="utf8")
            result = subprocess.run([str(ROOT / ".githooks/commit-msg"), str(path)],
                                    cwd=ROOT, capture_output=True)
            self.assertEqual(result.returncode, 0)


if __name__ == "__main__":
    unittest.main()
