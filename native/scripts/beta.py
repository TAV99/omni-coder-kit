"""Build an internal beta package from the pinned release Core and the committed desktop app.

Packages are unsigned unless --sign is given. See BETA.md for signing, publishing and updates.
"""
import argparse
from datetime import datetime, timezone
import hashlib
import json
import os
from pathlib import Path
import platform
import shutil
import subprocess
import sys

sys.path.insert(0, str(Path(__file__).resolve().parent))
import release as r

ROOT = r.ROOT
REPO = ROOT.parent
TOOLS = ROOT / "beta"
APP_NAME = "Omni Beta.app"
BUNDLE_ID = "dev.omni.native.beta"
DERIVED = ROOT / "target/beta-desktop"
# Files the tester tools need, copied byte for byte into each package.
TOOL_FILES = {"install.sh": 0o755, "omni-beta": 0o755, "README.md": 0o644}
# The toolchain that produced the pinned Core. A source build must use the same compiler.
CORE_RUSTC = "1.100.1"


def require_clean_sources():
    r.clean_inputs()
    paths = ["../apps/macos", "beta", "scripts/beta.py"]
    if r.command("git", "status", "--porcelain", "--untracked-files=all", "--", *paths):
        raise ValueError("Commit the desktop app and beta tools before packaging")


def beta_version(revision, now):
    if len(revision) != 40 or any(c not in "0123456789abcdef" for c in revision):
        raise ValueError("Expected a full commit hash")
    return f"0.1.0-beta.{now:%Y%m%d}.{revision[:7]}"


def commit_build():
    """The update order of a package: the commit's committer time in seconds. Later main commits sort later."""
    build = int(r.command("git", "show", "-s", "--format=%ct", "HEAD").decode())
    if build <= 0:
        raise ValueError("The commit has no usable time")
    return build


def validate_destination(dest):
    if not dest.is_absolute() or dest.exists() or Path(f"{dest}.zip").exists():
        raise ValueError("Use a new absolute destination; it and DEST.zip must not exist")
    if not dest.parent.is_dir():
        raise ValueError("The destination's parent folder must exist")


def cargo_env(target):
    env = {k: os.environ[k] for k in ("PATH", "HOME", "USER", "CARGO_HOME", "RUSTUP_HOME") if k in os.environ}
    env.update(CARGO_TARGET_DIR=str(target), CARGO_BUILD_JOBS="2")
    return env


def build_core(expected):
    """The pinned binary itself: reuse or rebuild target/release/omni-core and require the pinned hash."""
    core = ROOT / "target/release/omni-core"
    if not core.is_file() or r.sha(core) != expected:
        env = cargo_env(ROOT / "target")
        env.update(CARGO_NET_OFFLINE="true")
        subprocess.run(["cargo", "build", "--release", "--locked", "--offline", "--bin", "omni-core"],
                       cwd=ROOT, env=env, check=True, stdin=subprocess.DEVNULL)
    r.validate_image(core, expected, platform.machine())
    return core


def remap_flags(home, repo, cargo_home):
    """Hide build-machine paths. rustc applies the last matching prefix, so the most specific comes last."""
    return " ".join(f"--remap-path-prefix={source}={target}" for source, target in
                    ((home, "/home"), (cargo_home, "/cargo"), (repo, "/omni")))


def build_core_from_source():
    """Build Core from the pinned sources with the pinned compiler, without build-machine paths.

    clean_inputs() has already required every Core build input to match the release pin. The binary
    differs from the pinned hash only through paths and the linker, so the manifest records both.
    """
    rustc = r.command("rustc", "--version").decode().split()[1]
    if rustc != CORE_RUSTC:
        raise ValueError(f"Build Core from source with rustc {CORE_RUSTC}, not {rustc}")
    target = ROOT / "target/beta-core"
    home = Path.home()
    env = cargo_env(target)
    env["RUSTFLAGS"] = remap_flags(home, REPO, Path(os.environ.get("CARGO_HOME", home / ".cargo")))
    subprocess.run(["cargo", "build", "--release", "--locked", "--bin", "omni-core"],
                   cwd=ROOT, env=env, check=True, stdin=subprocess.DEVNULL)
    core = target / "release/omni-core"
    # Core keeps one compile-time path, native/ itself, to find the TypeScript tools. On a GitHub
    # runner that is the runner's checkout. Any other home path means the remapping failed.
    data = core.read_bytes().replace(os.fsencode(ROOT), b"")
    if os.fsencode(home) in data:
        raise ValueError("The Core build still contains a home folder path")
    r.validate_image(core, r.sha(core), platform.machine())
    return core


