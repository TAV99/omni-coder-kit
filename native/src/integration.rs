//! Checkout integration requires a terminal. Local branch delivery can also use a Core-owned macOS dialog.
mod github;
pub use github::{github, tracking::github_refresh};
pub(crate) mod shipping;
use crate::{
    client::private_dir,
    store::{self, Job},
    workspace::{ABSENT, Files, absent, hash, verified_source as original},
};
use anyhow::{Context, Result, ensure};
use rusqlite::{Connection, OpenFlags, OptionalExtension, TransactionBehavior, params};
pub use shipping::commit_branch;
use std::{
    fs::File,
    io::{self, IsTerminal, Read, Write},
    path::{Path, PathBuf},
};

use serde_json::{Value, json};
struct Candidate {
    project: PathBuf,
    changes: Files,
    before: Files,
    base: Files,
    digest: String,
    report: String,
    test: String,
    tested_digest: String,
}

fn load(db: &Connection, id: i64) -> Result<Candidate> {
    let (raw,output):(String,String)=db.query_row(
        "SELECT job,output FROM runs WHERE id=?1 AND status='awaiting_human' AND phase='accept'",
        [id],|row| Ok((row.get(0)?,row.get(1)?))).context("Run is not awaiting approval")?;
    let job: Job = serde_json::from_str(&raw)?;
    ensure!(
        job.test.is_some() && !job.rehearsal,
        "This run has no tested candidate. Use a reviewed develop or coordinate run"
    );
    let (reviewed, proof, mut changes) = store::reviewed_output(db, id)?;
    ensure!(reviewed == output, "Reviewed result changed");
    let evidence = proof.context("Missing test evidence")?;
    ensure!(
        job.project.canonicalize()? == job.project,
        "Project path changed"
    );
    let mut before = Files::new();
    for (name, digest) in &evidence.base {
        if digest == ABSENT {
            ensure!(
                changes.contains_key(name) && absent(&job.project, name)?,
                "New file destination is occupied: {name}"
            );
            continue;
        }
        let text = original(&job.project, name)?;
        ensure!(
            hash(&text) == *digest,
            "Stale workspace: {name} changed. Start a fresh run."
        );
        if changes.contains_key(name) {
            before.insert(name.clone(), text);
        }
    }
    for config in crate::workspace::configs(&evidence.test) {
        ensure!(
            evidence.base.contains_key(*config) || absent(&job.project, config)?,
            "Build configuration changed: {config}"
        );
    }
    changes.retain(|name, text| before.get(name) != Some(text));
    ensure!(!changes.is_empty(), "No changes to integrate");
    let digest = hash(serde_json::to_vec(&(id, &raw, &evidence, &output))?);
    Ok(Candidate {
        project: job.project,
        changes,
        before,
        base: evidence.base,
        digest,
        report: evidence.report,
        test: evidence.test,
        tested_digest: evidence.digest,
    })
}

pub(crate) fn connect(home: &Path, write: bool) -> Result<Connection> {
    private_dir(home)?;
    let mode = if write {
        OpenFlags::SQLITE_OPEN_READ_WRITE
    } else {
        OpenFlags::SQLITE_OPEN_READ_ONLY
    };
    Ok(Connection::open_with_flags(
        home.join("core.sqlite3"),
        mode | OpenFlags::SQLITE_OPEN_NOFOLLOW,
    )?)
}

// Escape terminal controls and bidi formatting in both model and project text.
pub(crate) fn visible(text: &str) -> String {
    let mut out = String::new();
    for c in text.chars() {
        match c {
            '\n' => out.push(c),
            '\\' => out.push_str("\\\\"),
            c if c.is_control()
                || matches!(c,'\u{061c}'|'\u{200b}'..='\u{200f}'|'\u{2028}'..='\u{202e}'|'\u{2060}'..='\u{206f}'|'\u{feff}') =>
            {
                out.extend(c.escape_unicode())
            }
            _ => out.push(c),
        }
    }
    out
}

pub(crate) fn unified(name: &str, old: Option<&String>, text: &str) -> String {
    let left = old.map_or_else(|| "/dev/null".to_string(), |_| format!("a/{name}"));
    similar::TextDiff::configure()
        .timeout(std::time::Duration::from_millis(500))
        .diff_lines(old.map(String::as_str).unwrap_or(""), text)
        .unified_diff()
        .header(&left, &format!("b/{name}"))
        .to_string()
}

