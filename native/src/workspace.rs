//! Model edits are data. Only Core chooses the destination and test executable.
use crate::{Agent, context, provider};
use anyhow::{Context, Result, bail, ensure};
use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};
use std::{
    collections::{BTreeMap, HashMap, HashSet},
    fs,
    path::{Path, PathBuf},
    process::Command,
    sync::atomic::AtomicBool,
    time::Duration,
};

pub type Files = BTreeMap<String, String>;
pub(crate) const DEFAULT_EDITOR_BYTES: usize = 32 * 1024;

pub fn hash(bytes: impl AsRef<[u8]>) -> String {
    format!("{:x}", Sha256::digest(bytes))
}

pub(crate) fn valid_name(name: &str) -> bool {
    name.len() <= 240
        && name.split('/').all(|part| {
            !part.is_empty()
                && context::eligible(part)
                && !part.starts_with('-')
                && part
                    .bytes()
                    .all(|c| c.is_ascii_alphanumeric() || b"_.-".contains(&c))
        })
}

#[derive(PartialEq, Eq, Clone, Copy)]
enum Language {
    Python,
    JavaScript,
    Rust,
    TypeScript,
}

fn language(name: &str) -> Result<Language> {
    ensure!(valid_name(name), "Use a plain relative source file path");
    match Path::new(name).extension().and_then(|e| e.to_str()) {
        Some("py") => Ok(Language::Python),
        Some("js" | "mjs" | "cjs") => Ok(Language::JavaScript),
        Some("rs") => Ok(Language::Rust),
        Some("ts" | "tsx" | "mts" | "cts") => Ok(Language::TypeScript),
        _ => bail!("Expected Python, JavaScript, Rust or TypeScript source"),
    }
}

fn existing(a: &Agent) -> impl Iterator<Item = &String> {
    std::iter::once(&a.scope)
        .filter(|s| !s.is_empty())
        .chain(&a.edit_files)
}
pub(crate) fn targets(a: &Agent) -> impl Iterator<Item = &String> {
    existing(a).chain(&a.create_files)
}

pub fn validate_editors(team: &[Agent]) -> Result<()> {
    let mut paths = HashSet::new();
    let mut shared = HashMap::<&str, usize>::new();
    for a in team {
        if a.permission != "edit" {
            ensure!(
                a.edit_files.is_empty() && a.create_files.is_empty() && a.shared_files.is_empty(),
                "File grants require edit permission"
            );
            continue;
        }
        ensure!(
            (1..=12).contains(&targets(a).count()),
            "Give each editor 1–12 exact paths"
        );
        ensure!(
            a.shared_files.iter().all(|n| existing(a).any(|p| p == n))
                && a.shared_files.iter().collect::<HashSet<_>>().len() == a.shared_files.len(),
            "Shared files must be explicit existing grants"
        );
        let mut own = HashSet::new();
        for name in targets(a) {
            ensure!(own.insert(name), "Duplicate destination in agent grants");
            context::check_text(name)?;
            language(name)?;
            ensure!(
                !name.eq_ignore_ascii_case("build.rs"),
                "Custom Cargo build scripts are unsupported"
            );
            let lower = name.to_ascii_lowercase();
            if a.shared_files.contains(name) {
                let count = shared.entry(name.as_str()).or_default();
                *count += 1;
                if *count == 2 {
                    continue;
                }
            }
            ensure!(
                !paths.iter().any(|p: &String| p == &lower
                    || lower.starts_with(&format!("{p}/"))
                    || p.starts_with(&format!("{lower}/"))),
                "Overlapping edit scopes"
            );
            paths.insert(lower);
        }
    }
    ensure!(
        shared.values().all(|n| *n == 2),
        "Each shared file must be explicitly shared by two editors"
    );
    ensure!(
        paths.is_empty() || team.iter().all(|a| a.connection == "cli"),
        "Editing requires a CLI-only team"
    );
    Ok(())
}

fn test_language(test: &str) -> Result<Language> {
    let lang = language(test)?;
    if lang == Language::Rust {
        ensure!(
            test.starts_with("tests/") && test.matches('/').count() == 1,
            "Use tests/NAME.rs for a Cargo integration test"
        );
    }
    Ok(lang)
}