def build_app(build):
    subprocess.run(["/usr/bin/xcodebuild", "-quiet", "-project", str(REPO / "apps/macos/OmniNative.xcodeproj"),
                    "-scheme", "OmniNative", "-configuration", "Release",
                    "-destination", f"platform=macOS,arch={platform.machine()}",
                    "-derivedDataPath", str(DERIVED), "-disableAutomaticPackageResolution",
                    "-skipPackageUpdates", "-jobs", "2", "CODE_SIGNING_ALLOWED=NO",
                    f"PRODUCT_BUNDLE_IDENTIFIER={BUNDLE_ID}", "MARKETING_VERSION=0.1.0",
                    f"CURRENT_PROJECT_VERSION={build}", "build"],
                   check=True, stdin=subprocess.DEVNULL)
    app = DERIVED / "Build/Products/Release/OmniNative.app"
    if not (app / "Contents/MacOS/OmniNative").is_file():
        raise ValueError("The desktop build did not produce OmniNative.app")
    return app


def write_sums(dest):
    """Write SHA256SUMS for every file under dest, sorted, in shasum's format."""
    rows = []
    for path in sorted(dest.rglob("*")):
        rel = path.relative_to(dest).as_posix()
        if path.is_symlink():
            raise ValueError(f"Symbolic links are not packaged: {rel}")
        if path.is_file() and rel != "SHA256SUMS":
            if "\n" in rel or "\\" in rel:
                raise ValueError(f"Unsupported file name: {rel!r}")
            rows.append(f"{hashlib.sha256(path.read_bytes()).hexdigest()}  {rel}\n")
    (dest / "SHA256SUMS").write_text("".join(rows))
    return len(rows)


def write_manifest(dest, version, build, revision, core, app_sha, now, signature=None):
    """core: sha256 (as packaged), unsigned_sha256 and source ("pinned-binary" or "pinned-source")."""
    manifest = {
        "name": "Omni internal beta",
        "version": version,
        "build": build,
        "revision": revision,
        "built_at": now.strftime("%Y-%m-%dT%H:%M:%SZ"),
        "arch": "arm64",
        "signature": signature,
        "core": {**core, "release_pin": r.CURRENT, "release_pin_sha256": r.evidence(r.CURRENT),
                 "prior_release_pin": r.OLD},
        "app": {"bundle_id": BUNDLE_ID, "executable_sha256": app_sha},
    }
    (dest / "manifest.json").write_text(json.dumps(manifest, indent=2) + "\n")
    return manifest


def sign(path, identity, ident=None):
    """Sign with the hardened runtime. Identity "-" is an ad-hoc signature for local checks only."""
    args = ["/usr/bin/codesign", "-s", identity, "-f", "-o", "runtime",
            "--timestamp=none" if identity == "-" else "--timestamp"]
    if ident:
        args += ["-i", ident]
    subprocess.run([*args, str(path)], check=True, stdin=subprocess.DEVNULL)
    subprocess.run(["/usr/bin/codesign", "--verify", "--strict", str(path)], check=True, stdin=subprocess.DEVNULL)


def assemble(dest, app, core, version, revision, now, identity=None, build=1, source="pinned-binary"):
    """Lay out the package folder. Kept separate from the builds so tests can use stand-ins."""
    if source not in ("pinned-binary", "pinned-source") or type(build) is not int or build <= 0:
        raise ValueError("Unknown Core source or build number")
    dest.mkdir(mode=0o755)
    subprocess.run(["/usr/bin/ditto", str(app), str(dest / APP_NAME)], check=True)
    unsigned = r.sha(core)
    shutil.copyfile(core, dest / "omni-core")
    (dest / "omni-core").chmod(0o755)
    signature = None
    if identity:
        sign(dest / "omni-core", identity, f"{BUNDLE_ID}.core")
        sign(dest / APP_NAME, identity)
        signature = "ad-hoc" if identity == "-" else "developer-id"
    for name, mode in TOOL_FILES.items():
        shutil.copyfile(TOOLS / name, dest / name)
        (dest / name).chmod(mode)
    core_fields = {"sha256": r.sha(dest / "omni-core"), "unsigned_sha256": unsigned, "source": source}
    manifest = write_manifest(dest, version, build, revision, core_fields,
                              r.sha(dest / APP_NAME / "Contents/MacOS/OmniNative"), now, signature)
    files = write_sums(dest)
    return manifest, files


