//! Fixed, offline build pipelines. Compilers may write only disposable artifacts.
//! Test binaries run under a separate read-only policy.
#[cfg(target_os = "macos")]
use crate::{context, provider, workspace};
use anyhow::{Context, Result, ensure};
use std::{
    fs,
    path::{Path, PathBuf},
    process::Command,
    sync::atomic::AtomicBool,
    time::Duration,
};

type Event<'a> = dyn Fn(&str, &str, &str) + 'a;

#[cfg(not(target_os = "macos"))]
pub fn compile_and_test(
    _: &Path,
    _: &str,
    _: &crate::workspace::Files,
    _: &AtomicBool,
    _: &Event<'_>,
) -> Result<(bool, String)> {
    anyhow::bail!("Compiled suites require the macOS sandbox")
}

#[cfg(target_os = "macos")]
pub fn compile_and_test(
    root: &Path,
    test: &str,
    edits: &workspace::Files,
    cancel: &AtomicBool,
    event: &Event<'_>,
) -> Result<(bool, String)> {
    let scratch = crate::private_scratch()?;
    let out = scratch.path().canonicalize()?;
    let rust = test.ends_with(".rs");
    let name = if rust {
        "Cargo offline build and test compilation"
    } else {
        "TypeScript compile and type check"
    };
    event("build", "stage_started", name);
    let binary = if rust {
        cargo(root, &out, test, edits, cancel)?
    } else {
        typescript(root, &out, test, edits, cancel)?
    };
    let exe = match binary {
        Ok(exe) => exe,
        Err(diagnostic) => return Ok((false, format!("Build failed: {diagnostic}"))),
    };
    event("build", "build_passed", name);
    event(
        "test",
        "stage_started",
        "Running compiled tests in the read-only sandbox",
    );
    if rust {
        return rust_tests(root, &exe, test, cancel);
    }
    let relative = exe
        .strip_prefix(&out)?
        .to_str()
        .context("Invalid test path")?;
    let (ok, report) = workspace::run_suite(&out, relative, cancel)?;
    Ok((ok, report.replacen(relative, test, 1)))
}

#[cfg(target_os = "macos")]
fn sandbox(root: &Path, out: &Path, params: &[(&str, &Path)], policy: &str) -> Command {
    let mut cmd = Command::new("/usr/bin/sandbox-exec");
    cmd.env_clear()
        .env("HOME", out)
        .env("TMPDIR", out)
        .env("PATH", "/usr/bin:/bin")
        .env(crate::dylibs::OPENSSL_CONF.0, crate::dylibs::OPENSSL_CONF.1)
        .current_dir(root);
    for (key, value) in [("ROOT", root), ("OUT", out)].iter().chain(params) {
        cmd.arg("-D").arg(format!("{key}={}", value.display()));
    }
    cmd.args(["-p", policy]);
    cmd
}

#[cfg(target_os = "macos")]
fn diagnostic(log: &str, root: &Path, out: &Path) -> Result<String> {
    let safe = log
        .replace(&root.display().to_string(), "<workspace>")
        .replace(&out.display().to_string(), "<build>");
    context::check_text(&safe)?;
    Ok(safe
        .chars()
        .filter(|c| !c.is_control() || *c == '\n')
        .take(4000)
        .collect())
}

#[cfg(target_os = "macos")]
type BuildResult = Result<std::result::Result<PathBuf, String>>;

// Resolve only against the running image. Never search a project's node_modules.
#[cfg(target_os = "macos")]
fn tool_source(exe: &Path) -> Result<PathBuf> {
    let dir = exe.parent().context("Missing Core directory")?;
    let sibling = dir.join("tools/node_modules");
    if sibling.exists() {
        return Ok(sibling);
    }
    // Source builds, including Cargo test executables and nested target dirs.
    for target in dir.ancestors().filter(|p| p.ends_with("target")) {
        if let Some(root) = target.parent()
            && root.join("tools/package-lock.json").is_file()
        {
            return Ok(root.join("tools/node_modules"));
        }
    }
    anyhow::bail!(
        "Missing TypeScript tools. Reinstall Omni or run bash setup.sh for a source build."
    )
}

