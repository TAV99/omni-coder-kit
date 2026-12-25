//! K3a red e2e contract. Run outside the agent sandbox on macOS.
#![cfg(target_os = "macos")]
use serde_json::{Value, json};
use std::{
    fs,
    io::{BufRead, BufReader, Write},
    os::unix::{fs::PermissionsExt, net::UnixStream},
    path::PathBuf,
    process::{Child, Command, Stdio},
    sync::OnceLock,
    thread,
    time::{Duration, Instant},
};
const FINAL: &str = "Xin chào 😀 this reply has enough harmless padding to release the held back suffix while the CLI is still writing. Finished";
fn double() -> &'static Vec<u8> {
    static BIN: OnceLock<Vec<u8>> = OnceLock::new();
    BIN.get_or_init(|| {
        let dir = tempfile::tempdir().unwrap();
        let bin = dir.path().join("double");
        assert!(
            Command::new("/usr/bin/cc")
                .args(["tests/fixtures/k3_live.c", "-o"])
                .arg(&bin)
                .status()
                .unwrap()
                .success()
        );
        fs::read(bin).unwrap()
    })
}
struct Harness {
    _dir: tempfile::TempDir,
    home: PathBuf,
    daemon: Option<Child>,
}
impl Harness {
    fn new() -> Self {
        let dir = tempfile::tempdir().unwrap();
        let home = dir.path().canonicalize().unwrap();
        for sub in [
            ".local/bin",
            ".claude",
            ".codex",
            ".gemini",
            "project",
            "state",
            "tmp",
        ] {
            fs::create_dir_all(home.join(sub)).unwrap();
            fs::set_permissions(home.join(sub), fs::Permissions::from_mode(0o700)).unwrap();
        }
        for provider in ["claude", "codex", "agy"] {
            let path = home.join(".local/bin").join(provider);
            fs::write(&path, double()).unwrap();
            fs::set_permissions(path, fs::Permissions::from_mode(0o555)).unwrap();
        }
        fs::write(home.join("project/a.rs"), "fn example() {}\n").unwrap();
        let mut h = Self {
            _dir: dir,
            home,
            daemon: None,
        };
        h.launch();
        h
    }
    fn launch(&mut self) {
        let log = fs::OpenOptions::new()
            .create(true)
            .append(true)
            .open(self.home.join("core.log"))
            .unwrap();
        self.daemon = Some(
            Command::new(env!("CARGO_BIN_EXE_omni-core"))
                .arg("serve")
                .env_clear()
                .env("HOME", &self.home)
                .env("OMNI_NATIVE_HOME", self.home.join("state"))
                .env("PATH", self.home.join(".local/bin"))
                .env("TMPDIR", self.home.join("tmp"))
                .current_dir(&self.home)
                .stdin(Stdio::null())
                .stdout(log.try_clone().unwrap())
                .stderr(log)
                .spawn()
                .unwrap(),
        );
        let until = Instant::now() + Duration::from_secs(3);
        // A killed Core leaves its socket file behind, so wait for a connection.
        while UnixStream::connect(self.home.join("state/core.sock")).is_err() {
            assert!(
                Instant::now() < until,
                "Core not ready: {}",
                fs::read_to_string(self.home.join("core.log")).unwrap_or_default()
            );
            thread::sleep(Duration::from_millis(5));
        }
        self.rpc("health", json!({}));
    }
    fn raw(&self, method: &str, params: Value) -> Value {
        let mut s = UnixStream::connect(self.home.join("state/core.sock")).unwrap();
        s.set_read_timeout(Some(Duration::from_millis(700)))
            .unwrap();
        s.set_write_timeout(Some(Duration::from_millis(700)))
            .unwrap();
        writeln!(
            s,
            "{}",
            json!({"jsonrpc":"2.0","id":1,"method":format!("v1.{method}"),"params":params})
        )
        .unwrap();
        let mut line = String::new();
        BufReader::new(s).read_line(&mut line).unwrap();
        serde_json::from_str(&line).unwrap()
    }
    fn rpc(&self, method: &str, params: Value) -> Value {
        let r = self.raw(method, params);
        assert!(r.get("error").is_none(), "{method}: {r}");
        r["result"].clone()
    }
    fn send(&self, mode: &str, key: &str) -> i64 {
        let t = self.rpc(
            "discovery_open",
            json!({"project":self.home.join("project"),"provider":"claude","key":key}),
        )["thread"]
            .as_i64()
            .unwrap();
        self.rpc(
            "discovery_send",
            json!({"thread":t,"version":0,"key":"send","text":mode}),
        );
        t
    }
    fn preview(&self, t: i64) -> Value {
        self.rpc("discovery_preview", json!({"thread":t,"version":1}))
    }
    fn wait(&self, mut check: impl FnMut() -> bool) {
        let until = Instant::now() + Duration::from_secs(3);
        while !check() {
            assert!(Instant::now() < until, "condition timed out");
            thread::sleep(Duration::from_millis(5));
        }
    }
    fn marker(&self, name: &str) {
        self.wait(|| self.home.join(".claude").join(name).exists());
    }
    fn done(&self, t: i64) -> Value {
        let mut v = Value::Null;
        self.wait(|| {
            v = self.rpc("discovery_read", json!({"thread":t}));
            v["pending"] == false
        });
        v
    }
    fn kill(&mut self) {
        if let Some(mut p) = self.daemon.take() {
            p.kill().unwrap();
            p.wait().unwrap();
        }
    }
    fn reaped(&self) {
        let pid = fs::read_to_string(self.home.join(".claude/started"))
            .unwrap()
            .lines()
            .next()
            .unwrap()
            .parse::<i32>()
            .unwrap();
        self.wait(|| unsafe { libc::kill(pid, 0) } != 0);
    }
}
impl Drop for Harness {
    fn drop(&mut self) {
        self.kill();
    }
}