pub(crate) fn validate_test(test: &str) -> Result<()> {
    test_language(test).map(|_| ())
}

pub fn validate_mode(
    team: &[Agent],
    test: Option<&str>,
    rehearsal: bool,
    paid: bool,
) -> Result<()> {
    let editors = team
        .iter()
        .filter(|a| a.permission == "edit")
        .collect::<Vec<_>>();
    let Some(test) = test else {
        ensure!(
            editors.is_empty(),
            "Use develop with a test file for edit permissions"
        );
        return Ok(());
    };
    ensure!(
        !editors.is_empty() && !paid && !rehearsal && team.iter().all(|a| a.connection == "cli"),
        "Develop requires a live CLI-only team"
    );
    let lang = test_language(test)?;
    for editor in editors {
        for name in targets(editor) {
            ensure!(
                language(name)? == lang && !name.eq_ignore_ascii_case(test),
                "Test must be immutable and match the source language"
            );
        }
    }
    Ok(())
}

// A dangling symlink is occupied. Never follow links to decide that a new
// destination or a missing parent directory can be created.
pub fn absent(root: &Path, name: &str) -> Result<bool> {
    ensure!(valid_name(name), "Invalid relative path");
    let mut path = root.to_owned();
    for part in name.split('/') {
        path.push(part);
        match path.symlink_metadata() {
            Ok(meta) => ensure!(!meta.is_symlink(), "Symlink in destination {name}"),
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => return Ok(true),
            Err(e) => return Err(e.into()),
        }
    }
    Ok(false)
}

#[cfg(test)]
pub fn inputs(project: &Path, a: &Agent) -> Result<String> {
    inputs_for(project, a, None)
}
pub(crate) fn inputs_for(
    project: &Path,
    a: &Agent,
    mut budget: Option<&mut usize>,
) -> Result<String> {
    if a.permission != "edit" {
        return context::load(project, &a.permission, &a.scope, &a.skills);
    }
    let mut input: serde_json::Value =
        serde_json::from_str(&context::load(project, "edit", "", &a.skills)?)?;
    let mut remaining = DEFAULT_EDITOR_BYTES;
    for name in existing(a) {
        let path = context::checked_path(project, Path::new(name))?;
        let text = if let Some(total) = budget.as_deref_mut() {
            let mut limit = (*total).min(crate::worker::FILE_BYTES);
            let text = context::read_text(&path, &mut limit)?;
            *total -= text.len();
            text
        } else {
            context::read_text(&path, &mut remaining)?
        };
        input["source"][name] = text.into();
    }
    for name in &a.create_files {
        ensure!(absent(project, name)?, "New file already exists: {name}");
    }
    input["create_files"] = serde_json::json!(a.create_files);
    Ok(input.to_string())
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Edit {
    path: String,
    content: String,
}
#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Batch {
    files: Vec<Edit>,
}

#[cfg(test)]
pub fn edits(team: &[Agent], proposals: &HashMap<String, String>) -> Result<Files> {
    edits_for(team, proposals, false)
}
pub(crate) fn edits_for(
    team: &[Agent],
    proposals: &HashMap<String, String>,
    artifacts: bool,
) -> Result<Files> {
    let mut changes = Files::new();
    for a in team.iter().filter(|a| a.permission == "edit") {
        let text = proposals.get(&a.name).context("Missing editor output")?;
        let mut allowed = targets(a).map(String::as_str).collect::<HashSet<_>>();
        let batch = serde_json::from_str::<Batch>(text)
            .map(|b| b.files)
            .or_else(|_| serde_json::from_str::<Edit>(text).map(|e| vec![e]))
            .with_context(|| format!("{} returned invalid edit JSON", a.name))?;
        for e in batch {
            ensure!(
                allowed.remove(e.path.as_str())
                    && !e.content.trim().is_empty()
                    && e.content.len()
                        <= if artifacts {
                            crate::worker::FILE_BYTES
                        } else {
                            DEFAULT_EDITOR_BYTES
                        }
                    && !e.content.contains('\0'),
                "Invalid edit or scope violation by {}",
                a.name
            );
            context::check_text(&e.content)?;
            ensure!(
                changes
                    .get(&e.path)
                    .is_none_or(|old| a.shared_files.contains(&e.path) && old == &e.content),
                "Conflicting editor results"
            );
            changes.insert(e.path, e.content);
        }
        ensure!(allowed.is_empty(), "{} omitted a required file", a.name);
    }
    if artifacts {
        ensure!(
            changes.values().map(String::len).sum::<usize>() <= crate::worker::TOTAL_BYTES,
            "Oversized candidate"
        );
    }
    Ok(changes)
}

