"""Validate shared inputs and Swift Testing xUnit reports for P15B, Lead, I3 and I4B."""
import argparse
import json
import os
from pathlib import Path
import subprocess
import sys
import time
import xml.etree.ElementTree as ET

SCENARIOS = ("conversation", "parallel", "streaming", "quota", "tools", "graph",
             "recover", "memory", "delivery", "compatibility")
CONTRACT = "OmniCoreTests.RustContractTests"
WINDOW = "OmniUITests.RustWindowTests"
GROUPS = (
    "OmniCoreTests.IPCContractTests", CONTRACT, WINDOW,
    "OmniCoreTests.RustMemoryTests", "OmniCoreTests.RustQuotaTests",
    "OmniCoreTests.RustReplanTests", "OmniCoreTests.RustSteeringTests",
    "OmniCoreTests.RustToolTests", "OmniUITests.RustConversationTests",
    "OmniUITests.RustQuestionTests", "OmniUITests.RustRecoveryTests",
)
# The phase number is the first sign-off that requires the suite even in older kits.
LEAD_SUITES = {
    "RustRetryPolicyTests": ("OmniCoreTests", 2),
    "RustExecutionTests": ("OmniCoreTests", 2),
    "RustDiscoveryTests": ("OmniCoreTests", 2),
    "RustDiscoveryWindowTests": ("OmniUITests", 2),
    "RustDesignReviewTests": ("OmniCoreTests", 3),
    "RustTeamWindowTests": ("OmniUITests", 3),
    "RustThreadTests": ("OmniCoreTests", 4),
    "RustWorkerDialogueTests": ("OmniCoreTests", 4),
    "RustContinuityWindowTests": ("OmniUITests", 4),
}
WINDOW_CASE = "p15WindowsShareOneRunThroughDetachAndRecovery"
WORKER_SUITE = "OmniCoreTests.RustWorkerPolicyTests"
POLICY_TEST = "policyIsReviewedAtThePlanGateAndCancelled(_:)"
WORKER_POLICIES = ("execution-policy", "isolated", "worker-tools", "worker-artifacts")
WORKER_TESTS = (
    POLICY_TEST,
    "healthIsPassiveAndPinsComeOnlyFromAnExplicitCheck",
    "retryKeepsTheReviewedPolicyAndOlderConnectionsOnlyRead",
    "assemblyIsVerifiedBeforeThePlanStarts",
)
EXECUTION_SUITE = "OmniCoreTests.RustWorkerExecutionTests"
EXECUTION_TESTS = (
    "isolatedTasksExposeSeparateProofsAndDiffs",
    "workerToolsCompleteOneReviewedPlanAcrossTwoSessions",
    "changedArtifactPolicyInvalidatesBothVersionAndDigest",
    "toolDenialStopsWithoutAutomaticRetry",
    "boundedWorkerContextReportsCompactionOnce",
    "privateArtifactReceiptsSurviveReconnection",
)
WORKER_EXAMPLES = {
    "execution-policy": ("max_parallel", "provider_limits"),
    "isolated": ("workspace", "worker_context"),
    "worker-tools": ("workspace", "worker_tools"),
    "worker-artifacts": ("workspace", "worker_tools", "worker_artifacts"),
    "worker-capabilities": ("version", "features", "providers", "limits"),
    "worker-snapshot": ("run", "gate", "graph"),
    "worker-evidence": ("probe", "compacted_attempt", "task_workspaces", "events"),
}


def check_inputs(directory):
    if not directory.is_dir():
        raise ValueError(f"Missing scenario directory {directory}")
    for name in SCENARIOS:
        path = directory / (name + ".json")
        if not path.is_file():
            raise ValueError(f"Missing scenario {path}")
        data = json.loads(path.read_text())
        if not isinstance(data, dict) or data.get("case") != name:
            raise ValueError(f"Invalid scenario ID in {path}")


def check_worker_examples(directory):
    # Catch missing or incomplete fixture exports before starting the Core.
    # The Swift and Rust tests own the wire-level assertions.
    for name, fields in WORKER_EXAMPLES.items():
        path = directory / (name + ".json")
        if not path.is_file():
            raise ValueError(f"Missing worker example {path}")
        try:
            data = json.loads(path.read_text())
        except ValueError as error:
            raise ValueError(f"Invalid worker example {path}: {error}") from error
        if not isinstance(data, dict) or not all(data.get(field) for field in fields):
            raise ValueError(f"Incomplete worker example {path}")


