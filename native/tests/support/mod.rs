pub mod common;

use anyhow::{Result, ensure};
use omni_native::{Agent, client::request};
use serde_json::{Value, json};
use sha2::{Digest, Sha256};
use std::{
    fs,
    os::unix::{fs::PermissionsExt, process::CommandExt},
    path::{Path, PathBuf},
    process::{Child, Command, Stdio},
    sync::OnceLock,
    thread,
    time::{Duration, Instant},
};
use tempfile::TempDir;

const CONFIG: [&str; 3] = [".codex", ".claude", ".gemini"];

fn provider() -> &'static [u8] {
    static IMAGE: OnceLock<Vec<u8>> = OnceLock::new();
    IMAGE.get_or_init(|| {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("codex");
        assert!(
            Command::new("/usr/bin/cc")
                .args(["-DP15", "tests/fixtures/recovery.c", "-o"])
                .arg(&path)
                .status()
                .unwrap()
                .success()
        );
        // The production CLI sandbox supports live providers. Restrict the
        // doubles to stdio, string operations, process identity and time.
        let imports = Command::new("/usr/bin/nm")
            .arg("-u")
            .arg(&path)
            .output()
            .unwrap();
        assert!(imports.status.success() && !imports.stdout.is_empty());
        let allowed = "___chkstk_darwin ___snprintf_chk ___stack_chk_fail ___stack_chk_guard
            ___stderrp ___stdinp ___stdoutp _exit _fclose _fflush _fopen _fprintf _fputs _fread
            _getenv _getpid _printf _putchar _puts _sleep _sscanf _strcmp _strstr _time _usleep";
        for name in std::str::from_utf8(&imports.stdout)
            .unwrap()
            .split_whitespace()
        {
            assert!(
                allowed.split_whitespace().any(|ok| ok == name),
                "unexpected provider import {name}"
            );
        }
        fs::read(path).unwrap()
    })
}

fn tree(root: &Path) -> Vec<u8> {
    let mut hash = Sha256::new();
    let mut paths = fs::read_dir(root)
        .unwrap()
        .map(|entry| entry.unwrap().path())
        .collect::<Vec<_>>();
    paths.sort();
    for path in paths {
        let meta = fs::symlink_metadata(&path).unwrap();
        assert!(!meta.is_symlink());
        hash.update(path.file_name().unwrap().as_encoded_bytes());
        hash.update(meta.permissions().mode().to_le_bytes());
        if meta.is_dir() {
            hash.update(tree(&path))
        } else {
            hash.update(Sha256::digest(fs::read(path).unwrap()))
        }
    }
    hash.finalize().to_vec()
}

pub struct Fixture {
    dir: TempDir,
    pub home: PathBuf,
    pub team: Vec<Agent>,
    daemon: Option<Child>,
    sources: Vec<(PathBuf, Vec<u8>)>,
}

impl Fixture {
    pub fn new() -> Self {
        Self::in_dir(tempfile::tempdir().unwrap())
    }

    pub fn in_dir(dir: TempDir) -> Self {
        let home = dir.path().canonicalize().unwrap();
        fs::set_permissions(&home, fs::Permissions::from_mode(0o700)).unwrap();
        for sub in CONFIG
            .into_iter()
            .chain([".local/bin", "project", "state", "tmp"])
        {
            let path = home.join(sub);
            fs::create_dir_all(&path).unwrap();
            fs::set_permissions(path, fs::Permissions::from_mode(0o700)).unwrap();
        }
        for name in ["codex", "claude", "agy"] {
            let path = home.join(".local/bin").join(name);
            fs::write(&path, provider()).unwrap();
            fs::set_permissions(path, fs::Permissions::from_mode(0o555)).unwrap();
        }
        let node = std::env::split_paths(&std::env::var_os("PATH").unwrap())
            .filter(|d| d.is_absolute())
            .map(|d| d.join("node"))
            .find(|bin| bin.is_file())
            .expect("Node required for offline tests");
        std::os::unix::fs::symlink(node, home.join(".local/bin/node")).unwrap();
        let team = common::node_project(&home);
        Self {
            dir,
            home,
            team,
            daemon: None,
            sources: vec![],
        }
    }

    pub(super) fn preflight(&self) -> Result<()> {
        for name in ["codex", "claude", "agy"] {
            let path = self.home.join(".local/bin").join(name);
            ensure!(
                path.canonicalize()? == path
                    && path.is_file()
                    && path.metadata()?.permissions().mode() & 0o777 == 0o555
                    && fs::read(path)? == provider(),
                "unverified provider {name}"
            );
        }
        Ok(())
    }