#[test]
fn k3a_03_live_latency_states_final_and_strict_rpc() {
    let h = Harness::new();
    assert_eq!(
        h.rpc("health", json!({}))["discovery_preview_capabilities"],
        json!({"version":1,"text":["claude","agy"],"thinking":["claude","codex"]})
    );
    assert_eq!(h.preview(99999)["state"], "none");
    for params in [
        json!({"thread":1}),
        json!({"thread":1,"version":1,"extra":true}),
        json!({"thread":"1","version":1}),
    ] {
        assert!(h.raw("discovery_preview", params).get("error").is_some());
    }
    let t = h.send("k3-live", "live");
    h.marker("started");
    assert_eq!(h.preview(t)["state"], "waiting");
    h.marker("thinking");
    let thinking = h.preview(t);
    assert_eq!(thinking["state"], "thinking");
    h.marker("answering");
    let written = fs::read_to_string(h.home.join(".claude/answering"))
        .unwrap()
        .lines()
        .nth(1)
        .unwrap()
        .parse::<u128>()
        .unwrap();
    h.wait(|| {
        h.preview(t)["text"]
            .as_str()
            .is_some_and(|s| s.starts_with("Xin chào 😀"))
    });
    let mut now = libc::timespec {
        tv_sec: 0,
        tv_nsec: 0,
    };
    // Same system monotonic clock recorded by the double immediately after fflush.
    assert_eq!(
        unsafe { libc::clock_gettime(libc::CLOCK_MONOTONIC, &mut now) },
        0
    );
    let elapsed = now.tv_sec as u128 * 1_000_000_000 + now.tv_nsec as u128 - written;
    assert!(elapsed < 150_000_000, "first words took {elapsed} ns");
    // Require actual progress, not merely the first words. The double is still
    // paused after its first body, before its final frame/process exit.
    let partial_chars = FINAL.strip_suffix("Finished").unwrap().chars().count();
    h.wait(|| {
        let view = h.preview(t);
        view["state"] == "answering"
            && view["text"].as_str().unwrap().chars().count() + 64 + 32 >= partial_chars
    });
    assert!(!h.home.join(".claude/complete").exists());
    let answering = h.preview(t);
    assert_eq!(answering["state"], "answering");
    assert!(answering["revision"].as_u64().unwrap() > thinking["revision"].as_u64().unwrap());
    assert_eq!(
        h.rpc("discovery_preview", json!({"thread":t,"version":0}))["state"],
        "none"
    );
    h.marker("complete");
    assert_eq!(h.preview(t)["state"], "complete");
    assert_eq!(
        h.rpc("discovery_read", json!({"thread":t}))["pending"],
        true
    );
    assert_eq!(
        h.done(t)["entries"][0]["output"],
        json!({"reply":FINAL,"questions":null})
    );
    h.wait(|| h.preview(t)["state"] == "none");
}
#[test]
fn k3a_04_reading_then_new_generation() {
    let h = Harness::new();
    h.rpc(
        "project_read",
        json!({"project":h.home.join("project"),"allow":true,"revision":0,"key":"allow"}),
    );
    let t = h.send("k3-read", "read");
    h.marker("read");
    let first = h.preview(t);
    assert_eq!(first["state"], "reading");
    assert_eq!(first["text"], "");
    h.wait(|| h.preview(t)["generation"] == 2);
    let next = h.preview(t);
    assert_eq!(next["text"], "");
    assert_eq!(next["thinking"], "");
    assert!(next["revision"].as_u64().unwrap() > first["revision"].as_u64().unwrap());
    assert_eq!(h.done(t)["entries"][0]["output"]["reply"], FINAL);
}
#[test]
fn k3a_05_observed_and_retained_limits_and_tool_refusal() {
    let h = Harness::new();
    let t = h.send("k3-volume-3", "small");
    assert_eq!(h.done(t)["entries"][0]["output"]["reply"], "Short final");
    let t = h.send("k3-volume-33", "large");
    let v = h.done(t);
    assert_eq!(v["entries"][0]["state"], "failed");
    assert_eq!(v["entries"][0]["output"]["reason"], "refused");
    h.reaped();
    let t = h.send("k3-tool", "tool");
    assert_eq!(h.done(t)["entries"][0]["state"], "failed");
}
#[test]
fn k3a_06_status_failures_result_only_and_crash_evidence() {
    let h = Harness::new();
    for (code, reason) in [
        (401, "auth_required"),
        (403, "access_denied"),
        (404, "model_unavailable"),
        (400, "request_rejected"),
        (413, "request_rejected"),
        (422, "request_rejected"),
        (429, "quota"),
        (500, "overloaded"),
        (502, "overloaded"),
        (503, "overloaded"),
        (504, "overloaded"),
        (529, "overloaded"),
        (418, "provider_error"),
        (0, "provider_error"),
    ] {
        let t = h.send(&format!("k3-status-{code}"), &format!("status{code}"));
        let v = h.done(t);
        let out = &v["entries"][0]["output"];
        assert_eq!(out["reason"], reason, "status {code}: {out}");
        assert_eq!(
            out["exit"]["api_status"],
            if code == 0 { Value::Null } else { json!(code) }
        );
        assert_eq!(out["exit"]["code"], 1);
        assert!(out["exit"]["stdout_bytes"].as_u64().unwrap() > 0);
        assert!(!out.to_string().contains("PRIVATE_PROVIDER_TEXT"));
    }
    let t = h.send("k3-crash", "crash");
    let v = h.done(t);
    let out = &v["entries"][0]["output"];
    assert_eq!(out["reason"], "provider_error");
    assert_eq!(out["exit"]["code"], 17);
    assert!(out["exit"]["api_status"].is_null());
    assert!(!out.to_string().contains("PRIVATE_PROVIDER_TEXT"));
}
#[test]
fn k3a_07_thinking_never_persisted_restart_clears_preview() {
    let mut h = Harness::new();
    let t = h.send("k3-hold", "restart");
    h.marker("answering");
    assert!(
        h.preview(t)["thinking"]
            .as_str()
            .unwrap()
            .contains("K3_EPHEMERAL_THOUGHT")
    );
    for name in ["state/core.sqlite3", "state/core.sqlite3-wal", "core.log"] {
        let bytes = fs::read(h.home.join(name)).unwrap_or_default();
        assert!(
            !bytes
                .windows(b"K3_EPHEMERAL_THOUGHT".len())
                .any(|w| w == b"K3_EPHEMERAL_THOUGHT")
        );
    }
    h.kill();
    h.reaped();
    h.launch();
    assert_eq!(h.done(t)["entries"][0]["state"], "interrupted");
    assert_eq!(h.preview(t)["state"], "none");
    let settled = h.send("k3-live", "settled");
    assert_eq!(h.done(settled)["entries"][0]["output"]["reply"], FINAL);
    for name in ["state/core.sqlite3", "state/core.sqlite3-wal", "core.log"] {
        let bytes = fs::read(h.home.join(name)).unwrap_or_default();
        assert!(
            !bytes
                .windows(b"K3_EPHEMERAL_THOUGHT".len())
                .any(|w| w == b"K3_EPHEMERAL_THOUGHT")
        );
    }
}
#[test]
fn k3a_08_four_streams_keep_cancel_and_health_responsive() {
    let h = Harness::new();
    let threads = (0..4)
        .map(|i| h.send("k3-hold", &format!("load{i}")))
        .collect::<Vec<_>>();
    h.marker("answering");
    assert_eq!(h.rpc("health", json!({}))["running"], 4);
    thread::scope(|scope| {
        let poll = scope.spawn(|| {
            for _ in 0..6 {
                for t in &threads {
                    h.preview(*t);
                }
                thread::sleep(Duration::from_millis(100));
            }
        });
        // Even a rejected unknown run goes through the actual control lane.
        for (method, params) in [("health", json!({})), ("cancel", json!({"id":999999}))] {
            let start = Instant::now();
            let _ = h.raw(method, params);
            assert!(
                start.elapsed() < Duration::from_millis(500),
                "{method} stalled"
            );
        }
        for t in &threads {
            h.rpc("discovery_cancel", json!({"thread":t,"version":1}));
        }
        poll.join().unwrap();
    });
    for t in threads {
        assert_eq!(h.preview(t)["state"], "none");
        assert_eq!(h.done(t)["entries"][0]["state"], "cancelled");
    }
}

