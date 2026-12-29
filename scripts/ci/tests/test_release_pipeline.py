"""Exercise the publisher embedded in the workflow with only synthetic inputs."""

import hashlib
import json
import plistlib
import runpy
import shutil
import stat
import tempfile
import textwrap
import unittest
from pathlib import Path
from unittest.mock import patch
from urllib.parse import parse_qs, urlsplit
from zipfile import BadZipFile, ZipFile, ZipInfo

WORKFLOW = Path(__file__).resolve().parents[3] / ".github/workflows/release-pipeline.yml"
CODE = textwrap.dedent(WORKFLOW.read_text().split("<<'PY'\n", 1)[1].split("\n          PY\n", 1)[0])
PUBLISHER = {"__name__": "test_publisher"}
exec(compile(CODE, str(WORKFLOW), "exec"), PUBLISHER)
REVIEW = runpy.run_path(str(WORKFLOW.parents[2] / "scripts/verify-release-archive.py"))

API = "/repos/fixture/gauge"
COMMIT = "a" * 40
TAG = "v1.0.0"
FILE = "CodexGauge-1.0.0-macos-arm64-adhoc-test.zip"
NOTES = "Reviewed test-only notes."
EXECUTABLE = "Codex Gauge.app/Contents/MacOS/CodexQuota"
INFO_PLIST = "Codex Gauge.app/Contents/Info.plist"
CODE_RESOURCES = "Codex Gauge.app/Contents/_CodeSignature/CodeResources"
DIRECTORIES = ("Codex Gauge.app/", "Codex Gauge.app/Contents/",
               "Codex Gauge.app/Contents/MacOS/", "Codex Gauge.app/Contents/_CodeSignature/")
REQUIRED_MODES = {
    EXECUTABLE: stat.S_IFREG | 0o755, INFO_PLIST: stat.S_IFREG | 0o644,
    CODE_RESOURCES: stat.S_IFREG | 0o644,
} | dict.fromkeys(DIRECTORIES, stat.S_IFDIR | 0o755)


def write_archive_entry(bundle, name, content, mode, kind, system=3):
    entry = ZipInfo(name)
    entry.create_system = system
    entry.external_attr = (kind | mode) << 16
    bundle.writestr(entry, content)


def write_bundle(bundle, binary, version="1.0.0", overrides=None):
    details = {
        EXECUTABLE: binary,
        INFO_PLIST: plistlib.dumps({
            "CFBundleExecutable": "CodexQuota", "CFBundleIdentifier": "com.sinanbolel.codexquota",
            "CFBundleShortVersionString": version, "CFBundleVersion": version,
        }),
        CODE_RESOURCES: b"fixture",
    }
    for path, mode in REQUIRED_MODES.items():
        override = (overrides or {}).get(path, {})
        if override is None:
            continue
        fields = {"name": path, "content": details.get(path, b""),
                  "mode": stat.S_IMODE(mode), "kind": stat.S_IFMT(mode)}
        write_archive_entry(bundle, **(fields | override))


class FakeGitHub:
    def __init__(self):
        self.main = COMMIT
        self.tag = None
        self.release = None
        self.assets = {}
        self.writes = []
        self.immutable_enabled = True

    def request(self, url, _token, *, method="GET", payload=None, asset=None):
        path = urlsplit(url).path.removeprefix(API)
        if path == "/immutable-releases":
            assert _token == "synthetic-config-reader" and method == "GET"
            return {"enabled": self.immutable_enabled}
        if method != "GET":
            assert _token == "synthetic-release-writer"
            self.writes.append((method, path))
        if (method, path) == ("GET", "/git/ref/heads/main"):
            return {"object": {"type": "commit", "sha": self.main}}
        if (method, path) == ("GET", f"/git/matching-refs/tags/{TAG}"):
            return [] if self.tag is None else [{"ref": f"refs/tags/{TAG}",
                                                "object": {"type": "commit", "sha": self.tag}}]
        if (method, path) == ("POST", "/git/refs"):
            self.tag = payload["sha"]
            return {}
        if (method, path) == ("GET", "/releases"):
            return [] if self.release is None else [self.release.copy()]
        if (method, path) == ("POST", "/releases"):
            self.release = {**payload, "id": 1, "immutable": False}
            return self.release.copy()
        if (method, path) == ("GET", "/releases/1/assets"):
            return list(self.assets.values())
        if (method, path) == ("POST", "/releases/1/assets"):
            name = parse_qs(urlsplit(url).query)["name"][0]
            assert name not in self.assets
            self.assets[name] = {"name": name, "state": "uploaded", "size": asset.stat().st_size,
                                 "digest": f"sha256:{PUBLISHER['sha256'](asset)}"}
            return self.assets[name]
        if (method, path) == ("GET", "/releases/1"):
            return self.release.copy()
        if (method, path) == ("PATCH", "/releases/1"):
            assert payload == {"draft": False}
            assert self.tag == COMMIT and self.assets.keys() == {FILE, f"{FILE}.sha256"}
            self.release.update(draft=False, immutable=True)
            return self.release.copy()
        raise AssertionError((method, path))


class ReleasePipelineTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name)
        self.files = {name: self.root / name for name in (FILE, f"{FILE}.sha256")}
        with ZipFile(self.files[FILE], "w") as bundle:
            write_bundle(bundle, b"synthetic binary")
        digest = hashlib.sha256(self.files[FILE].read_bytes()).hexdigest()
        self.files[f"{FILE}.sha256"].write_text(f"{digest}  {FILE}\n")
        self.github = FakeGitHub()
        stub = patch.dict(PUBLISHER, request=self.github.request)
        stub.start()
        self.addCleanup(stub.stop)

    def publish(self):
        PUBLISHER["publish"](API, COMMIT, TAG, NOTES, self.files, "synthetic-release-writer",
                             "synthetic-config-reader")

    def test_publish_verified_assets_then_noop_on_exact_retry(self):
        self.publish()
        self.assertEqual(self.github.writes, [
            ("POST", "/git/refs"), ("POST", "/releases"),
            ("POST", "/releases/1/assets"), ("POST", "/releases/1/assets"), ("PATCH", "/releases/1"),
        ])
        self.assertTrue(self.github.release["immutable"])
        self.github.writes.clear()
        self.publish()
        self.assertEqual(self.github.writes, [])

    def test_resume_partial_draft_without_replacing_existing_asset(self):
        request = self.github.request

        def stop_after_first_asset(url, token, **options):
            if options.get("asset") == self.files[f"{FILE}.sha256"]:
                raise RuntimeError("synthetic interruption")
            return request(url, token, **options)

        with patch.dict(PUBLISHER, request=stop_after_first_asset):
            with self.assertRaisesRegex(RuntimeError, "interruption"):
                self.publish()
        self.assertTrue(self.github.release["draft"])
        self.github.writes.clear()
        self.publish()
        self.assertEqual(self.github.writes, [("POST", "/releases/1/assets"), ("PATCH", "/releases/1")])

    def test_conflicting_tag_and_stale_main_fail_before_mutation(self):
        self.github.tag = "b" * 40
        with self.assertRaisesRegex(RuntimeError, "tag points elsewhere"):
            self.publish()
        self.github.tag = None
        self.github.main = "c" * 40
        with self.assertRaisesRegex(RuntimeError, "no longer main"):
            self.publish()
        self.assertEqual(self.github.writes, [])

    def test_conflicting_assets_fail_without_replacing_or_publishing(self):
        self.github.tag = COMMIT
        self.github.release = {"id": 1, "tag_name": TAG, "name": f"Codex Gauge {TAG}", "body": NOTES,
                               "draft": True, "immutable": False, "prerelease": False}
        self.github.assets[FILE] = {"name": FILE, "state": "uploaded", "size": 1, "digest": "unmatched"}
        with self.assertRaisesRegex(RuntimeError, "asset differs"):
            self.publish()
        self.assertEqual(self.github.writes, [])

    def test_live_setting_must_be_enabled_before_any_mutation(self):
        for invalid in (False, "true", None):
            with self.subTest(invalid=invalid):
                self.github.immutable_enabled = invalid
                with self.assertRaisesRegex(RuntimeError, "immutable releases are disabled"):
                    self.publish()
        self.assertEqual(self.github.writes, [])

        def denied(*_args, **_kwargs):
            raise RuntimeError("GitHub API GET failed (403)")

        with patch.dict(PUBLISHER, request=denied):
            with self.assertRaisesRegex(RuntimeError, "403"):
                self.publish()
        self.assertEqual(self.github.writes, [])

    def test_final_reads_reject_main_asset_or_configuration_drift(self):
        cases = {
            "no longer main": lambda api: setattr(api, "main", "c" * 40),
            "asset differs": lambda api: api.assets[FILE].update(digest="replaced"),
            "immutable releases are disabled": lambda api: setattr(api, "immutable_enabled", False),
            "tag points elsewhere": lambda api: setattr(api, "tag", "b" * 40),
        }
        for error, drift in cases.items():
            with self.subTest(error=error):
                self.github = FakeGitHub()
                request = self.github.request

                def drift_after_draft_read(url, token, **options):
                    result = request(url, token, **options)
                    if url.endswith("/releases/1") and options.get("method", "GET") == "GET":
                        drift(self.github)
                    return result

                with patch.dict(PUBLISHER, request=drift_after_draft_read):
                    with self.assertRaisesRegex(RuntimeError, error):
                        self.publish()
                self.assertTrue(self.github.release["draft"])
                self.assertNotIn(("PATCH", "/releases/1"), self.github.writes)

    def test_payload_verifies_digest_names_and_revision(self):
        download, stage = self.root / "download", self.root / "stage"
        download.mkdir()
        stage.mkdir()
        outer = download / "artifact.zip"
        plan = json.dumps({"commit": COMMIT, "version": "1.0.0", "notes": NOTES})
        with ZipFile(outer, "w") as artifact:
            artifact.writestr("release.json", plan)
            for name, path in self.files.items():
                artifact.write(path, name)
        verify = PUBLISHER["validate_payload"]
        digest = PUBLISHER["sha256"](outer)
        expected = {"plan": hashlib.sha256(plan.encode()).hexdigest(),
                    "archive": PUBLISHER["sha256"](self.files[FILE]),
                    "checksum": PUBLISHER["sha256"](self.files[f"{FILE}.sha256"])}
        with self.assertRaisesRegex(RuntimeError, "digest mismatch"):
            verify(download, "0" * 64, stage, "1.0.0", COMMIT, expected)
        other_stage = self.root / "mismatched-proof"
        other_stage.mkdir()
        with self.assertRaisesRegex(RuntimeError, "does not match independent verification"):
            verify(download, digest, other_stage, "1.0.0", COMMIT, expected | {"plan": "0" * 64})
        notes, assets = verify(download, digest, stage, "1.0.0", COMMIT, expected)
        self.assertEqual(notes, NOTES)
        self.assertEqual(assets.keys(), self.files.keys())
        with ZipFile(outer, "a") as artifact:
            artifact.writestr("../outside", b"unexpected")
        with self.assertRaisesRegex(RuntimeError, "Unexpected artifact entries"):
            verify(download, PUBLISHER["sha256"](outer), stage, "1.0.0", COMMIT, expected)
        self.assertFalse((self.root / "outside").exists())

    def test_workflow_requires_only_successful_same_run_jobs(self):
        names = sorted(PUBLISHER["REQUIRED_JOBS"])
        jobs = [{"name": f"ci / {name}", "status": "completed", "conclusion": "success"} for name in names]
        run = {"head_sha": COMMIT, "head_branch": "main", "event": "push",
               "path": ".github/workflows/release-pipeline.yml"}

        def request(path, _token):
            return run if path.endswith("/42") else {"jobs": jobs}

        with patch.dict(PUBLISHER, request=request):
            PUBLISHER["validate_run"](API, COMMIT, "42", "synthetic-placeholder")
            jobs[0]["conclusion"] = "skipped"
            with self.assertRaisesRegex(RuntimeError, "Missing or failed same-run job"):
                PUBLISHER["validate_run"](API, COMMIT, "42", "synthetic-placeholder")
            run["event"] = "pull_request"
            with self.assertRaisesRegex(RuntimeError, "Unexpected release workflow run"):
                PUBLISHER["validate_run"](API, COMMIT, "42", "synthetic-placeholder")


class IndependentArchiveTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name)
        self.download = self.root / "download"
        self.download.mkdir()
        self.contents = {"commit": COMMIT, "version": "1.0.0", "notes": NOTES}
        self.plan = self.root / "release.json"
        self.plan.write_text(json.dumps(self.contents))

    def payload(self, binary=None, plan=None, name=FILE, bundle_version="1.0.0",
                overrides=None, extra=None):
        inner = self.root / "bundle.zip"
        if binary is None:
            inner.write_bytes(b"arbitrary non-ZIP bytes")
        else:
            with ZipFile(inner, "w") as bundle:
                write_bundle(bundle, binary, bundle_version, overrides)
                if extra:
                    write_archive_entry(bundle, **extra)
        checksum = f"{hashlib.sha256(inner.read_bytes()).hexdigest()}  {name}\n"
        with ZipFile(self.download / "artifact.zip", "w") as outer:
            outer.writestr("release.json", json.dumps(plan or self.contents))
            outer.write(inner, name)
            outer.writestr(f"{name}.sha256", checksum)

    def validate_publisher_payload(self):
        outer = self.download / "artifact.zip"
        with ZipFile(outer) as artifact:
            expected = {name: hashlib.sha256(artifact.read(member)).hexdigest() for name, member in (
                ("plan", "release.json"), ("archive", FILE), ("checksum", f"{FILE}.sha256"),
            )}
        with tempfile.TemporaryDirectory(dir=self.root) as directory:
            return PUBLISHER["validate_payload"](self.download, PUBLISHER["sha256"](outer), Path(directory),
                                                 "1.0.0", COMMIT, expected)[0]

    def test_rejects_unsafe_modes_on_each_required_entry_with_recomputed_digests(self):
        unsafe = {0o000, 0o200, 0o444, 0o600, 0o644, 0o666, 0o755, 0o777, 0o1755, 0o2644, 0o4755}
        for path, expected in REQUIRED_MODES.items():
            for mode in sorted(unsafe - {stat.S_IMODE(expected)}):
                with self.subTest(path=path, mode=oct(mode)):
                    self.payload(binary=bytes.fromhex("cffaedfe0c000001"), overrides={path: {"mode": mode}})
                    with patch("shutil.copyfileobj", wraps=shutil.copyfileobj) as copy:
                        with self.assertRaisesRegex(RuntimeError, "must have Unix type and mode"):
                            REVIEW["verify"](self.download, self.plan)
                    # Only the outer ZIP's inner archive was copied, never an app member.
                    self.assertEqual(copy.call_count, 1)
                    with self.assertRaisesRegex(RuntimeError, "must have Unix type and mode"):
                        self.validate_publisher_payload()

    def test_rejects_missing_or_malformed_records_for_each_required_entry(self):
        for path, expected in REQUIRED_MODES.items():
            other_kind = stat.S_IFREG if stat.S_ISDIR(expected) else stat.S_IFDIR
            cases = (None, {"system": 0}, {"kind": 0}, {"kind": stat.S_IFLNK},
                     {"kind": other_kind}, {"name": "./" + path})
            if path.endswith("/"):
                cases += ({"name": path.rstrip("/")}, {"content": b"unexpected"})
            for override in cases:
                with self.subTest(path=path, override=override):
                    self.payload(binary=bytes.fromhex("cffaedfe0c000001"), overrides={path: override})
                    with self.assertRaises(RuntimeError):
                        REVIEW["verify"](self.download, self.plan)
                    with self.assertRaises(RuntimeError):
                        self.validate_publisher_payload()

    def test_rejects_unexpected_paths_and_unsafe_sidecars(self):
        for path, mode in (("Codex Gauge.app/Contents/extra", 0o644),
                           ("__MACOSX/Codex Gauge.app/Contents/._Info.plist", 0o200)):
            with self.subTest(path=path, mode=oct(mode)):
                self.payload(binary=bytes.fromhex("cffaedfe0c000001"),
                             extra={"name": path, "mode": mode, "kind": stat.S_IFREG, "content": b"fixture"})
                with self.assertRaises(RuntimeError):
                    REVIEW["verify"](self.download, self.plan)
                with self.assertRaises(RuntimeError):
                    self.validate_publisher_payload()

    def test_accepts_and_preserves_all_original_bundle_modes_in_both_paths(self):
        self.payload(binary=bytes.fromhex("cffaedfe0c000001"))

        def inspect(command, **_options):
            if command[0] == "/usr/bin/lipo":
                archive_root = Path(command[-1]).parents[3]
                for path, mode in REQUIRED_MODES.items():
                    self.assertEqual((archive_root / path).stat().st_mode, mode)
                return "arm64"
            return "Signature=adhoc"

        with (patch("subprocess.check_output", side_effect=inspect) as inspect_file,
              patch("subprocess.run") as verify_signature):
            proof = REVIEW["verify"](self.download, self.plan)
        self.assertEqual(proof["version"], "1.0.0")
        self.assertEqual(inspect_file.call_count, 2)
        verify_signature.assert_called_once()
        self.assertEqual(self.validate_publisher_payload(), NOTES)
        self.assertEqual(REVIEW["ARCHIVE_MODES"], PUBLISHER["ARCHIVE_MODES"])

    def test_publisher_rejects_non_zip_even_with_recomputed_digests(self):
        self.payload()
        with self.assertRaises(BadZipFile):
            self.validate_publisher_payload()

    def test_rejects_independently_plausible_notes_and_version_substitution(self):
        for altered in ({"notes": "Substituted notes."}, {"version": "9.9.9"}):
            with self.subTest(altered=altered):
                self.payload(plan=self.contents | altered)
                with self.assertRaisesRegex(RuntimeError, "differ from the trusted plan"):
                    REVIEW["verify"](self.download, self.plan)

    def test_rejects_wrong_name_non_zip_and_disguised_x86(self):
        self.payload(name=FILE.replace("arm64", "x86_64"))
        with self.assertRaisesRegex(RuntimeError, "Unexpected release payload files"):
            REVIEW["verify"](self.download, self.plan)
        self.payload()
        with self.assertRaises(BadZipFile):
            REVIEW["verify"](self.download, self.plan)
        self.payload(binary=bytes.fromhex("cffaedfe07000001"))
        with self.assertRaisesRegex(RuntimeError, "thin ARM64"):
            REVIEW["verify"](self.download, self.plan)

    def test_rejects_wrong_version_in_an_arm64_bundle(self):
        self.payload(binary=bytes.fromhex("cffaedfe0c000001"), bundle_version="9.9.9")
        with self.assertRaisesRegex(RuntimeError, "version does not match"):
            REVIEW["verify"](self.download, self.plan)