pub const ABSENT: &str = "absent";
pub fn check_creation_grants(team: &[Agent], base: &Files) -> Result<()> {
    let grants = team
        .iter()
        .flat_map(|a| a.create_files.iter())
        .collect::<HashSet<_>>();
    ensure!(
        grants
            == base
                .iter()
                .filter_map(|(name, value)| (value == ABSENT).then_some(name))
                .collect(),
        "Creation evidence does not match the approved scope"
    );
    Ok(())
}

// Only use this for files that must also match frozen bytes or a receipt.
pub(crate) fn verified_source(project: &Path, name: &str) -> Result<String> {
    ensure!(valid_name(name), "Unsupported workspace path");
    let path = context::checked_path(project, Path::new(name))?;
    let mut limit = crate::worker::FILE_BYTES;
    context::read_text(&path, &mut limit)
}

pub fn original(project: &Path, name: &str) -> Result<String> {
    ensure!(valid_name(name), "Unsupported workspace path");
    let path = context::checked_path(project, Path::new(name))?;
    context::read_text(&path, &mut (32 * 1024))
}

pub struct Workspace {
    pending: HashSet<String>,
    base: Files,
    test: String,
}

#[derive(Debug, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Evidence {
    pub base: Files,
    pub digest: String,
    pub report: String,
    pub test: String,
}

impl Evidence {
    pub fn verify(&self, changes: &Files, test: &str) -> Result<()> {
        ensure!(
            self.test == test
                && self.base.contains_key(test)
                && !changes.contains_key(test)
                && self
                    .report
                    .lines()
                    .next()
                    .and_then(
                        |l| l.strip_prefix(&format!("{test} | exit status: 0 | passed count "))
                    )
                    .and_then(|n| n.parse::<usize>().ok())
                    .is_some_and(|n| n > 0)
                && changes
                    .iter()
                    .any(|(name, text)| self.base.get(name) != Some(&hash(text)))
                && self.digest == fingerprint(&self.base, changes, test)?,
            "Test evidence does not match the candidate"
        );
        Ok(())
    }
}

fn fingerprint(base: &Files, changes: &Files, test: &str) -> Result<String> {
    ensure!(
        changes.keys().all(|name| base.contains_key(name)),
        "An edit escaped its snapshot"
    );
    Ok(hash(serde_json::to_vec(&(test, base, changes))?))
}

pub fn configs(test: &str) -> &'static [&'static str] {
    match language(test) {
        Ok(Language::Rust) => &["Cargo.toml", "Cargo.lock", "build.rs"],
        Ok(Language::TypeScript) => &["tsconfig.json", "package.json"],
        _ => &[],
    }
}

impl Workspace {
    pub(crate) fn base_digest(&self) -> Result<String> {
        Ok(hash(serde_json::to_vec(&(&self.test, &self.base))?))
    }