fn selected(db: &Connection, id: i64) -> Result<Option<String>> {
    Ok(db.query_row(
        "SELECT message FROM events WHERE run_id=?1 AND phase='accept' AND agent='Human' AND kind='candidate_accepted'",
        [id], |row| row.get(0)).optional()?)
}

// Keep selection, export and terminal integration separate. Revalidate the
// original project and review evidence on every request, including after restart.
fn ship_view(db: &Connection, id: i64) -> Result<(Value, Option<Candidate>)> {
    let (status, raw): (String, String) =
        db.query_row("SELECT status, job FROM runs WHERE id=?1", [id], |r| {
            Ok((r.get(0)?, r.get(1)?))
        })?;
    let job: Job = serde_json::from_str(&raw)?;
    let inactive = |state: &str| {
        (
            json!({"id":id,"status":status,"state":state,"can_export":false}),
            None,
        )
    };
    match status.as_str() {
        "integrated" | "rejected" => return Ok(inactive(&status)),
        "awaiting_human" if job.test.is_some() && !job.rehearsal => (),
        _ => return Ok(inactive("unavailable")),
    }
    let Ok(c) = load(db, id) else {
        return Ok(inactive("stale"));
    };
    let state = match selected(db, id)? {
        None => "pending_decision",
        Some(digest) if digest == c.digest => "ready",
        Some(_) => return Ok(inactive("stale")),
    };
    let ready = state == "ready";
    let view = json!({
        "id":id,"status":status,"state":state,"can_export":ready,
        "digest":c.digest,"tested_digest":c.tested_digest,"test":c.test,"file_count":c.changes.len()
    });
    Ok((view, ready.then_some(c)))
}

pub(crate) fn inspect(db: &Connection, id: i64, method: &str, params: &Value) -> Result<Value> {
    if matches!(method, "v1.github_status" | "v1.github_tracking") {
        ensure!(
            params.as_object().is_some_and(|p| p.len() == 1),
            "Expected only a run ID"
        );
        return if method == "v1.github_tracking" {
            github::tracking::cached(db, id)
        } else {
            github::status(db, id)
        };
    }
    if method == "v1.ship" {
        ensure!(
            params.as_object().is_some_and(|p| p.len() == 1),
            "Expected only a run ID"
        );
        return Ok(ship_view(db, id)?.0);
    }
    if method == "v1.integration_status" {
        let status: String =
            db.query_row("SELECT status FROM runs WHERE id=?1", [id], |r| r.get(0))?;
        let valid = status == "awaiting_human" && load(db, id).is_ok();
        return Ok(json!({"id":id,"status":status,"can_preview":valid,"requires_terminal":true}));
    }
    let c = load(db, id)?;
    if method == "v1.changes" {
        return Ok(
            json!({"id":id,"digest":c.digest,"files":c.changes.keys().map(|path|json!({"path":path,"created":!c.before.contains_key(path)})).collect::<Vec<_>>()}),
        );
    }
    ensure!(
        params["digest"] == c.digest,
        "Missing or stale candidate digest"
    );
    if matches!(method, "v1.export_patch" | "v1.ship_draft") {
        ensure!(
            params.as_object().is_some_and(|p| p.len() == 2)
                && selected(db, id)?.as_ref() == Some(&c.digest),
            "Select the reviewed candidate before requesting a draft or export"
        );
    }
    if method == "v1.ship_draft" {
        return Ok(shipping::draft(id, &c));
    }
    if method == "v1.evidence" {
        let (_, proof, _) = store::reviewed_output(db, id)?;
        return Ok(json!({"id":id,"digest":c.digest,"evidence":proof}));
    }
    let mut patch = String::new();
    for (path, text) in &c.changes {
        let old = c.before.get(path);
        if method == "v1.diff" {
            if params["path"] == *path {
                return Ok(
                    json!({"id":id,"digest":c.digest,"path":path,"diff":unified(path,old,text)}),
                );
            }
            continue;
        }
        patch.push_str(&format!("diff --git a/{path} b/{path}\n"));
        if old.is_none() {
            patch.push_str("new file mode 100644\n");
        }
        patch.push_str(&unified(path, old, text));
    }
    if method == "v1.export_patch" {
        return Ok(json!({"id":id,"digest":c.digest,"patch_sha256":hash(&patch),"patch":patch}));
    }
    ensure!(method == "v1.patch", "Path is not a reviewed change");
    Ok(json!({"id":id,"digest":c.digest,"patch":patch}))
}

