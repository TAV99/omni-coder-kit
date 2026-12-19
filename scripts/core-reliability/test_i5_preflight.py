"""Negative controls for the I5A offline gate."""
import json
from pathlib import Path
import sys
import tempfile
import unittest

sys.path.insert(0, str(Path(__file__).resolve().parent))
import i5_preflight as gate


class PreflightTests(unittest.TestCase):
    def test_incomplete_or_replaced_package_is_refused(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            (root / 'SHA256SUMS').write_text('0' * 64 + '  ./omni-core\n')
            with self.assertRaises(ValueError):
                gate.verify_pair(root)

    def test_first_file_blocks_later_executable_and_inventory_is_passive(self):
        with tempfile.TemporaryDirectory() as tmp:
            home = Path(tmp)
            first = home / 'codex'
            first.write_text('unusable')
            later = home / 'bin'
            later.mkdir()
            sentinel = home / 'called'
            exe = later / 'codex'
            exe.write_text(f'#!/bin/sh\ntouch "{sentinel}"\n')
            exe.chmod(0o700)
            dirs = [('first', home), ('later', later)]
            self.assertFalse(gate.locate('codex', dirs)['executable'])
            first.unlink()
            self.assertEqual(gate.locate('codex', dirs)['source'], 'later')
            self.assertFalse(sentinel.exists())
            self.assertFalse(gate.locate('codex', [])['executable'])

    def test_missing_method_pin_or_budget_refuses_preflight(self):
        caps = json.loads(gate.CAPS.read_text())
        info = dict(methods=list(gate.METHODS), running=0, worker_capabilities=caps,
                    run_budget_capabilities=dict(gate.BUDGET_CAPS))
        gate.check_health(info)
        for invalid in [dict(methods=[]), dict(running=1), dict(worker_capabilities=None),
                        dict(worker_capabilities=dict(caps, providers=['codex'])),
                        dict(worker_capabilities=dict(caps, limits=dict(caps['limits'], max_calls=3))),
                        dict(run_budget_capabilities=None),
                        dict(run_budget_capabilities=dict(gate.BUDGET_CAPS, max_calls=9)),
                        dict(run_budget_capabilities=dict(gate.BUDGET_CAPS, version=2))]:
            with self.subTest(invalid=invalid), self.assertRaises(ValueError):
                gate.check_health(dict(info, **invalid))

    def test_plan_budget_must_not_change_or_enable_private_artifacts(self):
        policy = gate.fixture_policy()
        gate.check_plan(policy)
        for field, value in [('max_parallel', 3), ('worker_artifacts', True),
                             ('max_worker_bytes', 65535), ('workspace', 'snapshot')]:
            with self.subTest(field=field), self.assertRaises(ValueError):
                gate.check_plan(dict(policy, **{field: value}))
        for budget in [None, dict(max_calls=10, max_auto_retries=1), dict(max_calls=11, max_auto_retries=0)]:
            with self.subTest(budget=budget), self.assertRaises(ValueError):
                gate.check_plan(dict(policy, run_budget=budget))
        policy['worker_tools']['versions']['agy'] = 'drift'
        with self.assertRaises(ValueError):
            gate.check_plan(policy)

    def test_file_drift_changes_digest(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            (root / 'a.js').write_text('1')
            before = gate.project_hash(root)
            (root / 'a.js').write_text('2')
            self.assertNotEqual(before, gate.project_hash(root))
            (root / 'extra').symlink_to(root / 'a.js')
            with self.assertRaises(ValueError):
                gate.project_hash(root)


if __name__ == '__main__':
    unittest.main()
