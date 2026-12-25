import contextlib
import io
import json
from pathlib import Path
import sys
import tempfile
import unittest

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from trufflehog_history import scan
from gitleaks_scan import scanner_policy


class SecretScannerTests(unittest.TestCase):
    def test_trufflehog_does_not_expose_raw_values(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            fake = root / "scanner"
            payload = {"DetectorName": "SyntheticDetector", "Raw": "NEVER_DISPLAY_RAW_VALUE", "SourceMetadata": {"Data": {"Git": {"commit": "a" * 40, "line": 42}}}}
            fake.write_text("#!/bin/sh\nprintf '%s\\n' '" + json.dumps(payload) + "'\nexit 183\n")
            fake.chmod(0o700)
            visible = io.StringIO()
            with contextlib.redirect_stdout(visible):
                self.assertEqual(scan(root, str(fake)), 1)
            self.assertIn("SyntheticDetector", visible.getvalue())
            self.assertIn("aaaaaaaaaaaa", visible.getvalue())
            self.assertNotIn("NEVER_DISPLAY_RAW_VALUE", visible.getvalue())

    def test_trufflehog_errors_fail_closed(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            fake = root / "scanner"
            fake.write_text("#!/bin/sh\nprintf '%s\\n' 'malformed output'\nexit 0\n")
            fake.chmod(0o700)
            with contextlib.redirect_stdout(io.StringIO()), contextlib.redirect_stderr(io.StringIO()):
                self.assertEqual(scan(root, str(fake)), 1)

    def test_gitleaks_config_is_explicit_and_does_not_use_repository_overrides(self):
        with scanner_policy() as (flags, env, scratch):
            config = Path(flags[flags.index("--config") + 1])
            ignore = Path(flags[flags.index("--gitleaks-ignore-path") + 1])
            self.assertEqual(config.read_text(), "[extend]\nuseDefault = true\n")
            self.assertEqual(ignore.read_text(), "")
            self.assertIn("--redact=100", flags)
            self.assertIn("--ignore-gitleaks-allow", flags)
            self.assertNotIn("GITLEAKS_CONFIG", env)
        self.assertFalse(config.exists())
