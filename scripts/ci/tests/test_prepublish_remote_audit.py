"""Offline tests for remote audit's coverage and safe evidence materialization."""

from collections import Counter
import importlib.util
import os
from pathlib import Path
import subprocess
import tempfile
import unittest
from unittest.mock import patch
import zipfile

SPEC = importlib.util.spec_from_file_location(
    "prepublish_remote_audit", Path(__file__).resolve().parents[1] / "prepublish_remote_audit.py",
)
AUDIT = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(AUDIT)


class AuditTests(unittest.TestCase):
    def test_attachment_mentions_not_external_urls(self):
        with tempfile.TemporaryDirectory() as directory:
            counts = Counter()
            AUDIT.save_text(Path(directory) / "text.json", {
                "body": (
                    "https://github.com/user-attachments/assets/abc "
                    "https://github.com/owner/repo/files/123/file.txt "
                    "https://github.com/owner/repo/assets/123/def "
                    "https://private-user-images.githubusercontent.com/123/ghi "
                    "https://example.com/opaque-link"
                ),
            }, counts)
            self.assertEqual(counts["attachment_link_mentions"], 4)

    @staticmethod
    def jobs(first_id, last_id):
        """Create jobs with unique IDs, including both endpoints."""
        return [{"id": job_id} for job_id in range(first_id, last_id + 1)]

    @staticmethod
    def job_page(jobs, total_count):
        return {"jobs": jobs, "total_count": total_count}

    @staticmethod
    def paginate_jobs(*pages):
        with patch.object(AUDIT, "fetch", side_effect=pages):
            return list(AUDIT.paginate("fixture", "jobs"))

    def test_pagination_rejects_incomplete_total(self):
        with self.assertRaises(AUDIT.AuditError):
            self.paginate_jobs(self.job_page(self.jobs(1, 1), total_count=2))

    def test_inventory_rejects_missing_or_invalid_totals(self):
        invalid_totals = {
            "null": None,
            "negative": -1,
            "boolean": False,
            "string": "0",
        }
        for name, total_count in invalid_totals.items():
            with self.subTest(case=name), self.assertRaises(AUDIT.AuditError):
                self.paginate_jobs(self.job_page([], total_count))

        with self.assertRaises(AUDIT.AuditError):
            self.paginate_jobs({"jobs": []})

    def test_inventory_rejects_missing_or_invalid_job_ids(self):
        invalid_jobs = {"missing ID": {}, "boolean ID": {"id": True}}
        for name, job in invalid_jobs.items():
            with self.subTest(case=name), self.assertRaises(AUDIT.AuditError):
                self.paginate_jobs(self.job_page([job], total_count=1))

    def test_inventory_rejects_duplicate_job_ids_across_pages(self):
        first_page = self.job_page(self.jobs(1, 100), total_count=101)
        duplicate_page = self.job_page(self.jobs(1, 1), total_count=101)
        with self.assertRaises(AUDIT.AuditError):
            self.paginate_jobs(first_page, duplicate_page)

    def test_inventory_rejects_changing_totals_across_pages(self):
        first_page = self.job_page(self.jobs(1, 100), total_count=101)
        changed_total_page = self.job_page([], total_count=100)
        with self.assertRaises(AUDIT.AuditError):
            self.paginate_jobs(first_page, changed_total_page)

    def test_inventory_accepts_complete_unique_pages(self):
        first_page = self.job_page(self.jobs(1, 100), total_count=101)
        last_page = self.job_page(self.jobs(101, 101), total_count=101)
        self.assertEqual(len(self.paginate_jobs(first_page, last_page)), 101)

    def simulate_scan(self, exit_code, report_contents, *, version=AUDIT.GITLEAKS_VERSION):
        """Fake the scanner while checking that it receives no inherited secrets."""
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            report = root / "report.json"

            def fake_scanner(command, **kwargs):
                scanner_environment = kwargs["env"]
                self.assertEqual(set(scanner_environment), {"HOME", "PATH", "TMPDIR"})
                self.assertEqual(scanner_environment["HOME"], directory)

                if command[1] == "version":
                    return subprocess.CompletedProcess(command, 0, stdout=version)
                if report_contents is not None:
                    report.write_text(report_contents)
                return subprocess.CompletedProcess(command, exit_code)

            inherited_secrets = {
                "GH_TOKEN": "sentinel",
                "GITHUB_TOKEN": "sentinel",
                "UNRELATED": "sentinel",
            }
            with (
                patch.dict(os.environ, inherited_secrets),
                patch.object(AUDIT, "scanner_binary", return_value="fixture"),
                patch.object(AUDIT.subprocess, "run", side_effect=fake_scanner),
            ):
                return AUDIT.scan(root, report)

    def test_scanner_accepts_clean_report_without_inherited_secrets(self):
        self.assertEqual(self.simulate_scan(exit_code=0, report_contents="[]"), 0)

    def test_scanner_counts_valid_findings_without_inherited_secrets(self):
        self.assertEqual(
            self.simulate_scan(exit_code=17, report_contents='[{"RuleID":"fixture"}]'),
            1,
        )

    def test_scanner_rejects_missing_or_inconsistent_evidence(self):
        invalid_reports = {
            "success without report": (0, None),
            "success with empty file": (0, ""),
            "success with null": (0, "null"),
            "success with object instead of list": (0, "{}"),
            "success with invalid finding": (0, "[{}]"),
            "findings exit without report": (17, None),
            "findings exit with empty list": (17, "[]"),
            "findings exit with invalid finding": (17, "[1]"),
            "unexpected exit with clean report": (1, "[]"),
        }
        for name, (exit_code, report_contents) in invalid_reports.items():
            with self.subTest(case=name), self.assertRaises(AUDIT.AuditError):
                self.simulate_scan(exit_code, report_contents)

    def test_scanner_rejects_wrong_version(self):
        with self.assertRaises(AUDIT.AuditError):
            self.simulate_scan(exit_code=0, report_contents="[]", version="0.0.0")

    def test_scanner_rejects_preexisting_report(self):
        with tempfile.TemporaryDirectory() as directory:
            report = Path(directory) / "report.json"
            report.write_text("[]")
            with self.assertRaises(AUDIT.AuditError):
                AUDIT.scan(report.parent, report)

    def test_archive_names_cannot_escape(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            archive = root / "test.zip"
            destination = root / "target"
            destination.mkdir()
            with zipfile.ZipFile(archive, "w") as output:
                output.writestr("../escape.log", "sample log")
            self.assertEqual(AUDIT.extract_archive(archive, destination), 1)
            self.assertFalse((root / "escape.log").exists())
            self.assertEqual((destination / "0.data").read_text(), "sample log")

    def test_archive_symlinks_rejected(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            archive = root / "test.zip"
            entry = zipfile.ZipInfo("link")
            entry.create_system = 3
            entry.external_attr = 0o120777 << 16
            with zipfile.ZipFile(archive, "w") as output:
                output.writestr(entry, "/path/outside")
            with self.assertRaises(AUDIT.AuditError):
                AUDIT.extract_archive(archive, root)

    def test_startup_failure_no_jobs_is_not_a_gap(self):
        self.check_missing_logs(conclusion="startup_failure", job_count=0, expected=True)

    def test_normal_failure_no_jobs_is_a_gap(self):
        self.check_missing_logs(conclusion="failure", job_count=0, expected=False)

    def test_startup_failure_with_jobs_is_a_gap(self):
        self.check_missing_logs(conclusion="startup_failure", job_count=1, expected=False)

    def check_missing_logs(self, conclusion, job_count, expected):
        def response(endpoint, output=None):
            if endpoint == "repos/test/repo":
                return {"full_name": "test/repo"}
            if output is not None:
                raise AUDIT.AuditError("expected no archive")
            if "/actions/runs?" in endpoint:
                return {"total_count": 1, "workflow_runs": [{
                    "id": 1, "run_attempt": 1, "status": "completed",
                    "conclusion": conclusion,
                }]}
            if "/jobs?" in endpoint:
                return self.job_page(self.jobs(1, job_count), total_count=job_count)
            if "/actions/artifacts?" in endpoint:
                return {"total_count": 0, "artifacts": []}
            return []

        with tempfile.TemporaryDirectory() as directory, patch.object(
            AUDIT, "fetch", side_effect=response,
        ), patch.object(AUDIT, "scan", return_value=0):
            counts, gaps, findings = AUDIT.run_audit("test/repo", Path(directory))
            self.assertEqual(findings, 0)
            self.assertEqual(counts["startup_failures_without_jobs"], int(expected))
            self.assertEqual(gaps["workflow_logs_unavailable"], int(not expected))


if __name__ == "__main__":
    unittest.main()