// Stage verified bytes in private storage so tsc never sees adjacent unpinned
// modules and a replacement after verification cannot change the compiler.
#[cfg(target_os = "macos")]
fn stage_typescript(source: &Path, tools: &Path) -> Result<()> {
    use sha2::{Digest, Sha256};
    let mut pending: Vec<PathBuf> =
        vec!["typescript".into(), "@types".into(), "undici-types".into()];
    let mut files: Vec<PathBuf> = Vec::new();
    while let Some(rel) = pending.pop() {
        let path = source.join(&rel);
        let kind = path.symlink_metadata()?.file_type();
        if kind.is_dir() {
            fs::create_dir_all(tools.join(&rel))?;
            for child in fs::read_dir(path)? {
                pending.push(rel.join(child?.file_name()));
            }
        } else {
            ensure!(kind.is_file(), "Invalid TypeScript tool");
            files.push(rel);
        }
    }
    files.sort_by(|a, b| a.as_os_str().cmp(b.as_os_str()));
    let mut digest = Sha256::new();
    for rel in files {
        let bytes = fs::read(source.join(&rel))?;
        digest.update(rel.as_os_str().as_encoded_bytes());
        digest.update([0]);
        digest.update(Sha256::digest(&bytes));
        fs::write(tools.join(rel), bytes)?;
    }
    ensure!(
        format!("{:x}", digest.finalize()) == include_str!("typescript.sha256").trim(),
        "TypeScript tools do not match the pinned compiler"
    );
    Ok(())
}

#[cfg(target_os = "macos")]
fn typescript(
    root: &Path,
    out: &Path,
    test: &str,
    edits: &workspace::Files,
    cancel: &AtomicBool,
) -> BuildResult {
    let node = workspace::executable(false)?;
    let scratch = crate::private_scratch()?;
    let tools = scratch.path().canonicalize()?.join("node_modules");
    stage_typescript(&tool_source(&std::env::current_exe()?)?, &tools)
        .context("Reinstall Omni or run bash setup.sh to restore the pinned TypeScript tools")?;
    let (libraries, library_params) = crate::dylibs::sandbox_reads(&node)?;
    let mut params: Vec<(&str, &Path)> = vec![("NODE", &node), ("TOOLS", &tools)];
    params.extend(
        library_params
            .iter()
            .map(|(k, p)| (k.as_str(), p.as_path())),
    );
    let policy = format!("{}{libraries}", include_str!("typescript.sb"));
    let mut cmd = sandbox(root, out, &params, &policy);
    cmd.arg(node).arg(tools.join("typescript/bin/tsc"));
    if root.join("tsconfig.json").exists() {
        cmd.args(["--project", "tsconfig.json"]);
    } else {
        cmd.args([
            "--strict", "--target", "ES2022", "--module", "NodeNext", "--types", "node", test,
        ]);
    }
    cmd.args([
        "--pretty",
        "false",
        "--noEmit",
        "false",
        "--noCheck",
        "false",
        "--listFiles",
        "--noEmitOnError",
        "true",
        "--rootDir",
        ".",
        "--outDir",
    ])
    .arg(out)
    .arg("--typeRoots")
    .arg(tools.join("@types"));
    let (status, stdout, stderr) =
        provider::capture_process(cmd, "", cancel, Duration::from_secs(60))?;
    if !status.success() {
        let message = format!(
            "{}{}",
            String::from_utf8_lossy(&stdout),
            String::from_utf8_lossy(&stderr)
        );
        return Ok(Err(diagnostic(&message, root, out)?));
    }
    let listed = std::str::from_utf8(&stdout)?
        .lines()
        .map(Path::new)
        .collect::<std::collections::HashSet<_>>();
    for path in edits.keys() {
        if !listed.contains(root.join(path).as_path()) {
            return Ok(Err(format!(
                "TypeScript omitted {path}. Include the module in the project or import it from a compiled entry point."
            )));
        }
    }
    let extension = match test.rsplit('.').next() {
        Some("mts") => "mjs",
        Some("cts") => "cjs",
        _ => "js",
    };
    let exe = out.join(test).with_extension(extension);
    ensure!(
        exe.is_file() && exe.canonicalize()?.starts_with(out),
        "tsc did not emit the selected test. Check tsconfig include and output settings."
    );
    if root.join("package.json").exists() {
        fs::copy(root.join("package.json"), out.join("package.json"))?;
    }
    Ok(Ok(exe))
}