fn preview(home: &Path, id: i64) -> Result<String> {
    let mut db = connect(home, false)?;
    let tx = db.transaction()?;
    let candidate = load(&tx, id)?;
    println!(
        "Run {id} · {:?}\n{}\n",
        candidate.project,
        visible(&candidate.report)
    );
    for (name, text) in &candidate.changes {
        let old = candidate.before.get(name);
        let unified = unified(name, old, text);
        println!("{}", visible(&unified));
    }
    println!("Reviewed SHA-256 {}", candidate.digest);
    Ok(candidate.digest)
}

pub fn changes(home: &Path, id: i64) -> Result<()> {
    preview(home, id).map(|_| ())
}

pub fn integrate(home: &Path, id: i64) -> Result<()> {
    ensure!(
        io::stdin().is_terminal() && io::stdout().is_terminal(),
        "Integration requires human confirmation on a terminal"
    );
    let digest = preview(home, id)?;
    let mut nonce = [0u8; 4];
    File::open("/dev/urandom")?.read_exact(&mut nonce)?;
    let code = format!(
        "APPLY {id} {} {:08x}",
        &digest[..12],
        u32::from_be_bytes(nonce)
    );
    print!("To update the files shown above, type {code}\nAny other input cancels. > ");
    io::stdout().flush()?;
    let mut line = String::new();
    io::stdin().read_line(&mut line)?;
    ensure!(line.trim_end() == code, "Cancelled. No files changed.");
    apply(&mut connect(home, true)?, id, &digest)?;
    println!("Integrated run {id}. No Git operation performed.");
    Ok(())
}

#[cfg(target_os = "macos")]
fn apply(db: &mut Connection, id: i64, digest: &str) -> Result<()> {
    let tx = db.transaction_with_behavior(TransactionBehavior::Immediate)?;
    let c = load(&tx, id)?;
    ensure!(c.digest == digest, "Approval is stale");
    let active:bool=tx.query_row(
        "SELECT EXISTS(SELECT 1 FROM runs WHERE project=?1 AND status IN ('running','paused','cancelling'))",
        [c.project.to_str().context("Invalid path")?],|r|r.get(0))?;
    ensure!(!active, "Project is active");
    let mut directories = swap::Directories::default();
    let mut staged = Vec::new();
    for (name, text) in &c.changes {
        if !c.before.contains_key(name) {
            directories.prepare(&c.project, name)?;
        }
        staged.push(swap::Staged::new(
            &c.project.join(name),
            c.before.get(name).map(String::as_str),
            text,
        )?);
    }
    for entry in &mut staged {
        entry.install()?;
    }
    for (name, old) in &c.base {
        let current = original(&c.project, name)?;
        ensure!(
            if let Some(text) = c.changes.get(name) {
                text == &current
            } else {
                hash(&current) == *old
            },
            "Concurrent edit detected: {name}"
        );
    }
    tx.execute(
        "UPDATE runs SET status='integrated',phase='integrate' WHERE id=?1",
        [id],
    )?;
    tx.execute("INSERT INTO events(run_id,phase,agent,kind,message) VALUES(?1,'integrate','Human','integrated',?2)",params![id,digest])?;
    tx.commit()?;
    directories.committed = true;
    for entry in &mut staged {
        entry.committed = true;
    }
    Ok(())
}

#[cfg(not(target_os = "macos"))]
fn apply(_: &mut Connection, _: i64, _: &str) -> Result<()> {
    anyhow::bail!("Integration requires macOS")
}

#[cfg(target_os = "macos")]
mod swap {
    use super::*;
    use std::{
        ffi::CString,
        fs::{OpenOptions, Permissions},
        os::{
            fd::{AsRawFd, FromRawFd},
            unix::{
                ffi::OsStrExt,
                fs::{MetadataExt, OpenOptionsExt, PermissionsExt},
            },
        },
    };