    pub fn snapshot(project: &Path, inputs: &HashMap<&str, String>, test: &str) -> Result<Self> {
        let mut base = Files::from([(test.into(), original(project, test)?)]);
        let mut pending = HashSet::new();
        match language(test)? {
            Language::Rust => {
                ensure!(
                    absent(project, "build.rs")?,
                    "Projects with build.rs need a dedicated sandbox policy"
                );
                base.insert("Cargo.toml".into(), original(project, "Cargo.toml")?);
                if !absent(project, "Cargo.lock")? {
                    base.insert("Cargo.lock".into(), original(project, "Cargo.lock")?);
                }
            }
            Language::TypeScript => {
                for config in ["tsconfig.json", "package.json"] {
                    if !absent(project, config)? {
                        base.insert(config.into(), original(project, config)?);
                    }
                }
            }
            _ => {}
        }
        for input in inputs.values() {
            let mut value = serde_json::from_str::<serde_json::Value>(input)?;
            if let Some(paths) = value.get("create_files") {
                for name in serde_json::from_value::<Vec<String>>(paths.clone())? {
                    ensure!(
                        absent(project, &name)? && pending.insert(name),
                        "Creation path conflict"
                    );
                }
            }
            let source: Files = serde_json::from_value(value["source"].take())?;
            for (name, text) in source {
                ensure!(valid_name(&name), "Unsupported file in test snapshot");
                ensure!(
                    base.get(&name).is_none_or(|old| old == &text),
                    "File changed during snapshot"
                );
                base.insert(name, text);
            }
        }
        let unique = base
            .keys()
            .chain(&pending)
            .map(|n| n.to_ascii_lowercase())
            .collect::<HashSet<_>>();
        ensure!(
            base.len() + pending.len() == unique.len() && unique.len() <= 64,
            "Ambiguous or oversized workspace"
        );
        Ok(Self {
            pending,
            base,
            test: test.into(),
        })
    }

    #[cfg(test)]
    pub fn check(&self, changes: &Files, cancel: &AtomicBool) -> Result<(bool, Evidence)> {
        self.check_with_events(changes, cancel, &|_, _, _| {})
    }

    pub fn check_with_events(
        &self,
        changes: &Files,
        cancel: &AtomicBool,
        event: &dyn Fn(&str, &str, &str),
    ) -> Result<(bool, Evidence)> {
        ensure!(
            self.pending.iter().all(|n| changes.contains_key(n)),
            "Missing new file"
        );
        let base = self
            .base
            .iter()
            .map(|(k, v)| (k.clone(), hash(v)))
            .chain(
                self.pending
                    .iter()
                    .map(|name| (name.clone(), ABSENT.into())),
            )
            .collect();
        let digest = fingerprint(&base, changes, &self.test)?;
        let scratch = crate::private_scratch()?;
        let root = scratch.path().canonicalize()?;
        let mut candidate = self.base.clone();
        candidate.extend(changes.clone());
        for (name, text) in &candidate {
            let path = root.join(name);
            fs::create_dir_all(path.parent().unwrap())?;
            let mut f = fs::File::create_new(path)?;
            use std::io::Write;
            f.write_all(text.as_bytes())?;
        }
        let (passed, report) = match language(&self.test)? {
            Language::Rust | Language::TypeScript => crate::build::compile_and_test(
                &root,
                &self.test,
                changes,
                cancel,
                &|phase, kind, message| {
                    event(
                        phase,
                        kind,
                        if kind == "build_passed" {
                            &digest
                        } else {
                            message
                        },
                    )
                },
            )?,
            _ => {
                event("test", "stage_started", "Running isolated tests");
                run_suite(&root, &self.test, cancel)?
            }
        };
        for (name, text) in &candidate {
            ensure!(
                &verified_source(&root, name)? == text,
                "Test changed the workspace"
            );
        }
        Ok((
            passed,
            Evidence {
                base,
                digest,
                report,
                test: self.test.clone(),
            },
        ))
    }
}

#[cfg(target_os = "macos")]
pub(crate) fn executable(py: bool) -> Result<PathBuf> {
    if py {
        let out = Command::new("/usr/bin/xcrun")
            .args(["-f", "python3"])
            .current_dir("/")
            .env_clear()
            .output()?;
        ensure!(
            out.status.success(),
            "Install Xcode command line tools for Python"
        );
        let bin = Path::new(std::str::from_utf8(&out.stdout)?.trim()).canonicalize()?;
        let runtime = bin
            .ancestors()
            .nth(2)
            .context("Unknown Python runtime")?
            .join("Resources/Python.app/Contents/MacOS/Python");
        return Ok(if runtime.is_file() { runtime } else { bin });
    }
    let path = std::env::var_os("PATH").context("Set PATH for the Node test runner")?;
    std::env::split_paths(&path)
        .filter(|d| d.is_absolute())
        .map(|d| d.join("node"))
        .find(|bin| bin.is_file())
        .context("Node with --test-isolation=none required")?
        .canonicalize()
        .map_err(Into::into)
}

