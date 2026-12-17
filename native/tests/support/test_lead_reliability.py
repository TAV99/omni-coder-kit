"""Negative controls for the offline report. No subprocesses or providers."""
import json
import sys
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[2] / "scripts"))
import lead_reliability as runner


class ReportTests(unittest.TestCase):
    def setUp(self):
        self.row = dict(case="gates", cli_calls=3, rss_kib=1200, db_bytes=4096,
                        wal_bytes=4000, cleanup=True, metrics={"restarts": 4})
        self.ok = "test one ... ok\ntest result: ok. 1 passed; 0 failed; 0 ignored; 0 measured; 0 filtered out; finished in 0.01s\n"

    def read(self, text, *rows):
        data = text + "".join("OMNI_HARDENING " + json.dumps(r) + "\n" for r in rows)
        return runner.parse(data, {"one"}, {"gates"})

    def test_valid(self):
        count, rows = self.read(self.ok, self.row)
        self.assertEqual((count, rows), (1, [self.row]))

    def test_missing_and_duplicate_receipts(self):
        for rows in [[], [self.row, self.row]]:
            with self.assertRaises(ValueError):
                self.read(self.ok, *rows)

    def test_skipped_missing_or_zero(self):
        for value in ["", self.ok.replace("one", "two"), self.ok.replace("0 ignored", "1 ignored"), self.ok.replace("1 passed", "0 passed"),
                      self.ok.replace("... ok", "... ignored"), self.ok + self.ok]:
            with self.assertRaises(ValueError):
                self.read(value, self.row)

    def test_privacy_and_cleanup(self):
        for updates in [dict(cleanup=False), dict(cli_calls=True), dict(source="private"),
                        dict(metrics={"restarts": "private"}), dict(metrics={"private": 0}),
                        dict(metrics={"restarts": -1}), dict(case="unknown")]:
            with self.assertRaises(ValueError):
                self.read(self.ok, dict(self.row, **updates))


if __name__ == "__main__":
    unittest.main()