    // Create missing module directories only after consent. Pin each parent
    // while walking it and undo only empty directories created by this transaction.
    #[derive(Default)]
    pub(super) struct Directories {
        made: Vec<(File, CString, u64)>,
        pub committed: bool,
    }
    impl Directories {
        pub fn prepare(&mut self, root: &Path, relative: &str) -> Result<()> {
            let mut parent = OpenOptions::new()
                .read(true)
                .custom_flags(libc::O_DIRECTORY | libc::O_NOFOLLOW_ANY)
                .open(root)?;
            let flags = libc::O_RDONLY | libc::O_DIRECTORY;
            for part in Path::new(relative).parent().context("Missing parent")? {
                let name = CString::new(part.as_bytes())?;
                match open(&parent, &name, flags) {
                    Ok(dir) => parent = dir,
                    Err(e)
                        if e.downcast_ref::<io::Error>()
                            .is_some_and(|err| err.kind() == io::ErrorKind::NotFound) =>
                    {
                        // SAFETY: one validated component under a pinned directory.
                        if unsafe { libc::mkdirat(parent.as_raw_fd(), name.as_ptr(), 0o700) } != 0 {
                            return Err(io::Error::last_os_error().into());
                        }
                        let child = open(&parent, &name, flags)?;
                        self.made.push((parent, name, child.metadata()?.ino()));
                        parent = child;
                    }
                    Err(e) => return Err(e),
                }
            }
            Ok(())
        }
    }
    impl Drop for Directories {
        fn drop(&mut self) {
            if self.committed {
                return;
            }
            for (parent, name, ino) in self.made.iter().rev() {
                if let Ok(child) = open(parent, name, libc::O_RDONLY | libc::O_DIRECTORY)
                    && child.metadata().is_ok_and(|m| m.ino() == *ino)
                {
                    // SAFETY: AT_REMOVEDIR cannot remove non-empty directories.
                    unsafe {
                        libc::unlinkat(parent.as_raw_fd(), name.as_ptr(), libc::AT_REMOVEDIR);
                    }
                }
            }
        }
    }