#[cfg(target_os = "macos")]
pub(crate) fn run_suite(root: &Path, test: &str, cancel: &AtomicBool) -> Result<(bool, String)> {
    let py = language(test)? == Language::Python;
    let exe = executable(py)?;
    let (libraries, library_params) = crate::dylibs::sandbox_reads(&exe)?;
    let mut cmd = Command::new("/usr/bin/sandbox-exec");
    for (key, path) in &library_params {
        cmd.arg("-D").arg(format!("{key}={}", path.display()));
    }
    cmd.env_clear()
        .env("HOME", root)
        .env("PATH", "/usr/bin:/bin")
        .env(crate::dylibs::OPENSSL_CONF.0, crate::dylibs::OPENSSL_CONF.1)
        .current_dir(root)
        .arg("-D")
        .arg(format!("WORK={}", root.display()))
        .arg("-D")
        .arg(format!("EXE={}", exe.display()))
        .args(["-p", &format!("{}{libraries}", include_str!("test.sb"))])
        .arg(exe);
    if py {
        cmd.args([
            "-I",
            "-S",
            "-B",
            "-c",
            r#"import sys,unittest,importlib.util
class Counts(unittest.TextTestResult):
    successes=0
    def addSuccess(self,test):
        self.successes += 1
        super().addSuccess(test)
sys.path.insert(0,'.')
spec=importlib.util.spec_from_file_location('omni_tests',sys.argv[1])
module=importlib.util.module_from_spec(spec)
sys.modules[spec.name]=module
spec.loader.exec_module(module)
suite=unittest.defaultTestLoader.loadTestsFromModule(module)
result=unittest.TextTestRunner(verbosity=2,resultclass=Counts).run(suite)
print('OMNI_UNIT_PASS',result.successes)
if not result.wasSuccessful() or not result.testsRun or result.successes != result.testsRun:
    sys.exit(1)"#,
            test,
        ]);
    } else {
        cmd.args([
            "--test",
            "--test-isolation=none",
            "--test-reporter=tap",
            test,
        ]);
    }
    let (status, out, err) = provider::capture_process(cmd, "", cancel, Duration::from_secs(30))?;
    let stdout = String::from_utf8_lossy(&out);
    let marker = if py { "OMNI_UNIT_PASS " } else { "# pass " };
    let count = stdout
        .lines()
        .rev()
        .find_map(|s| s.strip_prefix(marker)?.parse::<u32>().ok())
        .unwrap_or(0);
    let passed = status.success()
        && count > 0
        && (py
            || ["# fail 0", "# skipped 0", "# cancelled 0", "# todo 0"]
                .iter()
                .all(|m| stdout.lines().any(|l| l == *m)));
    let log = format!("{}{}", String::from_utf8_lossy(&err), stdout)
        .replace(&root.display().to_string(), "<workspace>");
    context::check_text(&log)?;
    let report = format!(
        "{test} | {status} | passed count {count}\n{}",
        log.chars()
            .filter(|c| !c.is_control() || *c == '\n')
            .take(4000)
            .collect::<String>()
    );
    Ok((passed, report))
}

#[cfg(not(target_os = "macos"))]
fn run_suite(_: &Path, _: &str, _: &AtomicBool) -> Result<(bool, String)> {
    bail!("No supported test sandbox")
}

#[cfg(all(test, target_os = "macos"))]
mod tests {
    use super::*;

    #[test]
    fn reject_unauthorized_destinations_and_test_edits() {
        let mut team = crate::default_team();
        team[1].permission = "edit".into();
        team[1].scope = "price.py".into();
        for path in [
            "price.py",
            "PRICE.PY",
            "../tests.py",
            "/tmp/test.py",
            ".git/hooks.py",
            "test.js",
        ] {
            assert!(
                validate_mode(&team, Some(path), false, false).is_err(),
                "{path}"
            );
        }
        for (test, dry, paid) in [
            (None, false, false),
            (Some("test.py"), true, false),
            (Some("test.py"), false, true),
        ] {
            assert!(validate_mode(&team, test, dry, paid).is_err());
        }
        for path in ["test.py", "../price.py", "/tmp/price.py", "price.PY"] {
            let result = serde_json::json!({"path":path,"content":"return 3"}).to_string();
            assert!(edits(&team, &HashMap::from([("Backend".into(), result)])).is_err());
        }
    }