def seal(dest):
    """Refresh SHA256SUMS after stapling, check the manifest still holds, and write DEST.zip."""
    manifest = json.loads((dest / "manifest.json").read_text())
    archive = Path(f"{dest}.zip")
    if archive.exists() or Path(f"{dest}.update.json").exists():
        raise ValueError("DEST.zip or DEST.update.json already exists")
    if r.sha(dest / "omni-core") != manifest["core"]["sha256"]:
        raise ValueError("omni-core changed after packaging")
    if r.sha(dest / APP_NAME / "Contents/MacOS/OmniNative") != manifest["app"]["executable_sha256"]:
        raise ValueError("The app executable changed after packaging")
    files = write_sums(dest)
    return manifest, files, archive


def update_record(manifest, archive):
    """What the app's update check reads, published as update.json beside the archive."""
    return {"schema": 1, "build": manifest["build"], "version": manifest["version"],
            "revision": manifest["revision"], "signature": manifest["signature"],
            "archive": archive.name, "archive_sha256": r.sha(archive),
            "core_sha256": manifest["core"]["sha256"], "core_source": manifest["core"]["source"],
            "app_sha256": manifest["app"]["executable_sha256"]}


def archive_and_report(dest, manifest, files, archive):
    """Write DEST.zip and DEST.update.json, and print a summary."""
    subprocess.run(["/usr/bin/ditto", "-c", "-k", "--keepParent", str(dest), str(archive)], check=True)
    record = update_record(manifest, archive)
    Path(f"{dest}.update.json").write_text(json.dumps(record, indent=2) + "\n")
    print(json.dumps({**record, "files": files, "package_sums_sha256": r.sha(dest / "SHA256SUMS"),
                      "update_record": f"{dest.name}.update.json"}, indent=2))


def main(argv):
    parser = argparse.ArgumentParser(prog="scripts/beta.sh", description=__doc__)
    commands = parser.add_subparsers(dest="command", required=True)
    build = commands.add_parser("build", help="build a new package folder")
    build.add_argument("dest", type=Path, help="new absolute folder, e.g. $PWD/target/beta-1")
    build.add_argument("--sign", metavar="IDENTITY",
                       help='codesign identity, e.g. "Developer ID Application"; "-" signs ad hoc')
    build.add_argument("--core-from-source", action="store_true",
                       help="build Core from the pinned sources without build-machine paths (GitHub builds)")
    sealing = commands.add_parser("seal", help="refresh checksums after notarization and stapling, then zip")
    sealing.add_argument("dest", type=Path)
    args = parser.parse_args(argv)
    dest = args.dest
    if args.command == "seal":
        archive_and_report(dest, *seal(dest))
        return
    validate_destination(dest)
    if Path(f"{dest}.update.json").exists():
        raise ValueError("DEST.update.json already exists")
    require_clean_sources()
    expected = r.evidence(r.CURRENT)
    revision = r.command("git", "rev-parse", "HEAD").decode().strip()
    build = commit_build()
    now = datetime.now(timezone.utc)
    version = beta_version(revision, datetime.fromtimestamp(build, timezone.utc))
    core = build_core_from_source() if args.core_from_source else build_core(expected)
    app = build_app(build)
    manifest, files = assemble(dest, app, core, version, revision, now, args.sign, build,
                               "pinned-source" if args.core_from_source else "pinned-binary")
    if manifest["signature"] == "developer-id":
        print("Signed. Notarize and staple the app as BETA.md describes, then run: scripts/beta.sh seal", dest)
        return
    archive_and_report(dest, manifest, files, Path(f"{dest}.zip"))


if __name__ == "__main__":
    try:
        main(sys.argv[1:])
    except (OSError, ValueError, KeyError, subprocess.SubprocessError) as error:
        sys.exit(f"Beta packaging failed. {error}")