    pub fn second_project(&self) -> PathBuf {
        let other = self.home.join("other");
        fs::create_dir(&other).unwrap();
        for name in ["a.js", "b.js", "test.js"] {
            fs::copy(self.home.join("project").join(name), other.join(name)).unwrap();
        }
        other
    }

    pub fn launch(&mut self) -> Result<()> {
        self.launch_workers(true)
    }

    pub fn launch_workers(&mut self, legacy: bool) -> Result<()> {
        self.preflight()?;
        assert!(self.daemon.is_none());
        if self.sources.is_empty() {
            for path in ["project", "other"].map(|name| self.home.join(name)) {
                if path.exists() {
                    self.sources.push((path.clone(), tree(&path)));
                }
            }
        }
        let proc = common::recovery_command(&self.home)
            .env("OMNI_LEGACY_WORKERS", if legacy { "1" } else { "0" })
            .env("PATH", self.home.join(".local/bin"))
            .env("TMPDIR", self.home.join("tmp"))
            .arg("serve")
            .process_group(0)
            .stdout(Stdio::null())
            .spawn()?;
        let pid = proc.id();
        let deadline = Instant::now() + Duration::from_secs(6);
        self.daemon = Some(proc);
        loop {
            if let Ok(health) = request(&self.home.join("state"), "health", json!({})) {
                ensure!(health["pid"] == pid, "wrong socket owner");
                assert_eq!(self.health()["pid"], pid);
                return Ok(());
            }
            ensure!(
                self.daemon.as_mut().unwrap().try_wait()?.is_none() && Instant::now() < deadline,
                "daemon not ready"
            );
            thread::sleep(Duration::from_millis(25));
        }
    }

    pub fn health(&self) -> Value {
        let health = self.cli(&["health"]);
        assert_eq!(health["protocol"], 1);
        assert!(
            health["methods"]
                .as_array()
                .unwrap()
                .contains(&json!("v1.snapshot"))
        );
        health
    }

    pub fn cli(&self, args: &[&str]) -> Value {
        self.cli_at(&self.home.join("state"), args)
    }

    fn cli_at(&self, state: &Path, args: &[&str]) -> Value {
        self.preflight().unwrap();
        let output = Command::new("/usr/bin/sandbox-exec")
            .args([
                "-p",
                r#"(version 1)(allow default)(deny network-outbound (remote ip "*:*"))"#,
                env!("CARGO_BIN_EXE_omni-core"),
            ])
            .args(args)
            .current_dir(&self.home)
            .env_clear()
            .env("HOME", &self.home)
            .env("OMNI_NATIVE_HOME", state)
            .stdin(Stdio::null())
            .output()
            .unwrap();
        assert!(
            output.status.success(),
            "{args:?} {}",
            String::from_utf8_lossy(&output.stderr)
        );
        let value = serde_json::from_slice(&output.stdout).unwrap();
        clean(&value);
        value
    }

    /// Writes a cached model catalog for one CLI, as a scan would leave it.
    /// Each entry is `id` or `id:effort,effort`.
    pub fn seed_catalog(&self, provider: &str, models: &[&str]) {
        common::seed_catalog(&self.home.join("state"), provider, models);
    }

    pub fn launches(&self, config: &str) -> usize {
        let path = self.home.join(config).join("pids");
        if path.exists() {
            fs::read_to_string(path).unwrap().lines().count()
        } else {
            0
        }
    }

    pub fn interrupt(&mut self) {
        let Some(mut daemon) = self.daemon.take() else {
            return;
        };
        let _ = daemon.kill();
        daemon.wait().unwrap();
        let deadline = Instant::now() + Duration::from_secs(6);
        for config in CONFIG {
            let path = self.home.join(config).join("pids");
            if !path.exists() {
                continue;
            }
            for line in fs::read_to_string(path).unwrap().lines() {
                let pid = line.parse::<i32>().unwrap();
                // Signal zero only checks existence. Never kill a provider
                // by a recorded PID, which could already have been recycled.
                while unsafe { libc::kill(pid, 0) } == 0 {
                    assert!(Instant::now() < deadline, "fixture child still alive");
                    thread::sleep(Duration::from_millis(30));
                }
            }
        }
    }
    // The contract runner owns the enclosing private directory and removes
    // it after Swift finishes. Never export a running service or stale inputs.
    pub fn hand_off(mut self) {
        self.interrupt();
        self.verify();
        self.dir.disable_cleanup(true);
    }

    pub fn changed_projects(&self) -> usize {
        self.sources
            .iter()
            .filter(|(path, digest)| &tree(path) != digest)
            .count()
    }
    fn verify(&self) {
        assert_eq!(self.changed_projects(), 0, "source changed");
    }
}
impl Drop for Fixture {
    fn drop(&mut self) {
        self.interrupt();
        if !thread::panicking() {
            self.verify();
        }
    }
}