    // All operations are relative to a pinned parent directory. The old file
    // stays in the adjacent temporary slot until all swaps and SQLite commit.
    pub(super) struct Staged {
        dir: File,
        name: CString,
        slot: CString,
        old: String,
        new: String,
        installed: bool,
        pub committed: bool,
    }
    impl Staged {
        pub fn new(path: &Path, old: Option<&str>, new: &str) -> Result<Self> {
            let dir = OpenOptions::new()
                .read(true)
                .custom_flags(libc::O_DIRECTORY | libc::O_NOFOLLOW_ANY)
                .open(path.parent().context("Parent missing")?)?;
            let name = CString::new(path.file_name().context("Name missing")?.as_bytes())?;
            let mut random = [0u8; 16];
            File::open("/dev/urandom")?.read_exact(&mut random)?;
            let slot = CString::new(format!(".omni-{:032x}", u128::from_be_bytes(random)))?;
            let mode = if old.is_some() {
                let meta = open(&dir, &name, libc::O_RDONLY)?.metadata()?;
                ensure!(
                    meta.is_file() && meta.nlink() == 1 && meta.mode() & 0o7000 == 0,
                    "Unsupported destination"
                );
                meta.mode() & 0o777
            } else {
                0o600
            };
            let mut file = open(&dir, &slot, libc::O_WRONLY | libc::O_CREAT | libc::O_EXCL)?;
            let stage = Self {
                dir,
                name,
                slot,
                old: old.map(hash).unwrap_or_default(),
                new: hash(new),
                installed: false,
                committed: false,
            };
            file.write_all(new.as_bytes())?;
            file.set_permissions(Permissions::from_mode(mode))?;
            file.sync_all()?;
            Ok(stage)
        }
        fn matches(&self, name: &CString, digest: &str) -> bool {
            let Ok(file) = open(&self.dir, name, libc::O_RDONLY) else {
                return false;
            };
            let Ok(meta) = file.metadata() else {
                return false;
            };
            let mut bytes = Vec::new();
            meta.is_file()
                && meta.nlink() == 1
                && file.take(32769).read_to_end(&mut bytes).is_ok()
                && hash(bytes) == digest
        }
        fn swap(&self) -> Result<()> {
            let fd = self.dir.as_raw_fd();
            // SAFETY: both names are valid single components and dir lives through the call.
            if unsafe {
                libc::renameatx_np(
                    fd,
                    self.slot.as_ptr(),
                    fd,
                    self.name.as_ptr(),
                    libc::RENAME_SWAP,
                )
            } != 0
            {
                return Err(io::Error::last_os_error().into());
            }
            Ok(())
        }
        fn move_exclusive(&self, src: &CString, dest: &CString) -> Result<()> {
            let fd = self.dir.as_raw_fd();
            // SAFETY: both paths are single components relative to the live directory fd.
            if unsafe { libc::renameatx_np(fd, src.as_ptr(), fd, dest.as_ptr(), libc::RENAME_EXCL) }
                != 0
            {
                return Err(io::Error::last_os_error().into());
            }
            Ok(())
        }
        pub fn install(&mut self) -> Result<()> {
            if self.old.is_empty() {
                ensure!(
                    self.matches(&self.slot, &self.new),
                    "Staged content changed"
                );
                self.move_exclusive(&self.slot, &self.name)?;
                self.installed = true;
                return Ok(());
            }
            ensure!(
                self.matches(&self.name, &self.old) && self.matches(&self.slot, &self.new),
                "File changed before integration"
            );
            self.swap()?;
            self.installed = true;
            ensure!(
                self.matches(&self.slot, &self.old),
                "Concurrent edit detected"
            );
            Ok(())
        }
    }
    fn open(dir: &File, name: &CString, flags: i32) -> Result<File> {
        // SAFETY: openat receives a valid fd and nul-terminated component.
        let fd = unsafe {
            libc::openat(
                dir.as_raw_fd(),
                name.as_ptr(),
                flags | libc::O_NOFOLLOW | libc::O_CLOEXEC | libc::O_NONBLOCK,
                0o600i32,
            )
        };
        if fd < 0 {
            return Err(io::Error::last_os_error().into());
        }
        // SAFETY: the fresh descriptor is owned exclusively by this File.
        Ok(unsafe { File::from_raw_fd(fd) })
    }
    impl Drop for Staged {
        fn drop(&mut self) {
            if self.installed && self.old.is_empty() {
                if self.committed {
                    return;
                }
                if !self.matches(&self.name, &self.new)
                    || self.move_exclusive(&self.name, &self.slot).is_err()
                {
                    eprintln!("External change during rollback, retained {:?}", self.name);
                    return;
                }
                if !self.matches(&self.slot, &self.new) {
                    eprintln!("External change during rollback, retained {:?}", self.slot);
                    return;
                }
                self.installed = false;
            }
            if self.installed
                && !self.committed
                && (!self.matches(&self.name, &self.new) || self.swap().is_err())
            {
                eprintln!(
                    "Concurrent change or rollback failure. Retained original at {:?}",
                    self.slot
                );
                return;
            }
            if self.installed
                && !self.matches(
                    &self.slot,
                    if self.committed { &self.old } else { &self.new },
                )
            {
                eprintln!("Temporary file changed, retained {:?}", self.slot);
                return;
            }
            // SAFETY: unlink only the adjacent slot created by this operation.
            if unsafe { libc::unlinkat(self.dir.as_raw_fd(), self.slot.as_ptr(), 0) } != 0 {
                eprintln!("Could not remove temporary file {:?}", self.slot);
            }
        }
    }
}

#[cfg(all(test, target_os = "macos"))]
mod tests {
    use super::*;
    use crate::{
        default_team,
        store::{Started, Store},
        workspace::Workspace,
    };
    use serde_json::json;
    use std::{collections::HashMap, fs, os::unix::fs::symlink, sync::atomic::AtomicBool};

