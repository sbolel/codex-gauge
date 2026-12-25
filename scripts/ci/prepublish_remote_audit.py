#!/usr/bin/env python3
"""Read-only GitHub pre-publication audit. Run locally, never in public CI."""

import argparse
from collections import Counter
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import tempfile
import zipfile

ATTACHMENTS = re.compile(
    r"https?://(?:(?:github\.com/(?:user-attachments/|[^\s/)]+/[^\s/)]+/(?:files|assets)/))"
    r"|(?:(?:private-)?user-images\.githubusercontent\.com/)"
    r"|(?:cloud\.githubusercontent\.com/assets/)|(?:github-production-user-asset-[^./]+\.s3\.amazonaws\.com/))",
    re.IGNORECASE,
)
REPO_NAME = re.compile(r"^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$")
MAX_ARCHIVE_BYTES = 1024 * 1024 * 1024
GITLEAKS_VERSION = "8.30.1"


class AuditError(Exception):
    """The evidence was unavailable or incomplete."""


def fetch(endpoint, output=None):
    """GET only; do not emit gh errors or response bodies (potential secrets)."""
    args = ["gh", "api", "--hostname", "github.com", "--method", "GET", endpoint]
    try:
        if output is not None:
            with output.open("wb") as handle:
                subprocess.run(args, stdout=handle, stderr=subprocess.DEVNULL, check=True, timeout=300)
            return None
        result = subprocess.run(args, capture_output=True, check=True, timeout=60)
        return json.loads(result.stdout)
    except (OSError, subprocess.SubprocessError, ValueError) as error:
        raise AuditError("GitHub GET failed or returned malformed JSON") from error


def paginate(endpoint, key=None):
    """Read all pages and check object totals when GitHub publishes one."""
    page = 1
    seen = set()
    expected = None
    while True:
        join = "&" if "?" in endpoint else "?"
        response = fetch(f"{endpoint}{join}per_page=100&page={page}")
        if key is not None:
            if not isinstance(response, dict):
                raise AuditError("Unexpected GitHub inventory response")
            items = response.get(key)
            total = response.get("total_count")
            if type(total) is not int or total < 0 or (expected is not None and total != expected):
                raise AuditError("Missing or inconsistent inventory size")
            expected = total
        else:
            items = response
        if not isinstance(items, list) or len(items) > 100:
            raise AuditError("Unexpected GitHub inventory response")
        for item in items:
            if not isinstance(item, dict) or type(item.get("id")) is not int or item["id"] <= 0:
                raise AuditError("Unexpected GitHub inventory entry")
            if item["id"] in seen:
                raise AuditError("Duplicate GitHub inventory entry")
            seen.add(item["id"])
            if expected is not None and len(seen) > expected:
                raise AuditError("GitHub inventory exceeds reported size")
            yield item
        if len(items) < 100:
            if expected is not None and len(seen) != expected:
                raise AuditError("Paginated inventory is incomplete or changed during audit")
            break
        page += 1


def save_text(path, record, counts):
    """Store actual text locally (not in output); flag attachment URLs."""
    serialized = json.dumps(record, ensure_ascii=False, indent=2)
    counts["attachment_link_mentions"] += len(ATTACHMENTS.findall(serialized))
    path.write_text(serialized, encoding="utf-8")


def extract_archive(archive, target):
    """Bound decompression; avoid filenames supplied by archives entirely."""
    try:
        with zipfile.ZipFile(archive) as source:
            files = [entry for entry in source.infolist() if not entry.is_dir()]
            if sum(entry.file_size for entry in files) > MAX_ARCHIVE_BYTES:
                raise AuditError("Archive exceeds safe scan size")
            for index, entry in enumerate(files):
                mode = entry.external_attr >> 16
                if (mode & 0o170000) == 0o120000:
                    raise AuditError("Archive contains a symbolic link")
                # gitleaks sees original filenames too; use safe synthetic filenames
                # for the content itself so paths cannot escape or expose secrets.
                (target / f"{index}.filename").write_text(entry.filename, encoding="utf-8")
                with source.open(entry) as incoming, (target / f"{index}.data").open("wb") as out:
                    data_size = 0
                    while block := incoming.read(1024 * 1024):
                        data_size += len(block)
                        if data_size > entry.file_size:
                            raise AuditError("Archive member exceeds advertised size")
                        out.write(block)
            return len(files)
    except (OSError, ValueError, RuntimeError, zipfile.BadZipFile) as error:
        raise AuditError("Archive unavailable or invalid") from error