    #[test]
    fn python_runs_in_a_clean_workspace_without_host_file_or_network_access() {
        let outside = tempfile::NamedTempFile::new().unwrap();
        let test = format!(
            r#"import os, unittest, socket
from price import total
class Checks(unittest.TestCase):
    def test_total(self):
        self.assertEqual(total, 5)
    def test_boundary(self):
        with self.assertRaises(PermissionError):
            open({:?}, 'rb')
        with self.assertRaises(PermissionError):
            open('price.py','w')
        with self.assertRaises(OSError):
            socket.socket().bind(('127.0.0.1',0))
        self.assertNotIn('OPENAI_API_KEY',os.environ)
        self.assertFalse(os.path.exists('.git'))
"#,
            outside.path()
        );
        let ws = Workspace {
            pending: HashSet::new(),
            base: Files::from([
                ("test_price.py".into(), test),
                ("price.py".into(), "total=0".into()),
            ]),
            test: "test_price.py".into(),
        };
        let flag = AtomicBool::new(false);
        let mut changes = Files::from([("price.py".into(), "total=3".into())]);
        let (ok, failed) = ws.check(&changes, &flag).unwrap();
        assert!(!ok && failed.report.contains("3 != 5"), "{}", failed.report);
        changes.insert("price.py".into(), "total=5".into());
        let (ok, proof) = ws.check(&changes, &flag).unwrap();
        assert!(ok, "{}", proof.report);
        assert!(proof.verify(&changes, "test_price.py").is_ok());
        assert!(failed.report.contains("passed count 1"));
        assert!(
            failed
                .verify(
                    &Files::from([("price.py".into(), "total=3".into())]),
                    "test_price.py"
                )
                .is_err()
        );
        changes.insert("price.py".into(), "total=7".into());
        assert!(proof.verify(&changes, "test_price.py").is_err());
    }

    #[test]
    fn empty_and_skipped_suites_are_not_approvals() {
        let dir = tempfile::tempdir().unwrap();
        let root = dir.path().canonicalize().unwrap();
        for body in [
            "",
            "import unittest\nclass T(unittest.TestCase):\n @unittest.skip('unavailable')\n def test_skip(self): pass\n",
        ] {
            fs::write(root.join("test_empty.py"), body).unwrap();
            assert!(
                !run_suite(&root, "test_empty.py", &AtomicBool::new(false))
                    .unwrap()
                    .0
            );
        }
    }

    #[test]
    fn node_runs_real_assertions_without_project_writes() {
        let ws = Workspace {
            pending: HashSet::new(),
            base: Files::from([
                (
                    "test.cjs".into(),
                    r#"require('node:test')('calc',()=>{
const assert=require('node:assert/strict');
assert.equal(require('./calc.cjs'),42);
assert.throws(()=>require('node:fs').writeFileSync('test.cjs',''));
});"#
                        .into(),
                ),
                ("calc.cjs".into(), "module.exports=1".into()),
            ]),
            test: "test.cjs".into(),
        };
        let flag = AtomicBool::new(false);
        assert!(!ws.check(&Files::new(), &flag).unwrap().0);
        let (ok, proof) = ws
            .check(
                &Files::from([("calc.cjs".into(), "module.exports=42".into())]),
                &flag,
            )
            .unwrap();
        assert!(ok, "{}", proof.report);
    }
}

#[cfg(all(test, target_os = "macos"))]
mod compiled_tests {
    use super::*;