    // Synthetic local fixture. This exercises the file transaction independently
    // of the interactive human-only entry point.
    pub(super) fn fixture(home: &Path, include_pass: bool) -> (Store, PathBuf) {
        let mut store = Store::open(home).unwrap();
        let project = home.join("demo");
        fs::create_dir(&project).unwrap();
        let test = "test_value.py";
        let old = "x=0\n";
        let new = "from pkg.internal.add import x\n";
        fs::write(project.join("value.py"), old).unwrap();
        fs::write(project.join(test),"import unittest,value\nclass Demo(unittest.TestCase):\n def test_ok(self): self.assertEqual(value.x,2)\n").unwrap();
        let mut team = default_team();
        team.remove(2);
        team[1].permission = "edit".into();
        team[1].scope = "value.py".into();
        team[1].create_files = vec!["pkg/internal/add.py".into()];
        let job = Job {
            interactive: false,
            interactive_questions: false,
            worker_questions: false,
            execution_policy: None,
            structural_replans: false,
            lead_notes: Vec::new(),
            local_tools: false,
            manual_recovery: false,
            project: project.clone(),
            team,
            goal: "test".into(),
            key: "id".into(),
            test: Some(test.into()),
            rehearsal: false,
            coordinated: false,
            allow_paid: false,
            parent: None,
            share_handoff: false,
        };
        let Started::New(_) = store.start(job, true).unwrap() else {
            panic!()
        };
        let proposal = json!({"files":[{"path":"value.py","content":new},{"path":"pkg/internal/add.py","content":"x=2\n"}]}).to_string();
        store
            .update(1, "plan", "Backend", "assignment", "fix")
            .unwrap();
        store
            .update(1, "cook", "Backend", "proposal", &proposal)
            .unwrap();
        if include_pass {
            let sources = HashMap::from([(
                "Backend",
                json!({"source":{"value.py":old},"create_files":["pkg/internal/add.py"]})
                    .to_string(),
            )]);
            let ws = Workspace::snapshot(&project, &sources, test).unwrap();
            let (ok, proof) = ws
                .check(
                    &Files::from([
                        ("value.py".into(), new.into()),
                        ("pkg/internal/add.py".into(), "x=2\n".into()),
                    ]),
                    &AtomicBool::new(false),
                )
                .unwrap();
            assert!(ok, "{}", proof.report);
            store
                .update(
                    1,
                    "test",
                    "Core",
                    "tests_passed",
                    &serde_json::to_string(&proof).unwrap(),
                )
                .unwrap();
        }
        store
            .update(1, "check", "Review", "review_approved", "ok")
            .unwrap();
        store
            .update(1, "accept", "Review", "stage_started", "waiting")
            .unwrap();
        store
            .finish(
                1,
                Ok(format!(
                    "Tested changes\n\n## Backend — fix\n{proposal}\n\n## Review by Review\nok"
                )),
            )
            .unwrap();
        (store, project)
    }

    #[test]
    fn older_runs_with_duplicate_skill_names_keep_their_evidence() {
        let dir = crate::private_scratch().unwrap();
        let home = dir.path().canonicalize().unwrap();
        let (store, _) = fixture(&home, true);
        // Earlier clients could submit repeated skill names. Reproduce that
        // legacy shape without permitting the same input in a new submission.
        let db = connect(&home, true).unwrap();
        db.execute("UPDATE runs SET job=json_set(job, '$.team[0].skills', json_array('guide','guide')) WHERE id=1", []).unwrap();
        let state = store.inspect(1, "v1.ship", &json!({"id":1})).unwrap();
        assert_eq!(state["state"], "pending_decision");
    }

    #[test]
    fn missing_test_evidence_blocks_even_an_approved_review() {
        let dir = crate::private_scratch().unwrap();
        let home = dir.path().canonicalize().unwrap();
        let (store, _) = fixture(&home, false);
        assert_eq!(store.run(1).unwrap()["status"], "failed");
        assert!(preview(&home, 1).is_err());
    }

