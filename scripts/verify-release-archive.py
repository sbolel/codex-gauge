"""Independently verify the prepared release against the plan from the checked-out SHA."""

import hashlib
import json
import plistlib
import re
import shutil
import stat
import subprocess
import sys
from pathlib import Path, PurePosixPath
from tempfile import TemporaryDirectory
from zipfile import BadZipFile, ZipFile

APP = PurePosixPath("Codex Gauge.app")
EXECUTABLE = APP / "Contents/MacOS/CodexQuota"
BUNDLE_FILES = {APP / "Contents" / file for file in (
    "Info.plist", "MacOS/CodexQuota", "_CodeSignature/CodeResources",
)}
BUNDLE_DIRS = {parent for path in BUNDLE_FILES for parent in path.parents if parent.parts}
MAC_METADATA = PurePosixPath("__MACOSX")
METADATA_FILES = {MAC_METADATA / path.with_name(f"._{path.name}") for path in BUNDLE_FILES | BUNDLE_DIRS}
METADATA_DIRS = {parent for path in METADATA_FILES for parent in path.parents if parent.parts}
MAX_ZIP_SIZE = 100 * 1024 * 1024


def require(condition, message):
    if not condition:
        raise RuntimeError(message)


def digest(path):
    with path.open("rb") as stream:
        return hashlib.file_digest(stream, "sha256").hexdigest()


def inspect_app(archive, directory, version):
    with ZipFile(archive) as package:
        entries = {}
        for entry in package.infolist():
            path = PurePosixPath(entry.filename)
            is_dir = entry.is_dir()
            expected = (BUNDLE_DIRS | METADATA_DIRS) if is_dir else (BUNDLE_FILES | METADATA_FILES)
            mode = entry.external_attr >> 16
            kind = stat.S_IFMT(mode)
            limit = MAX_ZIP_SIZE if path == EXECUTABLE else 64 * 1024
            require(path in expected and path not in entries and
                    entry.orig_filename == str(path) + ("/" if is_dir else "") and
                    kind in (0, stat.S_IFDIR if is_dir else stat.S_IFREG) and entry.file_size <= limit,
                    "Unexpected entry in the macOS ZIP")
            if path in BUNDLE_DIRS:
                require(entry.create_system == 3 and stat.S_ISDIR(mode) and stat.S_IMODE(mode) == 0o755 and
                        entry.file_size == 0, f"Archived bundle directory {path} must be an empty Unix directory with mode 0755")
            if path == EXECUTABLE:
                require(entry.create_system == 3 and stat.S_ISREG(mode) and stat.S_IMODE(mode) == 0o755,
                        "Archived executable must be a regular Unix file with mode 0755")
            entries[path] = entry
        require(BUNDLE_DIRS <= entries.keys(), "Missing directories from the macOS bundle")
        require(BUNDLE_FILES <= entries.keys(), "Missing files from the macOS bundle")
        require(package.testzip() is None, "Corrupt macOS ZIP entry")

        for path in sorted(BUNDLE_DIRS, key=lambda entry: len(entry.parts)):
            target = directory / path
            target.mkdir()
            target.chmod(stat.S_IMODE(entries[path].external_attr >> 16))
        for path in BUNDLE_FILES:
            entry = entries[path]
            target = directory / path
            with package.open(entry) as source, target.open("xb") as output:
                shutil.copyfileobj(source, output)
            if path == EXECUTABLE:
                target.chmod(stat.S_IMODE(entry.external_attr >> 16))

    app = directory / APP
    executable = directory / EXECUTABLE
    with executable.open("rb") as binary:
        require(binary.read(8) == bytes.fromhex("cffaedfe0c000001"), "Expected a thin ARM64 Mach-O executable")
    with (app / "Contents/Info.plist").open("rb") as source:
        info = plistlib.load(source)
    require(info.get("CFBundleExecutable") == "CodexQuota" and
            info.get("CFBundleIdentifier") == "com.sinanbolel.codexquota" and
            info.get("CFBundleShortVersionString") == version and info.get("CFBundleVersion") == version,
            "Bundle identifier, executable or version does not match")
    arch = subprocess.check_output(["/usr/bin/lipo", "-archs", str(executable)], text=True).strip()
    require(arch == "arm64", "Expected the ARM64 test bundle")
    subprocess.run(["/usr/bin/codesign", "--verify", "--strict", str(app)], check=True)
    signature = subprocess.check_output(["/usr/bin/codesign", "-d", "--verbose=4", str(app)],
                                        stderr=subprocess.STDOUT, text=True)
    require("Signature=adhoc" in signature.splitlines(), "Expected the ad-hoc test signature")


def verify(download, expected_plan):
    plan_bytes = expected_plan.read_bytes()
    version = json.loads(plan_bytes)["version"]
    require(re.fullmatch(r"(?:0|[1-9][0-9]*)\.(?:0|[1-9][0-9]*)\.(?:0|[1-9][0-9]*)", version),
            "Invalid trusted plan version")
    archive = f"CodexGauge-{version}-macos-arm64-adhoc-test.zip"
    checksum = f"{archive}.sha256"
    files = list(download.iterdir())
    require(len(files) == 1 and files[0].suffix == ".zip" and stat.S_ISREG(files[0].lstat().st_mode) and
            files[0].stat().st_size <= MAX_ZIP_SIZE + 1024 * 1024, "Expected a bounded same-run artifact ZIP")
    with TemporaryDirectory(prefix="gauge-archive-review-") as temp, ZipFile(files[0]) as payload:
        directory = Path(temp)
        limits = {"release.json": 128 * 1024, archive: MAX_ZIP_SIZE, checksum: 512}
        names = payload.namelist()
        require(len(names) == len(limits) and set(names) == set(limits), "Unexpected release payload files")
        for entry in payload.infolist():
            require(stat.S_IFMT(entry.external_attr >> 16) in (0, stat.S_IFREG) and
                    0 < entry.file_size <= limits[entry.filename], "Invalid release payload entry")
        require(payload.read("release.json") == plan_bytes, "Prepared version or notes differ from the trusted plan")
        staged_zip = directory / archive
        with payload.open(archive) as source, staged_zip.open("xb") as output:
            shutil.copyfileobj(source, output)
        archive_digest = digest(staged_zip)
        checksum_bytes = payload.read(checksum)
        require(checksum_bytes == f"{archive_digest}  {archive}\n".encode(), "Invalid prepared ZIP checksum")
        inspect_app(staged_zip, directory, version)
        return {
            "version": version,
            "artifact-digest": digest(files[0]),
            "plan-digest": hashlib.sha256(plan_bytes).hexdigest(),
            "archive-digest": archive_digest,
            "checksum-digest": hashlib.sha256(checksum_bytes).hexdigest(),
        }


if __name__ == "__main__":
    try:
        values = verify(Path(sys.argv[1]), Path(sys.argv[2]))
        with Path(sys.argv[3]).open("a", encoding="utf-8") as output:
            for key, value in values.items():
                output.write(f"{key}={value}\n")
    except RuntimeError as error:
        sys.exit(str(error))
    except (OSError, BadZipFile, ValueError, KeyError, subprocess.CalledProcessError):
        sys.exit("Independent release archive verification failed.")
