import json
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from report_coverage import summarize
from scan_worktree import copy_worktree


class CoverageTests(unittest.TestCase):
    def test_separates_native_ui_and_core_coverage(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory).resolve()
            core = root / "Sources/QuotaCore/Core.swift"
            ui = root / "Sources/CodexQuota/Native.swift"
            for file in (core, ui):
                file.parent.mkdir(parents=True, exist_ok=True)
                file.write_text("// test fixture\n")
            fixture = {"data": [{"files": [
                {"filename": str(core), "summary": {"lines": {"count": 10, "covered": 9}}},
                {"filename": str(ui), "summary": {"lines": {"count": 10, "covered": 0}}},
            ]}]}
            result = summarize(root, fixture)
            self.assertEqual(result["business_logic"]["percent"], 90)
            self.assertEqual(result["overall"]["percent"], 45)
            self.assertNotIn(str(root), json.dumps(result))
            fixture["data"][0]["files"].pop()
            with self.assertRaisesRegex(ValueError, "Missing production source coverage"):
                summarize(root, fixture)

    def test_conflicting_duplicate_sources_fail_closed(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory).resolve()
            source = root / "Sources/QuotaCore/Core.swift"
            source.parent.mkdir(parents=True)
            source.write_text("// test fixture\n")
            fixture = {"data": [{"files": [
                {"filename": str(source), "summary": {"lines": {"count": 10, "covered": 9}}},
                {"filename": str(source), "summary": {"lines": {"count": 10, "covered": 1}}},
            ]}]}
            with self.assertRaisesRegex(ValueError, "Conflicting coverage entries"):
                summarize(root, fixture)


class WorktreeTests(unittest.TestCase):
    def test_scans_active_files_but_not_ignored_output_or_symlink_target(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory).resolve() / "repo"
            root.mkdir()
            def git(*args):
                subprocess.run(["git", *args], cwd=root, check=True, stdout=subprocess.DEVNULL)
            git("init", "-q")
            (root / "tracked.swift").write_text("tracked content")
            (root / ".gitignore").write_text(".build/\n")
            git("add", "tracked.swift", ".gitignore")
            (root / "tracked.swift").write_text("modified content")
            (root / "untracked.md").write_text("untracked content")
            (root / ".build").mkdir()
            (root / ".build" / "ignored").write_text("ignored content")
            private = root.parent / "outside"
            private.write_text("must not be copied")
            (root / "link").symlink_to(private)
            destination = root.parent / "snapshot"
            destination.mkdir()
            copy_worktree(root, destination)
            self.assertEqual((destination / "tracked.swift").read_text(), "modified content")
            self.assertEqual((destination / "untracked.md").read_text(), "untracked content")
            self.assertFalse((destination / ".build").exists())
            self.assertEqual((destination / "link").read_text(), str(private))
            self.assertFalse((destination / "link").is_symlink())


if __name__ == "__main__":
    unittest.main()
