"""Regression checks for the macOS contract runner, independent of SwiftPM."""
import json
from pathlib import Path
import subprocess
import sys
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

    def test_separate_quota_report_is_required_and_validated(self):
        quota = "OmniCoreTests.RustQuotaTests"
        case = self.suite.find(f"testcase[@classname='{quota}']")
        self.suite.remove(case)
        self.assertIn("Missing passing suite " + quota, self.check())
        report = ET.Element("testsuite")
        report.append(case)
        path = self.root / "results-quota-swift-testing.xml"
        ET.ElementTree(report).write(path)
        self.assertEqual(self.check(), [])
        ET.SubElement(case, "failure")
        ET.ElementTree(report).write(path)
        self.assertIn(quota + ".feature failure", self.check())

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

    p2_cases = {
        "RustRetryPolicyTests": "OmniCoreTests",
        "RustExecutionTests": "OmniCoreTests",
        "RustDiscoveryTests": "OmniCoreTests",
        "RustDiscoveryWindowTests": "OmniUITests",
    }

    p3_cases = {
        "RustDesignReviewTests": "OmniCoreTests",
        "RustTeamWindowTests": "OmniUITests",
    }
    p4_cases = {
        "RustThreadTests": "OmniCoreTests",
        "RustWorkerDialogueTests": "OmniCoreTests",
        "RustContinuityWindowTests": "OmniUITests",
    }
    through_p3 = {**p2_cases, **p3_cases}
    lead_cases = {**through_p3, **p4_cases}

    def test_lead_suites_only_required_in_kits_that_supply_them(self):
        self.assertEqual(self.check(), [])
        errors, _, _, counts = check_cases(self.root, self.root)
        self.assertEqual(errors, [])
        self.assertEqual(counts, dict.fromkeys(self.lead_cases, 0))
        for name, module in self.lead_cases.items():
            tests = self.root / "Tests" / module
            tests.mkdir(parents=True, exist_ok=True)
            (tests / (name + ".swift")).touch()
            group = module + "." + name
            self.assertIn("Missing passing suite " + group, check_cases(self.root, self.root)[0])
            self.add(group, "throughRust")
            self.check()
            errors, _, _, updated = check_cases(self.root, self.root)
            self.assertEqual(errors, [])
            self.assertEqual(updated[name], 1)

    def test_window_requires_its_own_module_and_top_level_suite(self):
        folder = self.root / "Tests/OmniUITests"
        folder.mkdir(parents=True)
        (folder / "RustDiscoveryWindowTests.swift").touch()
        self.add("OmniCoreTests.RustDiscoveryWindowTests", "wrongModule")
        self.add("OmniUITests.RustDiscoveryWindowTests.Nested", "wrongSuite")
        self.add("OmniCoreTests.RustDiscoveryTests", "throughRust")
        self.check()
        errors, _, _, counts = check_cases(self.root, self.root)
        self.assertIn("Missing passing suite OmniUITests.RustDiscoveryWindowTests", errors)
        self.assertEqual(counts["RustDiscoveryWindowTests"], 0)
        self.assertEqual(counts["RustDiscoveryTests"], 1)

    def test_lead_issue_fails_even_with_a_passing_sibling(self):
        for name, module in self.lead_cases.items():
            group = f"{module}.{name}"
            self.add(group, "passing")
            for issue in ("skipped", "failure", "error"):
                with self.subTest(group=group, issue=issue):
                    case = self.add(group, "problem")
                    ET.SubElement(case, issue)
                    self.assertIn(f"{group}.problem {issue}", self.check())
                    self.suite.remove(case)

    def test_p2_signoff_requires_all_four_suites_across_reports(self):
        self.check()
        errors, _, _, _ = check_cases(self.root, required_phase=2)
        self.assertEqual(len(errors), 4)
        for name, module in self.p2_cases.items():
            self.assertIn(f"Missing passing suite {module}.{name}", errors)
        ui = ET.Element("testsuite")
        for name, module in self.p2_cases.items():
            row = self.add(module + "." + name, "throughRust")
            if module == "OmniUITests":
                self.suite.remove(row)
                ui.append(row)
        self.check()
        # SwiftPM may split modules across files or repeat the same report.
        ET.ElementTree(ui).write(self.root / "results-ui.xml")
        ET.ElementTree(ui).write(self.root / "results-ui-copy.xml")
        errors, matched, _, counts = check_cases(self.root, required_phase=2)
        self.assertEqual(errors, [])
        self.assertEqual(matched, len(SCENARIOS))
        self.assertEqual(counts, {name: int(name in self.p2_cases) for name in self.lead_cases})

    def results(self, *flags):
        return subprocess.run([sys.executable, "-B", str(Path(__file__).with_name("swift_contract.py")),
                               "results", str(self.root), str(self.root), *flags],
                              capture_output=True, text=True, check=False)

    def test_p2_command_rejects_filtered_window_and_reports_both_counts(self):
        for name, module in self.p2_cases.items():
            if module == "OmniCoreTests":
                self.add(module + "." + name, "throughRust")
        self.check()
        self.assertEqual(self.results().returncode, 0)
        missing = self.results("--require-p2")
        self.assertNotEqual(missing.returncode, 0)
        self.assertIn("Missing passing suite OmniUITests.RustDiscoveryWindowTests", missing.stderr)
        self.add("OmniUITests.RustDiscoveryWindowTests", "throughRust")
        self.check()
        ok = self.results("--require-p2")
        self.assertEqual(ok.returncode, 0, ok.stderr)
        for name in self.p2_cases:
            self.assertIn(f"{name} — 1 passing", ok.stdout)
        self.assertNotEqual(self.results("--require-p22").returncode, 0)

    def test_p3_requires_both_modules_and_all_prior_lead_suites(self):
        self.add("OmniCoreTests.RustTeamWindowTests", "wrongModule")
        self.add("OmniCoreTests.RustDesignReviewTests.Nested", "wrongSuite")
        self.check()
        missing = self.results("--require-p3")
        self.assertEqual(missing.returncode, 1)
        for name, module in self.through_p3.items():
            self.assertIn(f"Missing passing suite {module}.{name}", missing.stderr)
        for name, module in self.p2_cases.items():
            self.add(module + "." + name, "throughRust")
        self.check()
        self.assertEqual(self.results("--require-p2").returncode, 0)
        for name, module in self.p3_cases.items():
            missing = self.results("--require-p3")
            self.assertEqual(missing.returncode, 1)
            self.assertIn(f"Missing passing suite {module}.{name}", missing.stderr)
            self.add(module + "." + name, "throughRust")
            self.check()
        ok = self.results("--require-p3")
        self.assertEqual(ok.returncode, 0, ok.stderr)
        for name in self.through_p3:
            self.assertIn(f"{name} — 1 passing", ok.stdout)
        self.assertNotEqual(self.results("--require-p2", "--require-p3").returncode, 0)

    def test_p4_requires_all_three_new_suites_and_preserves_earlier_gates(self):
        self.add("OmniCoreTests.RustContinuityWindowTests", "wrongModule")
        self.add("OmniCoreTests.RustThreadTests.Nested", "wrongSuite")
        self.check()
        missing = self.results("--require-p4")
        self.assertEqual(missing.returncode, 1)
        for name, module in self.lead_cases.items():
            self.assertIn(f"Missing passing suite {module}.{name}", missing.stderr)
        for name, module in self.through_p3.items():
            self.add(module + "." + name, "throughRust")
        for name, module in self.p4_cases.items():
            self.check()
            self.assertEqual(self.results("--require-p3").returncode, 0)
            missing = self.results("--require-p4")
            self.assertEqual(missing.returncode, 1)
            self.assertIn(f"Missing passing suite {module}.{name}", missing.stderr)
            self.add(module + "." + name, "throughRust")
        self.check()
        ok = self.results("--require-p4")
        self.assertEqual(ok.returncode, 0, ok.stderr)
        for name in self.lead_cases:
            self.assertIn(f"{name} — 1 passing", ok.stdout)
        self.assertNotEqual(self.results("--require-p3", "--require-p4").returncode, 0)

    worker_suite = "OmniCoreTests.RustWorkerPolicyTests"
    policy_test = "policyIsReviewedAtThePlanGateAndCancelled(_:)"
    examples = ("execution-policy", "isolated", "worker-tools", "worker-artifacts")

    def add_worker_results(self):
        for name, module in self.lead_cases.items():
            self.add(module + "." + name, "throughRust")
        case = self.add(self.worker_suite, self.policy_test)
        case.set("name", self.policy_test)
        for name in ("healthIsPassiveAndPinsComeOnlyFromAnExplicitCheck",
                     "retryKeepsTheReviewedPolicyAndOlderConnectionsOnlyRead",
                     "assemblyIsVerifiedBeforeThePlanStarts"):
            self.add(self.worker_suite, name)
        self.check()
        return case

    def worker_events(self, policies, *, ends=4, suite=None):
        test_id = f"{suite or self.worker_suite}/{self.policy_test}/RustWorkerPolicyTests.swift:44:6"

        def event(kind, messages):
            return json.dumps({"kind": "event", "payload": {
                "testID": test_id, "kind": kind, "messages": messages}})

        records = [event("testStarted", [])]
        for name in policies:
            message = f'Test case passing 1 argument name → "{name}.json" to {self.policy_test} started.'
            records.append(event("testCaseStarted", [{"symbol": "default", "text": message}]))
        records.extend(event("testCaseEnded", []) for _ in range(ends))
        records.append(event("testEnded", [{"symbol": "pass"}]))
        (self.root / "worker-events.jsonl").write_text("\n".join(records))

    def test_i4b_requires_each_execution_case_and_the_i3_evidence(self):
        self.add_worker_results()
        self.worker_events(self.examples)
        suite = "OmniCoreTests.RustWorkerExecutionTests"
        names = (
            "isolatedTasksExposeSeparateProofsAndDiffs",
            "workerToolsCompleteOneReviewedPlanAcrossTwoSessions",
            "changedArtifactPolicyInvalidatesBothVersionAndDigest",
            "toolDenialStopsWithoutAutomaticRetry",
            "boundedWorkerContextReportsCompactionOnce",
            "privateArtifactReceiptsSurviveReconnection",
        )
        self.assertEqual(self.results("--require-i3").returncode, 0)
        missing = self.results("--require-i4b")
        self.assertEqual(missing.returncode, 1)
        for name in names:
            self.assertIn(f"{suite}.{name}", missing.stderr)
            self.add(suite, name)
        self.check()
        ok = self.results("--require-i4b")
        self.assertEqual(ok.returncode, 0, ok.stderr)
        self.assertIn("I4B matched 6/6", ok.stdout)
        self.assertIn("I3 matched 8/8", ok.stdout)
        ET.SubElement(self.suite[-1], "skipped")
        self.check()
        self.assertEqual(self.results("--require-i4b").returncode, 1)
        self.suite[-1].remove(self.suite[-1][-1])
        self.check()
        self.worker_events(self.examples[:-1])
        self.assertEqual(self.results("--require-i4b").returncode, 1)

    def test_i3_requires_p4_and_eight_policy_responses(self):
        self.check()
        missing = self.results("--require-i3")
        self.assertEqual(missing.returncode, 1, missing.stderr)
        for name, module in self.lead_cases.items():
            self.assertIn(f"Missing passing suite {module}.{name}", missing.stderr)
        self.assertIn("I3 matched 0/8", missing.stdout)
        case = self.add_worker_results()
        self.assertEqual(self.results("--require-p4").returncode, 0)
        self.assertNotEqual(self.results("--require-p4", "--require-i3").returncode, 0)
        self.assertEqual(self.results("--require-i3").returncode, 1)
        self.worker_events(self.examples)
        ok = self.results("--require-i3")
        self.assertEqual(ok.returncode, 0, ok.stderr)
        self.assertIn("I3 matched 8/8 policy responses", ok.stdout)
        self.assertIn("P15B matched 10/10", ok.stdout)
        ET.SubElement(case, "skipped")
        self.check()
        self.assertEqual(self.results("--require-i3").returncode, 1)

    def test_i3_rejects_missing_duplicate_and_unrelated_arguments(self):
        self.add_worker_results()
        for policies in (self.examples[:-1], self.examples[:-1] + ("isolated",),
                         self.examples + ("extra",)):
            self.worker_events(policies)
            self.assertEqual(self.results("--require-i3").returncode, 1)
        self.worker_events(self.examples, ends=3)
        self.assertEqual(self.results("--require-i3").returncode, 1)
        stream = self.root / "worker-events.jsonl"
        self.worker_events(self.examples)
        full = stream.read_text().splitlines()
        failed = full[-1].replace('"pass"', '"fail"')
        for rows in (full[1:], full[:-1], full + full, full + ["bad JSON"],
                     full[:-1] + [failed, full[-1]]):
            stream.write_text("\n".join(rows))
            self.assertEqual(self.results("--require-i3").returncode, 1)
        self.worker_events(self.examples, suite="OmniUITests.RustWorkerPolicyTests")
        self.assertEqual(self.results("--require-i3").returncode, 1)
        self.worker_events(self.examples)
        self.suite.remove(self.suite.find("testcase[@name='assemblyIsVerifiedBeforeThePlanStarts()']"))
        self.check()
        self.assertEqual(self.results("--require-i3").returncode, 1)

    def test_i3_inputs_require_worker_examples_including_execution_evidence(self):
        scenarios = self.root / "tests/scenarios"
        scenarios.mkdir(parents=True)
        for name in SCENARIOS:
            (scenarios / (name + ".json")).write_text(json.dumps({"case": name}))
        tools = self.root / "tools"
        tools.mkdir()
        (tools / "package.json").write_text('{"dependencies":{}}')
        examples = self.root / "examples/coordinate"
        examples.mkdir(parents=True)
        command = [sys.executable, "-B", str(Path(__file__).with_name("swift_contract.py")),
                   "inputs", str(self.root)]
        self.assertEqual(subprocess.run(command, capture_output=True).returncode, 0)
        command.append("--require-i3")
        source = Path(__file__).resolve().parents[2] / "examples/coordinate"
        for name in ("execution-policy", "isolated", "worker-tools", "worker-artifacts",
                     "worker-capabilities", "worker-snapshot", "worker-evidence"):
            path = examples / (name + ".json")
            path.write_bytes((source / path.name).read_bytes())
        ok = subprocess.run(command, capture_output=True, text=True)
        self.assertEqual(ok.returncode, 0, ok.stderr)
        for path in sorted(examples.glob("*.json")):
            with self.subTest(path=path.name):
                original = path.read_bytes()
                path.unlink()
                missing = subprocess.run(command, capture_output=True, text=True)
                self.assertEqual(missing.returncode, 1, missing.stderr)
                self.assertIn(path.name, missing.stderr)
                path.write_bytes(original)
        (examples / "worker-evidence.json").write_text('{"probe":[]}')
        invalid = subprocess.run(command, capture_output=True, text=True)
        self.assertEqual(invalid.returncode, 1, invalid.stderr)
        self.assertIn("worker-evidence.json", invalid.stderr)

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