#[test]
fn k3a_08_three_streams_and_real_run_cancel_below_500ms() {
    let h = Harness::new();
    let mut team = omni_native::default_team();
    for member in &mut team {
        member.provider = "claude".into();
    }
    let run=h.rpc("start",json!({"key":"active-run","goal":"k3-run-hold","rehearsal":false,"project":h.home.join("project"),"team":team}))["id"].as_i64().unwrap();
    h.marker("run-active");
    let threads = (0..3)
        .map(|i| h.send("k3-hold", &format!("mixed{i}")))
        .collect::<Vec<_>>();
    h.marker("answering");
    assert_eq!(h.rpc("health", json!({}))["running"], 4);
    thread::scope(|scope| {
        let poll = scope.spawn(|| {
            for _ in 0..6 {
                for t in &threads {
                    h.preview(*t);
                }
                thread::sleep(Duration::from_millis(100));
            }
        });
        let start = Instant::now();
        assert_eq!(h.rpc("cancel", json!({"id":run}))["status"], "cancelling");
        assert!(start.elapsed() < Duration::from_millis(500));
        let start = Instant::now();
        h.rpc("health", json!({}));
        assert!(start.elapsed() < Duration::from_millis(500));
        poll.join().unwrap();
    });
    h.wait(|| h.rpc("run", json!({"id":run}))["status"] == "cancelled");
    for t in threads {
        h.rpc("discovery_cancel", json!({"thread":t,"version":1}));
        assert_eq!(h.preview(t)["state"], "none");
    }
}

