"""Run the Core-only Lead regression suite and allowlist its public measurements."""
import hashlib
import json
import os
from pathlib import Path
import re
import subprocess
import sys
import time

ROOT = Path(__file__).resolve().parents[1]
PROFILE = "readiness::hardening::a_long_transcripts"
EXCLUDED = {"readiness::continuity::profile_thread_library", "readiness::developer_sandbox"}
REQUIRED = {
    "readiness::hardening::b_replacement_budget_and_cancel",
    "readiness::hardening::c_discovery_to_plan_restart",
    "readiness::hardening::c_inflight_restart",
    "readiness::hardening::d_context_cost",
    "readiness::hardening::e_linked_recovery_integrity",
    "readiness::hardening::g_interrupted_question_requires_fresh_plan_and_keeps_independent_work",
    "readiness::hardening::h_literal_vietnamese_search_keeps_archive_and_cursor_boundaries",
    "readiness::hardening::j_racing_retries_reuse_once_and_stop_on_policy_or_source_drift",
    "readiness::hardening::j_answered_worker_is_never_reused_on_dialogue_retry",
    "readiness::coordination::two_failed_clis_replan_together_and_keep_the_slow_sibling",
    "readiness::continuity::reassignment_expires_the_old_question_and_keeps_the_completed_sibling",
    "readiness::journey::from_discovery_to_human_decision",
    "readiness::contracts::lead_wire_contracts",
    "execution::execution_retry_reuses_completed_work_only_with_the_reviewed_policy",
    "p15_fixture_isolation", "p15_recover", "p15_delivery",
}
TIMES = {"p50_us": int, "p95_us": int}
WORKER = {"input_bytes": int, "estimated_tokens": int, "removed": int}
SCHEMA = {
    "search": {"steps": int, "serial_hit": TIMES, "serial_miss": TIMES,
               "concurrent_miss": TIMES, "slower_writer": TIMES},
    "replan": {"exhausted_runs": int, "cancelled_runs": int, "revisions": int,
               "replacement_calls": int, "replacement_bytes": int},
    "gates": {"restarts": int},
    "stress": {"restarts": int, "replayed_starts": int, "reused_tasks": int, "sibling_calls": int},
    "inflight": {"restarts": int},
    "context": {"full": WORKER, "task": WORKER},
    "integrity": {"reused_tasks": int, "post_crash_scratch": int,
                  "retry_worker_bytes": int, "retry_worker_calls": int},
}


def matches(value, schema):
    if schema is int:
        return type(value) is int and value >= 0
    return (isinstance(value, dict) and value.keys() == schema.keys()
            and all(matches(value[k], s) for k, s in schema.items()))


def parse(text, required, expected, ignored=frozenset()):
    results = re.findall(r"^test result: ok\. (\d+) passed; 0 failed; (\d+) ignored;", text, re.M)
    names = re.findall(r"^test ([a-zA-Z0-9_:]+) \.\.\. ok$", text, re.M)
    skipped = re.findall(r"^test ([a-zA-Z0-9_:]+) \.\.\. ignored", text, re.M)
    if (len(results) != 1 or not required.issubset(names) or len(names) != len(set(names))
            or int(results[0][0]) != len(names) or set(skipped) != ignored
            or int(results[0][1]) != len(ignored) or len(skipped) != len(ignored)):
        raise ValueError("missing or inconsistent tests")
    rows, seen = [], set()
    for line in text.splitlines():
        if not line.startswith("OMNI_HARDENING "):
            continue
        row = json.loads(line.split(" ", 1)[1])
        case = row.pop("case")
        if case not in SCHEMA or row.pop("cleanup") is not True or not matches(row, {
            "rss_kib": int, "db_bytes": int, "wal_bytes": int, "cli_calls": int,
            "metrics": SCHEMA[case],
        }):
            raise ValueError("invalid measurements")
        key = (case, row["metrics"]["steps"]) if case == "search" else case
        if key in seen:
            raise ValueError("duplicate receipt")
        seen.add(key)
        rows.append(dict(row, case=case, cleanup=True))
    if seen != expected:
        raise ValueError("missing or unknown receipts")
    return len(names), rows


def cargo(args, required, expected, ignored=frozenset()):
    env = {k: v for k, v in os.environ.items()
           if not k.startswith(("OMNI_", "RUST_TEST_"))}
    proc = subprocess.run([
        "cargo", "test", "--release", "--locked", "--offline", "--target-dir", str(ROOT / "target"),
        "-j", "2", "--test", "e2e", "--", "--test-threads=1", "--show-output", *args,
    ], cwd=ROOT, env=env, capture_output=True, text=True)
    if proc.returncode:
        failed = re.findall(r"^test ([a-zA-Z0-9_:]+) \.\.\. FAILED$", proc.stdout, re.M)
        if failed:
            print("Failed tests:", ", ".join(failed), file=sys.stderr)
        raise ValueError("cargo failed")
    return parse(proc.stdout, required, expected, ignored)


def digest():
    return hashlib.sha256((ROOT / "target/release/omni-core").read_bytes()).hexdigest()


def main():
    if len(sys.argv) != 1 or sys.platform != "darwin":
        sys.exit("Usage on macOS: bash native/test-lead-reliability.sh")
    start = time.monotonic()
    stage = "profile"
    try:
        count, rows = cargo(["--ignored", "--exact", PROFILE], {PROFILE},
                            {("search", 200), ("search", 2000)})
        binary = digest()
        stage = "regression"
        passed, cases = cargo([], REQUIRED, SCHEMA.keys() - {"search"}, EXCLUDED | {PROFILE})
        if binary != digest():
            raise ValueError("Core changed")
    except (ValueError, OSError, TypeError, KeyError, AttributeError):
        print(json.dumps({"status": "failed", "stage": stage}))
        sys.exit(1)
    rows.extend(cases)
    print(json.dumps({
        "status": "passed", "scope": "offline_core_e2e", "core_sha256": binary,
        "tests_passed": count + passed, "tests_failed": 0, "excluded": sorted(EXCLUDED),
        "elapsed_ms": round(1000 * (time.monotonic() - start)),
        "probe_cli_calls": sum(row["cli_calls"] for row in rows),
        "probes": rows,
    }, sort_keys=True, indent=2))


if __name__ == "__main__":
    main()