    #[test]
    fn creation_and_edit_sets_cannot_be_interchanged_or_omitted() {
        let mut team = crate::default_team();
        team[1].permission = "edit".into();
        team[1].scope = "src/lib.rs".into();
        team[1].create_files = vec!["src/items.rs".into()];
        let check = |paths: &[&str]| {
            let files = paths
                .iter()
                .map(|p| serde_json::json!({"path":p,"content":"// new"}))
                .collect::<Vec<_>>();
            edits(
                &team,
                &HashMap::from([(
                    "Backend".into(),
                    serde_json::json!({"files":files}).to_string(),
                )]),
            )
        };
        assert!(check(&["src/lib.rs", "src/items.rs"]).is_ok());
        for batch in [
            vec!["src/lib.rs"],
            vec!["src/items.rs", "src/items.rs"],
            vec!["src/lib.rs", "src/items.rs", "tests/pay.rs"],
        ] {
            assert!(check(&batch).is_err());
        }
        let base = Files::from([
            ("src/lib.rs".into(), ABSENT.into()),
            ("src/items.rs".into(), hash("old")),
        ]);
        assert!(check_creation_grants(&team, &base).is_err());
    }

    #[test]
    fn offline_locked_rust_dependency_uses_the_local_cache() {
        // itoa is already present in Core's own locked serde_json dependency tree.
        let lock = include_str!("../Cargo.lock");
        let package = lock
            .split("[[package]]")
            .find(|p| p.contains("name = \"itoa\""))
            .unwrap();
        let manifest = "[package]\nname='formatkit'\nversion='0.1.0'\nedition='2021'\n[dependencies]\nitoa='1'\n";
        let locked = format!(
            "version = 4\n[[package]]\nname = \"formatkit\"\nversion = \"0.1.0\"\ndependencies = [\"itoa\"]\n[[package]]{package}"
        );
        let ws = Workspace {
            test: "tests/format.rs".into(),
            pending: HashSet::new(),
            base: Files::from([
                ("Cargo.toml".into(), manifest.into()),
                ("Cargo.lock".into(), locked),
                ("src/lib.rs".into(), "// old".into()),
                (
                    "tests/format.rs".into(),
                    "#[test]fn format(){assert_eq!(formatkit::digits(),\"42\")}".into(),
                ),
            ]),
        };
        let (ok, proof) = ws
            .check(
                &Files::from([(
                    "src/lib.rs".into(),
                    "pub fn digits()->String {itoa::Buffer::new().format(42).to_owned()}".into(),
                )]),
                &AtomicBool::new(false),
            )
            .unwrap();
        assert!(ok, "{}", proof.report);
    }

    #[test]
    fn compile_two_modules_and_a_new_file_with_cargo() {
        let w = Workspace {
            test: "tests/math.rs".into(),
            base: Files::from([
                (
                    "Cargo.toml".into(),
                    "[package]\nname='mathkit'\nversion='0.1.0'\nedition='2021'\n".into(),
                ),
                (
                    "tests/math.rs".into(),
                    "#[test] fn cost(){assert_eq!(mathkit::sum(2,3),5);}".into(),
                ),
                ("src/lib.rs".into(), "// original\n".into()),
                ("src/math.rs".into(), "// original\n".into()),
            ]),
            pending: HashSet::from(["src/math/add.rs".into()]),
        };
        let mut changes = Files::from([
            ("src/lib.rs".into(), "mod math; pub use math::sum;".into()),
            ("src/math.rs".into(), "mod add; pub use add::sum;".into()),
            (
                "src/math/add.rs".into(),
                "pub fn sum(a:i32,b:i32)->i32{a+b}".into(),
            ),
        ]);
        let (ok, proof) = w.check(&changes, &AtomicBool::new(false)).unwrap();
        assert!(ok, "{}", proof.report);
        proof.verify(&changes, &w.test).unwrap();
        changes.insert("src/math/add.rs".into(), "pub fn sum() {missing();}".into());
        let (ok, proof) = w.check(&changes, &AtomicBool::new(false)).unwrap();
        assert!(!ok && proof.report.contains("missing"), "{}", proof.report);
    }

