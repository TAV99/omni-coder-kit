"""Validate shared inputs and Swift Testing xUnit reports for P15B."""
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


def check_tools(directory):
    packages = json.loads((directory / "package.json").read_text())["dependencies"]
    for name, version in packages.items():
        package = directory / "node_modules" / name / "package.json"
        if not package.is_file() or json.loads(package.read_text()).get("version") != version:
            raise ValueError(f"Expected {name} {version}. Run bash setup.sh in native/ first.")


def check_cases(directory, kit=None, *, required_phase=0):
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
    # Older desktop worktrees have no Lead suites. Once the kit contains one,
    # a successful baseline must not hide a filter that skipped the new tests.
    counts = {}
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
    args = parser.parse_args()
    if args.mode != "results" and (args.kit or args.required_phase):
        parser.error("Only results accepts a kit or a Lead phase")
    mode, directory = args.mode, args.directory
    try:
        if mode == "inputs":
            check_inputs(Path(directory) / "tests" / "scenarios")
            check_tools(Path(directory) / "tools")
        elif mode in ("ready", "restored"):
            check_ready(directory, mode == "ready")
        elif mode == "results":
            issues, matched, passed, counts = check_cases(
                Path(directory), args.kit, required_phase=args.required_phase)
            for name, count in counts.items():
                print(f"{name} — {count} passing" if count else f"{name} — no passing cases")
            print(f"P15B matched {matched}/{len(SCENARIOS)} scenarios across {passed} passing tests",
                  flush=True)
            if issues:
                sys.exit("\n".join(issues))
    except (ValueError, OSError, ET.ParseError) as error:
        sys.exit(str(error))