pub fn ordered(events: &[Value], kinds: &[&str]) {
    let mut iter = events.iter();
    for kind in kinds {
        assert!(
            iter.any(|event| event["kind"] == *kind),
            "missing or out of order: {kind}"
        );
    }
}

pub fn count(events: &[Value], kind: &str) -> usize {
    events.iter().filter(|row| row["kind"] == kind).count()
}

fn clean(value: &Value) {
    let text = value.to_string();
    assert!(
        !text.contains("PRIVATE_FIXTURE_MARKER") && !text.contains("PRIVATE_REASONING"),
        "private fixture output"
    );
}

// A trace contains reviewed scalar fields and lists of task IDs only.
// Check shape before serialization, never dump arbitrary socket responses.
pub fn trace(expected: &str, actual: Value) {
    let expected: Value = serde_json::from_str(expected).unwrap();
    for (name, value) in actual.as_object().unwrap() {
        assert!(expected.get(name).is_some(), "unexpected trace field");
        assert!(
            !value.is_object()
                && value
                    .as_array()
                    .is_none_or(|a| a.iter().all(Value::is_string))
        );
    }
    clean(&actual);
    assert_eq!(actual, expected);
}

impl Fixture {
    pub fn try_rpc(&self, method: &str, params: Value) -> Result<Value> {
        self.preflight()?;
        if method == "start" {
            ensure!(
                params["allow_paid"] == false
                    && params["team"].as_array().is_some_and(|agents| agents
                        .iter()
                        .all(|agent| agent["connection"] == "cli")),
                "offline fixtures require CLI-only jobs"
            );
        }
        let result = request(&self.home.join("state"), method, params)?;
        clean(&result);
        Ok(result)
    }
    pub fn rpc(&self, method: &str, params: Value) -> Value {
        self.try_rpc(method, params)
            .unwrap_or_else(|e| panic!("{method}: {e}"))
    }
    pub fn get(&self, method: &str, id: i64) -> Value {
        self.rpc(method, json!({"id":id}))
    }
    pub fn job(&self, key: &str, goal: &str) -> Value {
        json!({
            "project": self.home.join("project"),
            "team": self.team,
            "key": key,
            "goal": goal,
            "test": "test.js",
            "coordinated": true,
            "interactive": true,
            "rehearsal": false,
            "allow_paid": false
        })
    }
    pub fn start(&self, job: Value) -> i64 {
        let receipt = self.rpc("start", job);
        assert_eq!(receipt["replayed"], false);
        receipt["id"].as_i64().unwrap()
    }
    pub fn wait(&self, method: &str, params: Value, ready: impl Fn(&Value) -> bool) -> Value {
        let deadline = Instant::now() + Duration::from_secs(18);
        loop {
            let v = self.rpc(method, params.clone());
            if ready(&v) {
                return v;
            }
            let run = if method == "snapshot" { &v["run"] } else { &v };
            assert!(
                Instant::now() < deadline && run["status"] != "failed",
                "{method} status {} phase {} error {}",
                run["status"],
                run["phase"],
                run["error"]
            );
            thread::sleep(Duration::from_millis(30));
        }
    }
    pub fn gate(&self, id: i64, kind: &str) -> Value {
        self.wait("snapshot", json!({"id":id}), |v| v["gate"]["kind"] == kind)["gate"].take()
    }
    pub fn approve(&self, id: i64) {
        assert_eq!(self.gate(id, "plan")["version"], 1);
        self.cli(&["approve-plan", &id.to_string(), "1"]);
    }
    pub fn status(&self, id: i64, status: &str) -> Value {
        self.wait("run", json!({"id":id}), |r| r["status"] == status)
    }
    pub fn cancel(&self, id: i64) {
        self.get("cancel", id);
        self.status(id, "cancelled");
    }
    pub fn events(&self, id: i64) -> Vec<Value> {
        let through = self.get("snapshot", id)["through_seq"].as_i64().unwrap();
        let mut after = 0;
        let mut rows = vec![];
        while after < through {
            let batch = self.rpc("events", json!({"id":id,"after":after,"through":through}));
            let batch = batch.as_array().unwrap();
            assert!((1..=8).contains(&batch.len()));
            for row in batch {
                let seq = row["seq"].as_i64().unwrap();
                assert!(seq > after && seq <= through);
                after = seq;
                rows.push(row.clone());
            }
        }
        rows
    }
    pub fn replay(&self, method: &str, params: Value) -> Value {
        let first = self.rpc(method, params.clone());
        assert_eq!(first["replayed"], false);
        let mut again = self.rpc(method, params);
        assert_eq!(again["replayed"], true);
        again["replayed"] = json!(false);
        assert_eq!(again, first);
        first
    }
}