    #[test]
    fn exact_candidate_only_once_with_durable_history() {
        let dir = crate::private_scratch().unwrap();
        let home = dir.path().canonicalize().unwrap();
        let (store, project) = fixture(&home, true);
        let digest = preview(&home, 1).unwrap();
        let mut db = connect(&home, true).unwrap();
        assert!(apply(&mut db, 1, "stale").is_err());
        assert_eq!(
            fs::read_to_string(project.join("value.py")).unwrap(),
            "x=0\n"
        );
        apply(&mut db, 1, &digest).unwrap();
        assert_eq!(
            fs::read_to_string(project.join("value.py")).unwrap(),
            "from pkg.internal.add import x\n"
        );
        assert_eq!(
            fs::read_to_string(project.join("pkg/internal/add.py")).unwrap(),
            "x=2\n"
        );
        assert_eq!(store.run(1).unwrap()["status"], "integrated");
        let ship = store.inspect(1, "v1.ship", &json!({"id":1})).unwrap();
        assert_eq!(ship["state"], "integrated");
        assert_eq!(ship["can_export"], false);
        assert!(apply(&mut db, 1, &digest).is_err());
        assert_eq!(fs::read_dir(&project).unwrap().count(), 3);
    }

    #[test]
    fn stale_test_or_symlink_cannot_redirect_an_approved_change() {
        let dir = crate::private_scratch().unwrap();
        let home = dir.path().canonicalize().unwrap();
        let (_store, project) = fixture(&home, true);
        let digest = preview(&home, 1).unwrap();
        let mut db = connect(&home, true).unwrap();
        let test = project.join("test_value.py");
        let original = fs::read(&test).unwrap();
        fs::write(&test, "changed").unwrap();
        assert!(apply(&mut db, 1, &digest).is_err());
        fs::write(&test, original).unwrap();
        let dst = project.join("value.py");
        let outside = home.join("other.py");
        fs::rename(&dst, &outside).unwrap();
        symlink(&outside, &dst).unwrap();
        assert!(apply(&mut db, 1, &digest).is_err());
        assert_eq!(fs::read_to_string(outside).unwrap(), "x=0\n");
    }

    #[test]
    fn creating_a_module_never_overwrites_an_arriving_file_or_follows_links() {
        let dir = crate::private_scratch().unwrap();
        let home = dir.path().canonicalize().unwrap();
        let (_, project) = fixture(&home, true);
        let digest = preview(&home, 1).unwrap();
        let mut db = connect(&home, true).unwrap();
        fs::create_dir_all(project.join("pkg/internal")).unwrap();
        let file = project.join("pkg/internal/add.py");
        fs::write(&file, "external").unwrap();
        assert!(apply(&mut db, 1, &digest).is_err());
        assert_eq!(fs::read_to_string(&file).unwrap(), "external");
        assert_eq!(
            fs::read_to_string(project.join("value.py")).unwrap(),
            "x=0\n"
        );
        fs::rename(project.join("pkg"), home.join("outside")).unwrap();
        symlink(home.join("outside"), project.join("pkg")).unwrap();
        assert!(apply(&mut db, 1, &digest).is_err());
    }

    #[test]
    fn rollback_removes_only_own_new_files_and_empty_module_directories() {
        let dir = crate::private_scratch().unwrap();
        let home = dir.path().canonicalize().unwrap();
        let relative = "src/nested/a.ts";
        {
            let mut dirs = swap::Directories::default();
            dirs.prepare(&home, relative).unwrap();
            let mut staged = swap::Staged::new(&home.join(relative), None, "first").unwrap();
            staged.install().unwrap();
            assert_eq!(fs::read_to_string(home.join(relative)).unwrap(), "first");
            let mut second = swap::Staged::new(&home.join(relative), None, "second").unwrap();
            assert!(second.install().is_err());
            assert_eq!(fs::read_to_string(home.join(relative)).unwrap(), "first");
        }
        assert!(!home.join("src").exists());
    }

    #[test]
    fn rollback_restores_earlier_file_if_another_destination_changes() {
        let root = crate::private_scratch().unwrap();
        let dir = root.path().canonicalize().unwrap();
        let a = dir.join("a.py");
        let b = dir.join("b.py");
        fs::write(&a, "old").unwrap();
        fs::write(&b, "old").unwrap();
        {
            let mut first = swap::Staged::new(&a, Some("old"), "new").unwrap();
            let mut second = swap::Staged::new(&b, Some("old"), "new").unwrap();
            first.install().unwrap();
            fs::write(&b, "external").unwrap();
            assert!(second.install().is_err());
        }
        assert_eq!(fs::read_to_string(a).unwrap(), "old");
        assert_eq!(fs::read_to_string(b).unwrap(), "external");
    }
}

#[cfg(all(test, target_os = "macos"))]
mod git_tests;
