"""Negative controls for the offline report. No subprocesses or providers."""
import json
import sys
import tempfile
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

    def test_both_session_sizes_required_with_no_private_fields(self):
        timing = {"p50_us": 5, "p95_us": 12}
        def measurement(size, **extra):
            metrics = dict(steps=size, projects=2, threads=size // 200 + 1, samples=7,
                           unicode_hit=timing, unicode_miss=timing, timeline=timing,
                           history=timing, replay=timing, history_pairs=8,
                           history_bytes=32422, estimated_tokens=8106, **extra)
            row = dict(self.row, case="sessions", cli_calls=1, metrics=metrics)
            return "OMNI_HARDENING " + json.dumps(row) + "\n"

        def parse(rows):
            return runner.parse(self.ok + rows, {"one"}, {("sessions", 5000), ("sessions", 20000)})

        first, second = measurement(5000), measurement(20000)
        self.assertEqual(len(parse(first + second)[1]), 2)
        for rows in [first, first + first, first + measurement(10000),
                     first + measurement(20000, goal="private")]:
            with self.assertRaises(ValueError):
                parse(rows)

    def test_contract_check_fails_on_drift_and_missing_files(self):
        self.assertEqual(runner.contract_digest(runner.ROOT), runner.BASELINE)
        with tempfile.TemporaryDirectory() as folder:
            root = Path(folder)
            fixture = root / "tests/lead/discovery.json"
            fixture.parent.mkdir(parents=True)
            for body in (None, "[]"):
                if body:
                    fixture.write_text(body)
                with self.assertRaises(ValueError):
                    runner.contract_digest(root)

    def test_privacy_and_cleanup(self):
        for updates in [dict(cleanup=False), dict(cli_calls=True), dict(source="private"),
                        dict(metrics={"restarts": "private"}), dict(metrics={"private": 0}),
                        dict(metrics={"restarts": -1}), dict(case="unknown")]:
            with self.assertRaises(ValueError):
                self.read(self.ok, dict(self.row, **updates))


if __name__ == "__main__":
    unittest.main()