    #[test]
    fn typescript_compiles_new_modules_then_runs_node_tests() {
        let w=Workspace {
            test:"tests/math.test.ts".into(),
            base:Files::from([
                ("tsconfig.json".into(),r#"{"compilerOptions":{"module":"NodeNext","target":"ES2022","strict":true,"skipLibCheck":true},"include":["src","tests"]}"#.into()),
                ("tests/math.test.ts".into(),r#"import {test} from 'node:test'; import {equal} from 'node:assert/strict'; import {sum} from '../src/main.js'; test("sum",()=>equal(sum(2,3),5));"#.into()),
                ("src/main.ts".into(),"// original".into()),
            ]),
            pending:HashSet::from(["src/internal/sum.ts".into()])
        };
        let mut changes = Files::from([
            (
                "src/main.ts".into(),
                "export {sum} from './internal/sum.js'".into(),
            ),
            (
                "src/internal/sum.ts".into(),
                "export function sum(a:number,b:number):number{return a+b}".into(),
            ),
        ]);
        let (ok, proof) = w.check(&changes, &AtomicBool::new(false)).unwrap();
        assert!(ok, "{}", proof.report);
        proof.verify(&changes, &w.test).unwrap();
        changes.insert(
            "src/internal/sum.ts".into(),
            "export function sum(a:number,b:number):number{return 'bad'}".into(),
        );
        let (ok, proof) = w.check(&changes, &AtomicBool::new(false)).unwrap();
        assert!(!ok && proof.report.contains("TS2322"), "{}", proof.report);
    }
}

#[cfg(all(test, target_os = "macos"))]
#[test]
fn rebuild_recorded_cli_batches_and_bind_each_build_to_its_tested_sources() {
    use serde_json::Value;
    for (fixture, test, file_count, passed) in [
        ("modules/rust", "tests/order.rs", 3, 3),
        ("modules/typescript", "tests/order.test.ts", 3, 3),
        ("coordinate", "tests/checkout.test.ts", 4, 5),
    ] {
        let dir = Path::new(env!("CARGO_MANIFEST_DIR"))
            .join("examples")
            .join(fixture);
        let root = dir.join("project");
        let team: Vec<Agent> =
            serde_json::from_slice(&fs::read(dir.join("team.json")).unwrap()).unwrap();
        crate::validate_team(&team).unwrap();
        validate_mode(&team, Some(test), false, false).unwrap();
        let events: Vec<Value> =
            serde_json::from_slice(&fs::read(dir.join("activity.json")).unwrap()).unwrap();
        let proposals = events
            .iter()
            .filter(|e| e["kind"] == "proposal")
            .map(|e| {
                (
                    e["agent"].as_str().unwrap().to_owned(),
                    e["message"].as_str().unwrap().to_owned(),
                )
            })
            .collect();
        let changes = edits(&team, &proposals).unwrap();
        assert_eq!(changes.len(), file_count);
        if fixture == "coordinate" {
            let mut replay = crate::graph::Replay::default();
            for event in &events {
                let field = |k: &str| event[k].as_str().unwrap();
                replay
                    .record(
                        &team,
                        field("phase"),
                        field("agent"),
                        field("kind"),
                        field("message"),
                    )
                    .unwrap();
            }
            replay.verify(&changes).unwrap();
            let recorded: Value =
                serde_json::from_slice(&fs::read(dir.join("graph.json")).unwrap()).unwrap();
            assert_eq!(
                replay.view(recorded["id"].as_i64().unwrap(), "awaiting_human"),
                recorded
            );
        }
        let context = team
            .iter()
            .map(|a| (a.name.as_str(), inputs(&root, a).unwrap()))
            .collect();
        let ws = Workspace::snapshot(&root, &context, test).unwrap();
        let (ok, proof) = ws.check(&changes, &AtomicBool::new(false)).unwrap();
        assert!(ok, "{fixture}: {}", proof.report);
        assert!(proof.report.contains(&format!("passed count {passed}")));
        proof.verify(&changes, test).unwrap();
        assert_eq!(
            events.iter().find(|e| e["kind"] == "build_passed").unwrap()["message"],
            proof.digest
        );
        check_creation_grants(&team, &proof.base).unwrap();
        assert!(absent(&root, &team[1].create_files[0]).unwrap());
    }
}

#[cfg(test)]
mod worker_limits;
