"""Regression checks for the macOS contract runner, independent of SwiftPM."""
import json
from pathlib import Path
import tempfile
import unittest
import xml.etree.ElementTree as ET

from swift_contract import GROUPS, SCENARIOS, check_cases, check_inputs, check_tools


class ContractTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name)
        self.report = self.root / "results-swift-testing.xml"
        self.suite = ET.Element("testsuite")
        self.add("OmniCoreTests.IPCContractTests", "envelope")
        self.add("OmniCoreTests.RustContractTests", "roundTripThroughRust")
        self.add("OmniUITests.RustWindowTests", "p15WindowsShareOneRunThroughDetachAndRecovery")
        for group in GROUPS[3:]:
            self.add(group, "feature")
        self.rows = {name: self.add("OmniCoreTests.RustContractTests.Scenarios", name)
                     for name in SCENARIOS}

    def add(self, suite, name):
        return ET.SubElement(self.suite, "testcase", classname=suite, name=name + "()")

    def check(self):
        ET.ElementTree(self.suite).write(self.report)
        return check_cases(self.root)[0]

    def test_valid_run_with_empty_secondary_report(self):
        (self.root / "results.xml").write_text('<testsuite tests="0"/>')
        self.assertEqual(self.check(), [])

    def test_no_results_or_zero_matches(self):
        self.assertTrue(check_cases(self.root)[0])
        self.suite.clear()
        self.assertTrue(self.check())

    def test_missing_groups_cannot_be_replaced_by_nested_tests(self):
        self.suite.remove(self.suite[1])
        self.assertIn("RustContractTests", str(self.check()))

    def test_missing_and_skipped_and_failed(self):
        self.suite.remove(self.rows["memory"])
        ET.SubElement(self.rows["delivery"], "skipped")
        ET.SubElement(self.rows["quota"], "failure")
        errors = str(self.check())
        for name in ["memory", "delivery", "quota"]:
            self.assertIn(name, errors)

    def test_lead_suites_only_required_in_kits_that_supply_them(self):
        tests = self.root / "Tests/OmniCoreTests"
        tests.mkdir(parents=True)
        self.assertEqual(self.check(), [])
        errors, _, _, counts = check_cases(self.root, self.root)
        self.assertEqual(errors, [])
        self.assertEqual(counts, {"RustRetryPolicyTests": 0, "RustExecutionTests": 0})
        for name in counts:
            (tests / (name + ".swift")).touch()
            group = "OmniCoreTests." + name
            self.assertIn("Missing passing suite " + group, check_cases(self.root, self.root)[0])
            self.add(group, "throughRust")
            self.check()
            errors, _, _, updated = check_cases(self.root, self.root)
            self.assertEqual(errors, [])
            self.assertEqual(updated[name], 1)

    def test_pinned_compiler_is_mandatory(self):
        (self.root / "package.json").write_text('{"dependencies":{"typescript":"5.9.3"}}')
        package = self.root / "node_modules/typescript/package.json"
        package.parent.mkdir(parents=True)
        for version in (None, "5.9.2", "5.9.3"):
            if version:
                package.write_text(json.dumps({"version": version}))
            if version == "5.9.3":
                check_tools(self.root)
            else:
                with self.assertRaises(ValueError):
                    check_tools(self.root)

    def test_scenarios_are_mandatory(self):
        with self.assertRaises(ValueError):
            check_inputs(self.root / "missing")
        with self.assertRaises(ValueError):
            check_inputs(self.root)
        for name in SCENARIOS:
            (self.root / (name + ".json")).write_text(json.dumps({"case": name}))
        check_inputs(self.root)
        (self.root / "delivery.json").write_text('{"case":"other"}')
        with self.assertRaises(ValueError):
            check_inputs(self.root)


if __name__ == "__main__":
    unittest.main()