#[cfg(target_os = "macos")]
fn tool(command: &Path, args: &[&str]) -> Result<PathBuf> {
    let out = Command::new(command).args(args).current_dir("/").output()?;
    ensure!(out.status.success(), "Tool unavailable: {:?}", command);
    Ok(PathBuf::from(std::str::from_utf8(&out.stdout)?.trim()).canonicalize()?)
}

#[cfg(target_os = "macos")]
fn cargo(
    root: &Path,
    out: &Path,
    test: &str,
    edits: &workspace::Files,
    cancel: &AtomicBool,
) -> BuildResult {
    let home = PathBuf::from(std::env::var_os("HOME").context("Core needs HOME to locate Rust")?);
    let tc = tool(&home.join(".cargo/bin/rustc"), &["--print", "sysroot"])?;
    let cargo = tc.join("bin/cargo");
    let rustc = tc.join("bin/rustc");
    let xcrun = Path::new("/usr/bin/xcrun");
    let clang = tool(xcrun, &["-f", "clang"])?;
    let ld = tool(xcrun, &["-f", "ld"])?;
    let sdk = tool(xcrun, &["--show-sdk-path"])?;
    let target = out.join("target");
    let cargo_home = out.join("home");
    let registry = home.join(".cargo/registry");
    let locked = root.join("Cargo.lock").is_file();
    let mut index = out.join("empty-index");
    let mut cache = out.join("empty-cache");
    if locked && registry.join("index").is_dir() && registry.join("cache").is_dir() {
        index = registry.join("index");
        cache = registry.join("cache");
        fs::create_dir_all(cargo_home.join("registry"))?;
        std::os::unix::fs::symlink(&index, cargo_home.join("registry/index"))?;
        std::os::unix::fs::symlink(&cache, cargo_home.join("registry/cache"))?;
    }
    let params = [
        ("CARGO", cargo.as_path()),
        ("RUSTC", &rustc),
        ("CLANG", &clang),
        ("LD", &ld),
        ("TOOLCHAIN", &tc),
        ("INDEX", &index),
        ("CACHE", &cache),
    ];
    let bin = tc.join("bin");
    let search = std::env::join_paths([
        clang.parent().unwrap(),
        &bin,
        Path::new("/usr/bin"),
        Path::new("/bin"),
    ])?;
    let name = Path::new(test)
        .file_stem()
        .context("Invalid Rust test name")?;
    for build in [true, false] {
        let mut cmd = sandbox(root, out, &params, include_str!("cargo.sb"));
        cmd.env("PATH", &search)
            .env("SDKROOT", &sdk)
            .env("CARGO_HOME", &cargo_home)
            .env("CARGO_TARGET_DIR", &target)
            .env("CARGO_INCREMENTAL", "0")
            .env("RUSTC", &rustc)
            .env("RUSTFLAGS", format!("-Clinker={}", clang.display()))
            .arg(&cargo);
        if build {
            cmd.arg("build");
        } else {
            cmd.args(["test", "--no-run", "--test"]).arg(name);
        }
        if locked {
            cmd.arg("--locked");
        }
        cmd.args(["--offline", "--jobs", "2", "--message-format=json"]);
        let (status, stdout, stderr) =
            provider::capture_process(cmd, "", cancel, Duration::from_secs(90))?;
        let mut diagnostics = String::new();
        let mut exe = None;
        for line in std::str::from_utf8(&stdout)?.lines() {
            let record: serde_json::Value = serde_json::from_str(line)?;
            if let Some(message) = record["message"]["rendered"].as_str() {
                diagnostics.push_str(message);
            }
            if record["reason"] == "compiler-artifact"
                && record["profile"]["test"] == true
                && record["target"]["src_path"].as_str().map(Path::new)
                    == Some(root.join(test).as_path())
                && let Some(binary) = record["executable"].as_str()
            {
                exe = Some(Path::new(binary).canonicalize()?);
            }
        }
        if !status.success() {
            diagnostics.push_str(&String::from_utf8_lossy(&stderr));
            return Ok(Err(diagnostic(&diagnostics, root, out)?));
        }
        if !build {
            let mut compiled = std::collections::HashSet::new();
            collect_rust_inputs(&target, root, &mut compiled)?;
            for path in edits.keys() {
                if !compiled.contains(path) {
                    return Ok(Err(format!(
                        "Cargo omitted {path}. Check module declarations and imports."
                    )));
                }
            }
            let exe = exe.context("Cargo did not build the selected integration test")?;
            ensure!(
                exe.starts_with(&target) && exe.is_file(),
                "Invalid Cargo executable path"
            );
            return Ok(Ok(exe));
        }
    }
    unreachable!()
}