def scanner_binary():
    """Resolve mise shims before giving the scanner a private, empty home."""
    path = os.environ.get("PATH", os.defpath)
    mise = shutil.which("mise", path=path)
    if mise:
        result = subprocess.run(
            [mise, "which", "gitleaks"], cwd=Path(__file__).resolve().parents[2],
            env={"PATH": path, "HOME": str(Path.home()), "MISE_AUTO_INSTALL": "0"},
            capture_output=True, text=True, timeout=15,
        )
        if result.returncode == 0:
            binary = Path(result.stdout.strip())
            if binary.is_absolute() and binary.is_file():
                return str(binary.resolve())
    binary = shutil.which("gitleaks", path=path)
    if not binary:
        raise AuditError("Required scanner unavailable")
    return str(Path(binary).resolve())


def scan(root, report):
    """Gitleaks default rules; no allowlist; never print matched content."""
    env = {"HOME": str(report.parent), "TMPDIR": str(report.parent), "PATH": os.defpath}
    # Isolate config and ignore paths from the repository and its files.
    command = [
        "dir", "--redact=100", "--ignore-gitleaks-allow",
        "--gitleaks-ignore-path", str(report.parent), "--max-archive-depth=4",
        "--report-format=json", "--report-path", str(report), "--exit-code=17",
        str(root),
    ]
    try:
        if report.exists() or report.is_symlink():
            raise AuditError("Expected a fresh scan report path")
        scanner = scanner_binary()
        version = subprocess.run([scanner, "version"], cwd=report.parent, env=env,
                                 capture_output=True, text=True, check=True, timeout=15)
        if version.stdout.strip() != GITLEAKS_VERSION:
            raise AuditError("Incorrect scanner version")
        result = subprocess.run([scanner, *command], cwd=report.parent, env=env,
                                stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=600)
        if result.returncode not in (0, 17):
            raise AuditError("Gitleaks execution failed")
        # Pinned Gitleaks emits [] even on a clean run. Missing evidence is a failure.
        if report.is_symlink() or not report.is_file():
            raise AuditError("Gitleaks report unavailable")
        findings = json.loads(report.read_text(encoding="utf-8"))
        if (not isinstance(findings, list) or any(not isinstance(f, dict) for f in findings)
                or bool(findings) != (result.returncode == 17)):
            raise AuditError("Invalid or inconsistent scanner evidence")
        return len(findings)
    except (OSError, ValueError, subprocess.SubprocessError) as error:
        raise AuditError("Gitleaks execution or report failed") from error