#[test]
fn k3b_long_replies_each_cli_saved_previewed_and_read_back() {
    let h = Harness::new();
    for provider in ["claude", "codex", "agy"] {
        for kib in [8, 9, 100, 200] {
            for unit in ["a", "Tiếng Việt 😀 "] {
                let expected = unit.repeat(kib * 1024 / unit.len());
                let t = h.rpc("discovery_open",json!({"project":h.home.join("project"),"provider":provider,"key":format!("{provider}-{kib}-{}",unit.len())}))["thread"].as_i64().unwrap();
                h.rpc("discovery_send",json!({"thread":t,"version":0,"key":"send","mode":"direct","text":format!("k3b-long-{kib}-{}",unit.len())}));
                let mut visible = String::new();
                h.wait(|| {
                    let v = h.rpc("discovery_preview",json!({"thread":t,"version":1,"from":0}));
                    if v["state"] != "complete" { return false; }
                    let g = v["generation"].as_u64().unwrap(); let e = v["epoch"].as_u64().unwrap();
                    visible = v["text"].as_str().unwrap().into();
                    while visible.len() < v["total"].as_u64().unwrap() as usize {
                        let next = h.rpc("discovery_preview",json!({"thread":t,"version":1,"from":visible.len(),"generation":g,"epoch":e}));
                        let text = next["text"].as_str().unwrap(); assert!(!text.is_empty()); visible.push_str(text);
                    }
                    true
                });
                let end = expected.floor_char_boundary(131072.min(expected.len()));
                assert_eq!(visible, expected[..end]);
                let saved = h.done(t);
                assert_eq!(saved["entries"][0]["output"]["reply"], expected[..end]);
                assert_eq!(
                    saved["entries"][0]["output"]["cut"] == true,
                    expected.len() > 131072
                );
            }
        }
    }
}

#[test]
fn k3b_unknown_model_is_refused_before_a_cli_call() {
    let h = Harness::new();
    let t = h.rpc(
        "discovery_open",
        json!({"project":h.home.join("project"),"provider":"claude","key":"unknown-model"}),
    )["thread"]
        .as_i64()
        .unwrap();
    let reply = h.raw("discovery_send",json!({"thread":t,"version":0,"key":"send","text":"hello","lead":{"provider":"codex","model":"unknown-model-4711"}}));
    assert!(reply.get("error").is_some());
    for state in [".claude", ".codex", ".gemini"] {
        assert!(!h.home.join(state).join("started").exists());
    }
    assert_eq!(h.rpc("discovery_read", json!({"thread":t}))["version"], 0);
}
