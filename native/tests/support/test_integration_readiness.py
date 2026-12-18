"""Negative controls for the offline integration runner. No real providers."""
from pathlib import Path
import sys
import unittest
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[2] / "scripts"))
import integration_readiness as runner


class ReadinessChecks(unittest.TestCase):
    def test_stress_requires_the_exact_matrix_on_each_round(self):
        with patch.object(runner.lead, "cargo", return_value=(len(runner.STRESS), [])) as cargo:
            report = runner.stress()
            self.assertEqual(report["passes"], len(runner.STRESS) * 3)
            self.assertEqual(cargo.call_count, 3)
            for call in cargo.call_args_list:
                self.assertEqual(call.args[0], ["--test", "e2e"])
                self.assertEqual(call.args[1], ["--exact", *sorted(runner.STRESS)])
                self.assertEqual(call.args[2], runner.STRESS)
        with patch.object(runner.lead, "cargo", side_effect=[
                (len(runner.STRESS), []), (0, [])]), self.assertRaises(ValueError):
            runner.stress()

    def test_no_distribution_from_a_rehearsal(self):
        fields = runner.envelope("candidate", "a"*64, "b"*40, "c"*64, {})
        self.assertTrue(fields["cleanup"])
        self.assertFalse(fields["distribution_ready"])
        self.assertIn("i3_desktop", fields["blockers"])
        self.assertIn("reviewed_p16_pins", fields["blockers"])
        for digest in ["", "a"*63, "A"*64, "secret", "a"*64+"\n"]:
            with self.assertRaises(ValueError):
                runner.envelope("candidate", digest, "b"*40, "c"*64, {})

    def test_reject_unknown_mode_and_dirty_build(self):
        with self.assertRaises(ValueError):
            runner.envelope("unknown", "a"*64, "b"*40, "c"*64, {})
        with patch.object(runner.r, "command", return_value=b" M src/service.rs\n"):
            with self.assertRaises(ValueError):
                runner.inputs()

    def test_soak_refuses_findings_and_incomplete_run(self):
        for result in [dict(findings=["coverage"], timeouts=0),
                       dict(findings=[], timeouts=1)]:
            with patch.object(runner.soak, "exercise", return_value=result):
                with self.assertRaises(ValueError):
                    runner.timed(None)


if __name__ == "__main__":
    unittest.main()