def run_audit(repository, temp):
    root = temp / "evidence"
    root.mkdir()
    counts = Counter()
    gaps = Counter()
    endpoint = f"repos/{repository}"

    repo = fetch(endpoint)
    if not isinstance(repo, dict) or repo.get("full_name", "").lower() != repository.lower():
        raise AuditError("Repository access could not be established")
    save_text(root / "repository.json", {k: repo.get(k) for k in ("description", "homepage")}, counts)

    for section, path, key in [
        ("pull_requests", "/pulls?state=all", None),
        ("issues", "/issues?state=all", None),
        ("conversation_comments", "/issues/comments", None),
        ("inline_review_comments", "/pulls/comments", None),
        ("releases", "/releases", None),
    ]:
        for index, item in enumerate(paginate(endpoint + path, key)):
            # GitHub's issues endpoint also includes PRs, already inventoried.
            if section == "issues" and "pull_request" in item:
                continue
            # Preserve user-authored metadata, not account details/temporary URLs.
            fields = {k: item[k] for k in ("title", "body", "name", "tag_name", "path") if k in item}
            save_text(root / f"{section}-{index}.json", fields, counts)
            counts[section] += 1
            if section == "pull_requests":
                number = int(item["number"])
                for review_index, review in enumerate(paginate(f"{endpoint}/pulls/{number}/reviews")):
                    save_text(root / f"review-{number}-{review_index}.json",
                              {"body": review.get("body")}, counts)
                    counts["reviews"] += 1
            if section == "releases" and item.get("assets"):
                gaps["release_assets_manual_review"] += len(item["assets"])

    for run in paginate(endpoint + "/actions/runs", "workflow_runs"):
        run_id = int(run["id"])
        counts["workflow_runs"] += 1
        save_text(root / f"run-{run_id}.json",
                  {k: run.get(k) for k in ("name", "display_title")}, counts)
        attempts = run.get("run_attempt")
        if type(attempts) is not int or attempts < 1:
            gaps["workflow_attempt_metadata_unavailable"] += 1
            continue
        for attempt in range(1, attempts + 1):
            counts["run_attempts"] += 1
            target = root / f"run-{run_id}-{attempt}"
            target.mkdir()
            try:
                archive = temp / "download.zip"
                fetch(f"{endpoint}/actions/runs/{run_id}/attempts/{attempt}/logs", archive)
                counts["log_files"] += extract_archive(archive, target)
                counts["log_archives_scanned"] += 1
            except AuditError:
                # Configuration/startup failures can have no allocated jobs
                # and thus no job logs. Verify that rather than treating all
                # download errors as absence.
                try:
                    jobs = list(paginate(
                        f"{endpoint}/actions/runs/{run_id}/attempts/{attempt}/jobs", "jobs"
                    ))
                    no_logs_expected = (
                        not jobs and attempt == attempts
                        and run.get("status") == "completed"
                        and run.get("conclusion") == "startup_failure"
                    )
                except AuditError:
                    no_logs_expected = False
                if no_logs_expected:
                    counts["startup_failures_without_jobs"] += 1
                else:
                    gaps["workflow_logs_unavailable"] += 1
            finally:
                (temp / "download.zip").unlink(missing_ok=True)

    for artifact in paginate(endpoint + "/actions/artifacts", "artifacts"):
        counts["artifacts"] += 1
        artifact_id = int(artifact["id"])
        save_text(root / f"artifact-{artifact_id}.json", {"name": artifact.get("name")}, counts)
        if artifact.get("expired"):
            gaps["expired_artifacts"] += 1
            continue
        target = root / f"artifact-{artifact_id}"
        target.mkdir()
        try:
            archive = temp / "download.zip"
            fetch(f"{endpoint}/actions/artifacts/{artifact_id}/zip", archive)
            counts["artifact_files"] += extract_archive(archive, target)
            counts["artifact_archives_scanned"] += 1
            # Binary/document/image artifacts can contain information not
            # visible to textual scanners; require human review separately.
            gaps["artifact_manual_review"] += 1
        except AuditError:
            gaps["artifact_download_unavailable"] += 1
        finally:
            (temp / "download.zip").unlink(missing_ok=True)

    if counts["attachment_link_mentions"]:
        # Never visit arbitrary URLs supplied in PR/comments. Even recognized
        # GitHub links may contain private signed tokens; do not log them.
        gaps["github_attachment_links_manual_review"] = counts["attachment_link_mentions"]

    findings = scan(root, temp / "report.json")
    return counts, gaps, findings


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--repo", required=True, help="GitHub repository as owner/name")
    args = parser.parse_args()
    if not REPO_NAME.fullmatch(args.repo):
        parser.error("Expected owner/name repository identifier")
    try:
        with tempfile.TemporaryDirectory(prefix="prepublish-audit-") as directory:
            counts, gaps, findings = run_audit(args.repo, Path(directory))
            categories = (
                "pull_requests", "issues", "conversation_comments", "inline_review_comments",
                "reviews", "releases", "attachment_link_mentions", "workflow_runs", "run_attempts",
                "log_archives_scanned", "log_files", "startup_failures_without_jobs", "artifacts", "artifact_archives_scanned", "artifact_files",
            )
            print(json.dumps({
                "inventory": {key: counts[key] for key in categories},
                "gaps": dict(gaps),
                "gitleaks_findings": findings,
            }, indent=2))
            if gaps or findings:
                return 1
            return 0
    except (AuditError, OSError, ValueError, KeyError, TypeError):
        print("Remote audit incomplete: repository/API/scan access failed; do not treat as clean.")
        return 2


if __name__ == "__main__":
    raise SystemExit(main())