// Each build starts with an empty target directory. Only include regular
// dep-info files emitted in this build. Snapshot paths contain no whitespace.
#[cfg(target_os = "macos")]
fn collect_rust_inputs(
    dir: &Path,
    root: &Path,
    inputs: &mut std::collections::HashSet<String>,
) -> Result<()> {
    for entry in fs::read_dir(dir)? {
        let entry = entry?;
        let kind = entry.file_type()?;
        let path = entry.path();
        if kind.is_dir() {
            collect_rust_inputs(&path, root, inputs)?;
        } else if kind.is_file() && path.extension().is_some_and(|ext| ext == "d") {
            let text = fs::read_to_string(path)?;
            for file in text
                .lines()
                .filter_map(|line| line.split_once(": "))
                .flat_map(|(_, files)| files.split_whitespace())
            {
                let file = Path::new(file);
                if file.extension().is_some_and(|ext| ext == "rs") {
                    inputs.insert(
                        file.strip_prefix(root)
                            .unwrap_or(file)
                            .to_string_lossy()
                            .into_owned(),
                    );
                }
            }
        }
    }
    Ok(())
}

#[cfg(target_os = "macos")]
fn rust_tests(root: &Path, exe: &Path, test: &str, cancel: &AtomicBool) -> Result<(bool, String)> {
    let mut cmd = Command::new("/usr/bin/sandbox-exec");
    cmd.env_clear()
        .env("HOME", root)
        .current_dir(root)
        .arg("-D")
        .arg(format!("WORK={}", root.display()))
        .arg("-D")
        .arg(format!("EXE={}", exe.display()))
        .args(["-p", include_str!("test.sb")])
        .arg(exe)
        .arg("--test-threads=1");
    let (status, stdout, stderr) =
        provider::capture_process(cmd, "", cancel, Duration::from_secs(30))?;
    let text = String::from_utf8_lossy(&stdout);
    let summary = text
        .lines()
        .rev()
        .find_map(|s| s.strip_prefix("test result: "))
        .unwrap_or("");
    let count = summary
        .split_whitespace()
        .nth(1)
        .and_then(|s| s.parse::<u32>().ok())
        .unwrap_or(0);
    let ok = status.success()
        && count > 0
        && summary.starts_with("ok. ")
        && summary.contains("; 0 failed; 0 ignored;");
    let log = diagnostic(
        &format!("{text}{}", String::from_utf8_lossy(&stderr)),
        root,
        exe.parent().unwrap(),
    )?;
    Ok((
        ok,
        format!("{test} | {status} | passed count {count}\n{log}"),
    ))
}
