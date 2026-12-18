"""Disposable I4 rehearsals. Production P16 pins and installed homes stay untouched."""
import argparse
import hashlib
import json
import os
from pathlib import Path
import platform
import re
import signal
import sys
import tempfile

sys.path.insert(0, str(Path(__file__).resolve().parent))
import lead_reliability as lead
import release as r
import soak

sys.path.insert(0, str(r.AUDIT))
import audit
import restore

MODES = ("stress", "storage", "profiles", "soak", "candidate")
CORE = r.ROOT / "target/release/omni-core"
PRIOR = r.ROOT / "target/readiness/prior/release/omni-core"
STRESS = {
    "worker_readiness::provider_exit_and_lost_recovery_reply_preserve_one_checkpoint",
    "worker_large::worker_large_quota_restart",
    "worker_providers::worker_providers_recover_only_failed_grant",
    "worker_merge::worker_merge_crashes_on_both_sides_of_publication_never_inherit_decisions",
    "worker_merge::worker_merge_discards_bad_receipts_and_transitive_dependents_only",
    "readiness::coordination::k_four_workers_restart_mid_replan_and_retry_once",
    "reliability::revoked_sign_in_preserves_sibling_without_replanning",
}


def inputs():
    # The target must contain committed Core sources. Include local tests in the
    # evidence fingerprint so a work-in-progress harness is distinguishable.
    paths = [*r.BUILD, "build.rs", ".cargo", "../.cargo"]
    r.require(not r.command("git", "status", "--porcelain", "--untracked-files=all", "--", *paths))
    for directory in (r.ROOT, r.ROOT.parent):
        for name in ("config", "config.toml"):
            r.require(not (directory / ".cargo" / name).exists())
    r.require(not (r.ROOT / "build.rs").exists())
    rev = r.command("git", "rev-parse", "HEAD").decode().strip()
    digest = hashlib.sha256(r.command("git", "ls-tree", "-r", rev, "--", *paths))
    paths += ["scripts", "tests", "examples/coordinate", "../scripts/core-reliability/audit.py"]
    for name in sorted(r.command("git", "ls-files", "-z", "--cached", "--others",
                                 "--exclude-standard", "--", *paths).split(b"\0")):
        if name:
            path = r.ROOT / os.fsdecode(name)
            r.require(path.is_file() and not path.is_symlink())
            digest.update(name + b"\0" + hashlib.sha256(path.read_bytes()).digest())
    return rev, digest.hexdigest()


def stress():
    rounds = 3
    for _ in range(rounds):
        count, _ = lead.cargo(["--test", "e2e"], ["--exact", *sorted(STRESS)], STRESS)
        r.require(count == len(STRESS))
    return dict(rounds=rounds, tests=sorted(STRESS), passes=rounds * len(STRESS))


def profiles():
    count, rows = lead.cargo(["--test", "e2e"], ["--ignored", "--exact", *sorted(lead.PROFILES)],
                             lead.PROFILES, lead.PROFILE_ROWS)
    r.require(count == len(lead.PROFILES))
    return dict(tests=count, samples=rows)


def timed(core):
    result = soak.exercise(core, soak.minutes(10))
    r.require(not result["findings"] and not result["timeouts"])
    return result


def exercise(mode, root, digest, prior):
    if mode == "stress":
        return stress()
    if mode == "profiles":
        return profiles()
    r.stage(CORE, root / "core", digest)
    image = audit.fixture(root)
    if mode == "soak":
        with r.service(root, "soak", image) as core:
            return timed(core)
    if mode == "storage":
        import worker_storage
        r.require(prior != digest)
        r.stage(PRIOR, root / "prior", prior)
        legacy = restore.drill(root, image, root / "private")
        return dict(prior_sha256=prior, migration=r.report(legacy, True),
                    artifacts=worker_storage.drill(root, image))
    r.require(mode == "candidate")
    results = r.report(r.release(root, image, digest), False)
    results["historical_p16_hash_match"] = digest == r.evidence(r.CURRENT)
    return results


def envelope(mode, digest, revision, fingerprint, results):
    r.require(mode in MODES and re.fullmatch("[0-9a-f]{40}", revision))
    for value in (digest, fingerprint):
        r.require(re.fullmatch("[0-9a-f]{64}", value))
    return dict(scope="offline_integration", mode=mode, source_head=revision,
                inputs_sha256=fingerprint, core_sha256=digest, cleanup=True,
                distribution_ready=False, results=results,
                blockers=["i3_desktop", "resolved_target", "reviewed_p16_pins",
                          "signing", "notarization", "release_approval"])


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("mode", choices=MODES)
    parser.add_argument("--sha256", required=True)
    parser.add_argument("--prior-sha256")
    args = parser.parse_args()
    if (args.mode == "storage") != (args.prior_sha256 is not None):
        parser.error("Only storage requires --prior-sha256")
    os.chdir(r.ROOT)
    os.umask(0o077)
    os.nice(15)
    r.require(sys.platform == "darwin" and os.geteuid() != 0)
    r.validate_image(CORE, args.sha256, platform.machine())
    before = inputs()
    r.tools()
    with tempfile.TemporaryDirectory(dir="/private/tmp", prefix="i4-") as tmp:
        root = Path(tmp)
        result = exercise(args.mode, root, args.sha256, args.prior_sha256)
        r.require(not list(root.rglob("core.sock")))
    r.require(not root.exists() and before == inputs())
    r.validate_image(CORE, args.sha256, platform.machine())
    print(json.dumps(envelope(args.mode, args.sha256, *before, result), indent=2, sort_keys=True))


if __name__ == "__main__":
    signal.signal(signal.SIGTERM, soak.interrupted)
    try:
        main()
    except (Exception, KeyboardInterrupt):
        sys.exit("Integration rehearsal incomplete. Check the build, digests and offline fixtures.")