// Compare the journal itself, including action counts, versions and evidence.
// Keep the seed separate from the copy opened by the production daemon.
pub fn journal(db: &rusqlite::Connection) -> Vec<String> {
    let mut stmt = db
        .prepare(
            "SELECT json_array(r.id,r.parent,r.key,r.job,r.status,r.phase,
        r.output,e.seq,e.agent,e.phase,e.kind,e.message,e.at)
        FROM runs r JOIN events e ON e.run_id=r.id ORDER BY e.seq",
        )
        .unwrap();
    stmt.query_map([], |r| r.get(0))
        .unwrap()
        .collect::<rusqlite::Result<_>>()
        .unwrap()
}

impl Fixture {
    pub fn db(&self) -> rusqlite::Connection {
        rusqlite::Connection::open(self.home.join("state/core.sqlite3")).unwrap()
    }

    pub fn seed(&self) -> Vec<String> {
        let db = rusqlite::Connection::open(self.home.join("seed.sqlite3")).unwrap();
        db.execute_batch(include_str!("../fixtures/v2.sql"))
            .unwrap();
        for (id, key, parent) in [(40, "old", None), (41, "retry", Some(40))] {
            let mut job = self.job(key, "sum");
            job["parent"] = json!(parent);
            db.execute(
                "INSERT INTO runs(id,key,project,job,parent,status,phase,finished)
                VALUES(?1,?2,?3,?4,?5,'cancelled','test',unixepoch())",
                rusqlite::params![
                    id,
                    key,
                    job["project"].as_str().unwrap(),
                    job.to_string(),
                    parent
                ],
            )
            .unwrap();
        }
        db.execute_batch(
            r#"
        INSERT INTO events(run_id,phase,agent,kind,message) VALUES
        (40,'plan','Human','plan_approved','{"version":2}'),
        (40,'test','Core','tests_passed','{"digest":"prior","test":"test.js"}'),
        (41,'plan','Human','plan_approved','{"version":1}'),
        (41,'test','Core','future_observation','{"state":"unrecognized"}');"#,
        )
        .unwrap();
        db.execute(
            "VACUUM INTO ?1",
            [self.home.join("state/core.sqlite3").to_str().unwrap()],
        )
        .unwrap();
        journal(&db)
    }
}

impl Fixture {
    // A one-request read-only proxy changes only discovery. CLI parsing,
    // framing, snapshot data and unknown events come from the actual binary.
    pub fn legacy_cli(&self, args: &[&str]) -> Value {
        use std::io::{BufRead, BufReader, ErrorKind, Write};
        use std::os::unix::net::UnixListener;
        let dir = tempfile::tempdir_in(&self.home).unwrap();
        fs::set_permissions(dir.path(), fs::Permissions::from_mode(0o700)).unwrap();
        let listener = UnixListener::bind(dir.path().join("core.sock")).unwrap();
        listener.set_nonblocking(true).unwrap();
        thread::scope(|scope| {
            scope.spawn(|| {
                let timeout = Duration::from_secs(4);
                let deadline = Instant::now() + timeout;
                let mut socket = loop {
                    match listener.accept() {
                        Ok((socket, _)) => break socket,
                        Err(e)
                            if e.kind() == ErrorKind::WouldBlock && Instant::now() < deadline =>
                        {
                            thread::sleep(Duration::from_millis(10));
                        }
                        Err(e) => panic!("legacy socket: {e}"),
                    }
                };
                socket.set_nonblocking(false).unwrap();
                socket.set_read_timeout(Some(timeout)).unwrap();
                socket.set_write_timeout(Some(timeout)).unwrap();
                let mut line = String::new();
                BufReader::new(&socket).read_line(&mut line).unwrap();
                let frame: Value = serde_json::from_str(&line).unwrap();
                let method = frame["method"]
                    .as_str()
                    .unwrap()
                    .strip_prefix("v1.")
                    .unwrap();
                assert!(matches!(method, "health" | "snapshot" | "events"));
                let mut result = self.rpc(method, frame["params"].clone());
                if method == "health" {
                    result
                        .as_object_mut()
                        .unwrap()
                        .remove("worker_capabilities");
                    result["methods"] = json!(["v1.health", "v1.snapshot", "v1.events"]);
                }
                writeln!(
                    socket,
                    "{}",
                    json!({"jsonrpc":"2.0","id":frame["id"],"result":result})
                )
                .unwrap();
            });
            self.cli_at(dir.path(), args)
        })
    }
}
