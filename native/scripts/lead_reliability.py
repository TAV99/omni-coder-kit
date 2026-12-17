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
# Digest of the three Lead and ten P15 wire fixtures at 221bc0ad.
BASELINE = "bd9ef3083a7e39ec1ac396715cc465a6c5eab72241fa86716892a080cb358eaa"
PROFILES = {"readiness::hardening::a_long_transcripts", "readiness::hardening::n_long_sessions"}
PROFILE_ROWS = {("search", 200), ("search", 2000), ("sessions", 5000), ("sessions", 20000)}
ROUTING = {
    "provider::tests::m_claude_auth_rejection_takes_precedence_over_quota_words",
    "routes::tests::m_exhausted_routes_stop_across_roles_without_repeating_calls",
    "routes::tests::m_replay_binds_quota_waits_to_the_exhausted_provider_and_one_retry",
    "store::discovery::registry::tests::m_reset_expires_the_block_without_inventing_a_provider_response",
}
QUOTA = {"p11_quota_pause_disable_restart", "p11_quota_resume_workers_and_roles"}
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
    "readiness::coordination::k_four_workers_restart_mid_replan_and_retry_once",
    "readiness::coordination::k_cancel_races_worker_answer_and_stops_replacements",
    "execution::l_staged_checkpoint_survives_interruptions_before_and_during_republication",
    "execution::l_recovery_rejects_missing_or_changed_republished_evidence",
    "execution::l_missing_prerequisite_reruns_descendants_but_keeps_independent_output",
    "execution::l_dialogue_retry_invalidates_sibling_on_permission_model_or_skill_change",
    "readiness::coordination::m_quota_probe_preserves_sign_in_failure_and_completed_sibling",
    "discovery::m_specialties_require_exact_write_grants_and_atomic_selection",
    "discovery::registry_routes_around_known_resets_and_rejected_sign_in",
    "readiness::coordination::o_unsafe_lead_revisions_require_complete_scoped_human_choices",
    "readiness::coordination::o_lead_split_waits_for_review_and_keeps_original_graph_on_rejection",
    "worker_dialogue_lead_quote_requires_valid_evidence_and_peer_confirmation",
    "p15_fixture_isolation", "p15_compatibility", "p15_conversation", "p15_delivery", "p15_graph",
    "p15_memory", "p15_parallel", "p15_quota", "p15_recover", "p15_streaming", "p15_tools",
}
TIMES = {"p50_us": int, "p95_us": int}
WORKER = {"input_bytes": int, "estimated_tokens": int, "removed": int}
SCHEMA = {
    "sessions": {"steps": int, "projects": int, "threads": int, "samples": int,
                 "unicode_hit": TIMES, "unicode_miss": TIMES, "timeline": TIMES,
                 "history": TIMES, "replay": TIMES, "history_pairs": int,
                 "history_bytes": int, "estimated_tokens": int},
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
        key = (case, row["metrics"]["steps"]) if case in {"search", "sessions"} else case
        if key in seen:
            raise ValueError("duplicate receipt")
        seen.add(key)
        rows.append(dict(row, case=case, cleanup=True))
    if seen != expected:
        raise ValueError("missing or unknown receipts")
    return len(names), rows


def contract_digest(root):
    digest = hashlib.sha256()
    for path in sorted(p for d in ("lead", "scenarios") for p in (root / "tests" / d).glob("*.json")):
        digest.update(path.relative_to(root).as_posix().encode() + b"\0")
        digest.update(hashlib.sha256(path.read_bytes()).digest())
    if digest.hexdigest() != BASELINE:
        raise ValueError("wire fixtures differ from the P5 baseline")
    return digest.hexdigest()


def cargo(target, args, required, expected=frozenset(), ignored=frozenset()):
    env = {k: v for k, v in os.environ.items()
           if not k.startswith(("OMNI_", "RUST_TEST_"))}
    proc = subprocess.run([
        "cargo", "test", "--release", "--locked", "--offline", "--target-dir", str(ROOT / "target"),
        "-j", "2", *target, "--", "--test-threads=1", "--show-output", *args,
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
    stage = "contracts"
    try:
        fixtures = contract_digest(ROOT)
        stage = "routing"
        routing, _ = cargo(["--lib"], ["--exact", *sorted(ROUTING)], ROUTING)
        stage = "quota"
        quota, _ = cargo(["--test", "lifecycle"], ["--exact", *sorted(QUOTA)], QUOTA)
        binary = digest()
        stage = "profile"
        count, rows = cargo(["--test", "e2e"], ["--ignored", "--exact", *sorted(PROFILES)],
                            PROFILES, PROFILE_ROWS)
        stage = "regression"
        passed, cases = cargo(["--test", "e2e"], [], REQUIRED,
                              SCHEMA.keys() - {"search", "sessions"}, EXCLUDED | PROFILES)
        if binary != digest() or fixtures != contract_digest(ROOT):
            raise ValueError("inputs changed")
    except (ValueError, OSError, TypeError, KeyError, AttributeError):
        print(json.dumps({"status": "failed", "stage": stage}))
        sys.exit(1)
    rows.extend(cases)
    print(json.dumps({
        "status": "passed", "scope": "offline_core", "core_sha256": binary,
        "contracts_sha256": fixtures,
        "by_suite": {"routing": routing, "quota": quota, "profiles": count, "e2e": passed},
        "tests_passed": routing + quota + count + passed, "tests_failed": 0, "excluded": sorted(EXCLUDED),
        "elapsed_ms": round(1000 * (time.monotonic() - start)),
        "probe_cli_calls": sum(row["cli_calls"] for row in rows),
        "probes": rows,
    }, sort_keys=True, indent=2))


if __name__ == "__main__":
    main()