def check_tools(directory):
    packages = json.loads((directory / "package.json").read_text())["dependencies"]
    for name, version in packages.items():
        package = directory / "node_modules" / name / "package.json"
        if not package.is_file() or json.loads(package.read_text()).get("version") != version:
            raise ValueError(f"Expected {name} {version}. Run bash setup.sh in native/ first.")


def verified_worker_cases(directory):
    # Swift Testing emits one xUnit row for the whole parameterized function.
    # Count its distinct fixture arguments only after the same function passes.
    path = directory / "worker-events.jsonl"
    if not path.is_file():
        return False
    prefix = f"{WORKER_SUITE}/{POLICY_TEST}/"
    expected = sorted(f'"{name}.json"' for name in WORKER_POLICIES)
    started, ended, passed = [], 0, False
    identity = None
    with path.open() as stream:
        for line in stream:
            row = json.loads(line)
            if not isinstance(row, dict) or row.get("kind") != "event":
                continue
            event = row.get("payload")
            if not isinstance(event, dict):
                return False
            test_id = event.get("testID")
            if not isinstance(test_id, str) or not test_id.startswith(prefix):
                continue
            if passed or (identity and identity != test_id):
                return False
            kind = event.get("kind")
            if (identity is None) != (kind == "testStarted"):
                return False
            identity = test_id
            messages = event.get("messages", [])
            if not isinstance(messages, list) or not all(isinstance(m, dict) for m in messages):
                return False
            if kind == "testCaseStarted":
                # Swift 6.4 exposes argument names in the case message.
                values = [m["text"].split(" → ", 1)[1].split(" to ", 1)[0] for m in messages
                          if isinstance(m.get("text"), str) and " → " in m["text"]]
                if len(values) != 1:
                    return False
                started.extend(values)
            elif kind == "testCaseEnded":
                ended += 1
                if ended > len(started):
                    return False
            elif kind == "testEnded":
                if not any(m.get("symbol") == "pass" for m in messages):
                    return False
                passed = True
            elif kind in ("issueRecorded", "testSkipped"):
                return False
    return passed and ended == len(expected) and sorted(started) == expected


def check_cases(directory, kit=None, *, required_phase=0, require_i3=False, require_i4b=False):
    passed = set()
    errors = []
    # SwiftPM can emit a separate, empty XCTest suite alongside Swift Testing.
    for path in sorted(directory.glob("results*.xml")):
        for case in ET.parse(path).iter("testcase"):
            suite = case.get("classname", "")
            name = case.get("name", "").removesuffix("()")
            issue = next((tag for tag in ("failure", "error", "skipped")
                          if case.find(tag) is not None), None)
            if issue:
                errors.append(f"{suite}.{name} {issue}")
            else:
                passed.add((suite, name))
    if not passed:
        errors.append("No passing Swift contract tests")
    for group in GROUPS:
        if not any(suite == group for suite, _ in passed):
            errors.append(f"Missing passing suite {group}")
    if (WINDOW, WINDOW_CASE) not in passed:
        errors.append(f"Missing passing window test {WINDOW_CASE}")
    missing = [name for name in SCENARIOS if (CONTRACT + ".Scenarios", name) not in passed]
    if missing:
        errors.append("Missing passing scenarios " + ", ".join(missing))
    counts = {}
    if require_i4b:
        absent = [name for name in EXECUTION_TESTS if (EXECUTION_SUITE, name) not in passed]
        errors.extend(f"Missing passing execution test {EXECUTION_SUITE}.{name}" for name in absent)
        counts[EXECUTION_SUITE] = len(EXECUTION_TESTS) - len(absent)
    if require_i3 or require_i4b:
        required_phase = 4
        for name in WORKER_TESTS:
            if (WORKER_SUITE, name) not in passed:
                errors.append(f"Missing passing worker test {WORKER_SUITE}.{name}")
        complete = (WORKER_SUITE, POLICY_TEST) in passed and verified_worker_cases(directory)
        counts[WORKER_SUITE] = 2 * len(WORKER_POLICIES) if complete else 0
        if not complete:
            errors.append("Missing or inconsistent I3 case evidence for " + ", ".join(WORKER_POLICIES))
    # Older desktop worktrees have no Lead suites. Once the kit contains one,
    # a successful baseline must not hide a filter that skipped the new tests.
    for name, (module, phase) in LEAD_SUITES.items():
        group = f"{module}.{name}"
        counts[name] = sum(suite == group for suite, _ in passed)
        supplied = kit is not None and (kit / "Tests" / module / (name + ".swift")).is_file()
        if not counts[name] and (phase <= required_phase or supplied):
            errors.append(f"Missing passing suite {group}")
    return errors, len(SCENARIOS) - len(missing), len(passed), counts


