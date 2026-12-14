"""Deterministic checks for the offline soak assessor."""
from pathlib import Path
import sys
import unittest

sys.path.insert(0, str(Path(__file__).resolve().parents[2] / "scripts"))
import soak


class Soak(unittest.TestCase):
    def samples(self):
        return [dict(second=i*60, rss_kib=6000, fds=8, cpu_s=i/10, threads=7) for i in range(16)]

    def test_stable_and_single_spike(self):
        rows = self.samples()
        rows[0]["rss_kib"] = 100
        rows[8]["rss_kib"] = 32000
        rows[8]["fds"] = 11
        self.assertEqual(soak.assess(rows, 15), [])

    def test_persistent_growth(self):
        rows = self.samples()
        for row in rows[-3:]:
            row.update(fds=10, rss_kib=20000, threads=10)
        self.assertEqual(set(soak.assess(rows, 15)), {"fd_growth", "rss_growth", "thread_growth"})

    def test_short_or_sparse_runs_do_not_pass(self):
        for rows in (self.samples()[:-1], self.samples()[:2] + self.samples()[-1:]):
            self.assertIn("coverage", soak.assess(rows, 15))

    def test_duration_guard(self):
        for value in ["0", "2", "-1", "121", "x"]:
            with self.assertRaises(ValueError):
                soak.minutes(value)
        self.assertEqual(soak.minutes("15"), 15)


if __name__ == "__main__":
    unittest.main()
