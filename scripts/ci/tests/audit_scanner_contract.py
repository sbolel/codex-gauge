"""Offline integration check against the locked scanner using only synthetic evidence."""
import json
from pathlib import Path
import sys
import tempfile
import unittest

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from prepublish_remote_audit import scan


class ScannerContract(unittest.TestCase):
    def test_clean_scan_writes_empty_json_array(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory) / "evidence"
            root.mkdir()
            (root / "sample.txt").write_text("Offline sample documentation.\n")
            report = root.parent / "report.json"
            self.assertEqual(scan(root, report), 0)
            self.assertEqual(json.loads(report.read_text()), [])


if __name__ == "__main__":
    unittest.main()