def check_ready(core, announce):
    home = Path(os.environ["OMNI_CONTRACT_DELIVERY"])
    pid = int(os.environ["OMNI_CONTRACT_DELIVERY_PID"])

    def cli(*args):
        return json.loads(subprocess.check_output(
            [core, *args], cwd=home, env={"HOME": str(home), "OMNI_NATIVE_HOME": str(home / "state")},
            stderr=subprocess.PIPE, timeout=5))

    deadline = time.monotonic() + 6
    while True:
        try:
            health = cli("health")
            break
        except subprocess.CalledProcessError:
            if time.monotonic() >= deadline:
                raise ValueError("Delivery service unavailable")
            time.sleep(0.05)
    if health["protocol"] != 1 or health["pid"] != pid:
        raise ValueError("Unexpected delivery service")
    if announce:
        print("Core methods", " ".join(sorted(health["methods"])))
    ship = cli("ship", "1")
    receipt = cli("github-status", "1")["pr"]
    if (ship["state"] != "ready" or not receipt or receipt["state"] != "verified"
            or ship["digest"] != receipt["digest"]):
        raise ValueError("Expected the selected fixture candidate and its matching receipt")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__, allow_abbrev=False)
    parser.add_argument("mode", choices=("inputs", "ready", "restored", "results"))
    parser.add_argument("directory")
    parser.add_argument("kit", type=Path, nargs="?")
    phase = parser.add_mutually_exclusive_group()
    for number in (2, 3, 4):
        phase.add_argument(f"--require-p{number}", dest="required_phase", action="store_const",
                           const=number, default=0, help=f"require Lead suites through P{number}")
    phase.add_argument("--require-i3", action="store_true",
                       help="check worker examples on inputs or require P4 and all policy responses on results")
    phase.add_argument("--require-i4b", action="store_true",
                       help="require all I3 checks and the offline post-approval execution scenarios")
    args = parser.parse_args()
    if args.require_i4b:
        args.require_i3 = True
    if args.require_i3 and args.mode not in ("inputs", "results"):
        parser.error("Only inputs and results accept --require-i3 or --require-i4b")
    if args.mode != "results" and (args.kit or args.required_phase):
        parser.error("Only results accepts a kit or a Lead phase")
    mode, directory = args.mode, args.directory
    try:
        if mode == "inputs":
            check_inputs(Path(directory) / "tests" / "scenarios")
            if args.require_i3:
                check_worker_examples(Path(directory) / "examples" / "coordinate")
            check_tools(Path(directory) / "tools")
        elif mode in ("ready", "restored"):
            check_ready(directory, mode == "ready")
        elif mode == "results":
            issues, matched, passed, counts = check_cases(
                Path(directory), args.kit, required_phase=args.required_phase,
                require_i3=args.require_i3, require_i4b=args.require_i4b)
            for name, count in counts.items():
                if name == EXECUTION_SUITE:
                    print(f"I4B matched {count}/{len(EXECUTION_TESTS)} execution scenarios in {name}")
                elif name == WORKER_SUITE:
                    print(f"I3 matched {count}/{2 * len(WORKER_POLICIES)} policy responses in {name}")
                else:
                    print(f"{name} — {count} passing" if count else f"{name} — no passing cases")
            print(f"P15B matched {matched}/{len(SCENARIOS)} scenarios across {passed} passing tests",
                  flush=True)
            if issues:
                sys.exit("\n".join(issues))
    except (ValueError, OSError, ET.ParseError) as error:
        sys.exit(str(error))
