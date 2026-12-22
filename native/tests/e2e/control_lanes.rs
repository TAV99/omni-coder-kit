//! D2 transport regressions. Only private homes and compiled CLI doubles are used.
//! Run serially for latency evidence; the ignored measurement is shared by red/green.
use serde_json::{Value, json};
use std::{
    fs,
    io::{self, Read, Write},
    os::unix::{fs::PermissionsExt, net::UnixStream},
    path::PathBuf,
    process::{Child, Command, Stdio},
    sync::OnceLock,
    thread,
    time::{Duration, Instant},
};
use tempfile::TempDir;

const TARGET: Duration = Duration::from_millis(500);
// Keep the existing six responders' worth of slow work occupied. The proposed
// implementation retains six slow slots and reserves separate control capacity.
const SLOW_SLOTS: usize = 6;
const SETUP: Duration = Duration::from_secs(8);

// Versions answer immediately. Every model scan and model turn stalls, ignores
// SIGTERM, and exits only when Core's existing owner kills its process group.
// A turn also forks a descendant, so cancellation checks more than the direct PID.
const DOUBLE: &str = r#"
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
#include <signal.h>
static void record(const char *mode) {
    char path[2048];
    snprintf(path, sizeof(path), "%s/.codex/started", getenv("HOME"));
    FILE *f = fopen(path, "a");
    if (!f) _exit(90);
    fprintf(f, "%s %d %d\n", mode, getpid(), getpgrp());
    if (fclose(f)) _exit(91);
}
int main(int argc, char **argv) {
    if (argc == 2 && !strcmp(argv[1], "--version")) {
        puts("offline 1.0"); return 0;
    }
    signal(SIGTERM, SIG_IGN);
    int scan = 0;
    for (int i = 1; i < argc; ++i)
        if (!strcmp(argv[i], "app-server")) scan = 1;
    if (!scan) {
        pid_t child = fork();
        if (child < 0) return 92;
        if (!child) { record("descendant"); for (;;) pause(); }
    }
    record(scan ? "models" : "turn");
    for (;;) pause();
}
"#;

fn wait_child(child: &mut Child, budget: Duration) -> bool {
    let deadline = Instant::now() + budget;
    loop {
        if child.try_wait().unwrap().is_some() {
            return true;
        }
        if Instant::now() >= deadline {
            return false;
        }
        thread::sleep(Duration::from_millis(10));
    }
}

struct OwnedChild(Child);
impl Drop for OwnedChild {
    fn drop(&mut self) {
        let _ = self.0.kill();
        let _ = self.0.wait();
    }
}

fn double() -> &'static [u8] {
    static IMAGE: OnceLock<Vec<u8>> = OnceLock::new();
    IMAGE.get_or_init(|| {
        let dir = tempfile::tempdir().unwrap();
        let source = dir.path().join("double.c");
        let binary = dir.path().join("codex");
        fs::write(&source, DOUBLE).unwrap();
        let mut cc = OwnedChild(
            Command::new("/usr/bin/cc")
                .args(["-Wall", "-Wextra", "-Werror"])
                .arg(source)
                .arg("-o")
                .arg(&binary)
                .spawn()
                .unwrap(),
        );
        assert!(wait_child(&mut cc.0, SETUP), "CLI double compile timed out");
        assert!(cc.0.try_wait().unwrap().unwrap().success());
        fs::read(binary).unwrap()
    })
}

struct Core {
    // Drop the daemon and verify owner cleanup before removing this directory.
    daemon: OwnedChild,
    dir: TempDir,
    home: PathBuf,
}
impl Core {
    fn new() -> Self {
        let dir = tempfile::tempdir_in("/tmp").unwrap();
        let home = dir.path().canonicalize().unwrap();
        for sub in ["state", "bin", ".codex", "project", "tmp"] {
            fs::create_dir(home.join(sub)).unwrap();
        }
        fs::set_permissions(home.join("state"), fs::Permissions::from_mode(0o700)).unwrap();
        let exe = home.join("bin/codex");
        fs::write(&exe, double()).unwrap();
        fs::set_permissions(&exe, fs::Permissions::from_mode(0o555)).unwrap();
        let daemon = OwnedChild(
            Command::new(env!("CARGO_BIN_EXE_omni-core"))
                .arg("serve")
                .env_clear()
                .env("HOME", &home)
                .env("OMNI_NATIVE_HOME", home.join("state"))
                .env("TMPDIR", home.join("tmp"))
                .env("PATH", home.join("bin"))
                .stdin(Stdio::null())
                .stdout(Stdio::null())
                .spawn()
                .unwrap(),
        );
        let mut core = Self { daemon, dir, home };
        let deadline = Instant::now() + SETUP;
        loop {
            if core.call("health", json!({}), TARGET).is_ok() {
                break;
            }
            assert!(
                core.daemon.0.try_wait().unwrap().is_none(),
                "Core exited during startup"
            );
            assert!(Instant::now() < deadline, "Core startup timed out");
            thread::sleep(Duration::from_millis(10));
        }
        core
    }

    fn connect(&self) -> UnixStream {
        UnixStream::connect(self.home.join("state/core.sock")).unwrap()
    }

    fn send(&self, method: &str, params: Value) -> UnixStream {
        let mut socket = self.connect();
        socket.set_write_timeout(Some(TARGET)).unwrap();
        writeln!(
            socket,
            "{}",
            json!({"jsonrpc":"2.0", "id":1,
            "method":format!("v1.{method}"), "params":params})
        )
        .unwrap();
        socket
    }

    fn call(&self, method: &str, params: Value, budget: Duration) -> io::Result<Value> {
        let mut socket = UnixStream::connect(self.home.join("state/core.sock"))?;
        socket.set_write_timeout(Some(budget))?;
        writeln!(
            socket,
            "{}",
            json!({"jsonrpc":"2.0", "id":1,
            "method":format!("v1.{method}"), "params":params})
        )?;
        reply(&mut socket, budget)
    }

    fn result(&self, method: &str, params: Value) -> Value {
        let response = self.call(method, params, SETUP).unwrap();
        assert!(response.get("error").is_none(), "{response}");
        response["result"].clone()
    }

    fn fast(&self, method: &str, params: Value) -> Value {
        let before = Instant::now();
        let response = self.call(method, params, TARGET);
        let elapsed = before.elapsed();
        eprintln!("{method}: {elapsed:?}");
        assert!(elapsed < TARGET, "{method} took {elapsed:?}: {response:?}");
        response.unwrap_or_else(|e| panic!("{method} did not answer: {e}"))
    }

    fn records(&self, mode: &str) -> Vec<(i32, i32)> {
        fs::read_to_string(self.home.join(".codex/started"))
            .unwrap_or_default()
            .lines()
            .filter_map(|line| {
                let mut fields = line.split_whitespace();
                (fields.next()? == mode)
                    .then(|| Some((fields.next()?.parse().ok()?, fields.next()?.parse().ok()?)))?
            })
            .collect()
    }

    fn wait_records(&self, mode: &str, count: usize) -> Vec<(i32, i32)> {
        let deadline = Instant::now() + SETUP;
        loop {
            let records = self.records(mode);
            if records.len() >= count {
                return records;
            }
            assert!(
                Instant::now() < deadline,
                "{mode}: expected {count} CLI starts, got {records:?}"
            );
            thread::sleep(Duration::from_millis(10));
        }
    }

    fn active_run(&self) -> i64 {
        let mut team = omni_native::default_team();
        for agent in &mut team {
            agent.provider = "codex".into();
            agent.connection = "cli".into();
            agent.permission = "prompt".into();
            agent.fallback_clis.clear();
        }
        let id = self.result(
            "start",
            json!({"key":"d2", "goal":"Summarize this project",
            "project":self.home.join("project"), "team":team,
            "rehearsal":false, "allow_paid":false}),
        )["id"]
            .as_i64()
            .unwrap();
        self.wait_records("turn", 1);
        self.wait_records("descendant", 1);
        id
    }

    fn stalled_scans(&self) -> Vec<UnixStream> {
        let requests = (0..SLOW_SLOTS)
            .map(|_| self.send("models", json!({"provider":"codex", "refresh":true})))
            .collect();
        // Synchronize on work inside the actual sandboxed double, not a sleep
        // that could mistake scheduling delay for lane saturation.
        self.wait_records("models", SLOW_SLOTS);
        requests
    }
}
impl Drop for Core {
    fn drop(&mut self) {
        let _ = self.daemon.0.kill();
        let _ = self.daemon.0.wait();
        let deadline = Instant::now() + Duration::from_secs(6);
        loop {
            let alive = ["models", "turn", "descendant"]
                .iter()
                .flat_map(|mode| self.records(mode))
                .any(|(pid, group)| exists(pid) || exists(-group));
            if !alive {
                break;
            }
            if Instant::now() >= deadline {
                // Never signal a PID from a file: it might have been recycled.
                // Closing Core releases the existing provider-owner leases.
                eprintln!(
                    "D2 CLEANUP FAILED: provider group remains in {}",
                    self.dir.path().display()
                );
                if !thread::panicking() {
                    panic!("provider owner cleanup timed out");
                }
                break;
            }
            thread::sleep(Duration::from_millis(10));
        }
    }
}

fn exists(pid: i32) -> bool {
    // Signal zero only observes our doubles. Cleanup is through the owner pipe.
    unsafe {
        libc::kill(pid, 0) == 0 || io::Error::last_os_error().raw_os_error() != Some(libc::ESRCH)
    }
}

fn reply(socket: &mut UnixStream, budget: Duration) -> io::Result<Value> {
    let deadline = Instant::now() + budget;
    let mut frame = Vec::new();
    loop {
        let remaining = deadline
            .checked_duration_since(Instant::now())
            .ok_or_else(|| io::Error::new(io::ErrorKind::TimedOut, "total response deadline"))?;
        // macOS answers EINVAL once the peer has closed. The rest of the reply is
        // already buffered then, so the next read cannot block.
        if let Err(error) = socket.set_read_timeout(Some(remaining))
            && error.kind() != io::ErrorKind::InvalidInput
        {
            return Err(error);
        }
        let mut byte = [0];
        if socket.read(&mut byte)? == 0 {
            return Err(io::Error::new(
                io::ErrorKind::UnexpectedEof,
                "connection dropped without response",
            ));
        }
        frame.push(byte[0]);
        if byte[0] == b'\n' {
            let value: Value = serde_json::from_slice(&frame)?;
            if value["jsonrpc"] != "2.0" || value["id"] != 1 {
                return Err(io::Error::new(
                    io::ErrorKind::InvalidData,
                    "invalid response envelope",
                ));
            }
            return Ok(value);
        }
        if frame.len() > 4 * 1024 * 1024 {
            return Err(io::Error::new(
                io::ErrorKind::InvalidData,
                "response too large",
            ));
        }
    }
}

// These callers expect EOF after a deadline or shutdown. On the macOS
// closed-peer EINVAL observed by the reviewer, drain nonblocking instead of
// losing the time bound. A peer that remains open still fails the EOF assertion.
fn closed_peer_timeout(socket: &UnixStream) {
    if let Err(error) = socket.set_read_timeout(Some(TARGET)) {
        assert_eq!(error.kind(), io::ErrorKind::InvalidInput);
        socket.set_nonblocking(true).unwrap();
    }
}

fn controls(core: &Core, id: i64, cancel: bool) {
    thread::scope(|scope| {
        for method in [
            "health",
            "snapshot",
            if cancel { "cancel" } else { "events" },
        ] {
            scope.spawn(move || {
                let params = if method == "health" {
                    json!({})
                } else {
                    json!({"id":id})
                };
                let response = core.fast(method, params);
                assert!(response.get("error").is_none(), "{method}: {response}");
                if method == "cancel" {
                    assert_eq!(response["result"]["status"], "cancelling");
                }
            });
        }
    });
}

#[test]
fn control_lanes_01_twenty_silent_clients_do_not_delay_controls() {
    let core = Core::new();
    let id = core.active_run();
    let _silent: Vec<_> = (0..20).map(|_| core.connect()).collect();
    controls(&core, id, true);
}

#[test]
fn control_lanes_02_slow_drip_does_not_delay_controls() {
    let core = Core::new();
    let id = core.active_run();
    let mut clients: Vec<_> = (0..6).map(|_| core.connect()).collect();
    for client in &mut clients {
        client.write_all(b"{").unwrap();
    }
    thread::sleep(Duration::from_secs(1));
    for client in &mut clients {
        client.write_all(b" ").unwrap();
    }
    controls(&core, id, true);
}

#[test]
fn control_lanes_02_slow_drip_has_one_total_four_second_deadline() {
    let core = Core::new();
    let mut client = core.connect();
    let started = Instant::now();
    client.set_write_timeout(Some(TARGET)).unwrap();
    for byte in *b"{    " {
        if client.write_all(&[byte]).is_err() {
            break;
        }
        thread::sleep(Duration::from_secs(1));
    }
    // By five seconds the original four-second deadline has expired, even
    // though bytes kept arriving. Accept either EOF or a framed parse error,
    // followed by EOF. Do not require a new wire error for incomplete clients.
    closed_peer_timeout(&client);
    let mut bytes = Vec::new();
    let closed = client.read_to_end(&mut bytes);
    assert!(
        closed.is_ok()
            || closed
                .as_ref()
                .is_err_and(|e| e.kind() == io::ErrorKind::ConnectionReset),
        "drip still open after {:?}: {closed:?}",
        started.elapsed()
    );
    if !bytes.is_empty() {
        let error: Value = serde_json::from_slice(&bytes).unwrap();
        assert_eq!(error["error"]["code"], -32700);
    }
}

#[test]
fn control_lanes_03_stalled_cli_slots_do_not_delay_controls() {
    let core = Core::new();
    let id = core.active_run();
    let _scans = core.stalled_scans();
    controls(&core, id, true);
}

#[test]
fn control_lanes_03_full_slow_lane_answers_service_busy() {
    let core = Core::new();
    let _scans = core.stalled_scans();
    let response = core.fast("models", json!({"provider":"codex", "refresh":true}));
    assert_eq!(response["error"]["code"], -32000);
    assert_eq!(response["error"]["message"], "Service is busy");
    assert_eq!(response["error"]["data"]["reason"], "service_busy");
    assert_eq!(
        core.records("models").len(),
        SLOW_SLOTS,
        "overflow started another CLI"
    );
}

// Step 4 needs an internal lane seam; see the red-phase report. No real dialog.

#[test]
fn control_lanes_05_cancel_ack_and_process_group_cleanup_are_separate() {
    let core = Core::new();
    let id = core.active_run();
    let (_, group) = core.records("turn")[0];
    assert!(exists(-group));
    let started = Instant::now();
    let ack = core.fast("cancel", json!({"id":id}));
    let ack_time = started.elapsed();
    assert_eq!(ack["result"], json!({"id":id,"status":"cancelling"}));
    let deadline = Instant::now() + Duration::from_secs(6);
    while exists(-group) {
        assert!(
            Instant::now() < deadline,
            "cancelled provider process group still exists"
        );
        thread::sleep(Duration::from_millis(10));
    }
    let gone_time = started.elapsed();
    eprintln!(
        "cancel acknowledgement_ms={:.3} process_group_gone_ms={:.3}",
        ack_time.as_secs_f64() * 1000.0,
        gone_time.as_secs_f64() * 1000.0
    );
    let deadline = Instant::now() + Duration::from_secs(6);
    loop {
        let status = core.result("run", json!({"id":id}))["status"].clone();
        if status == "cancelled" {
            break;
        }
        assert!(
            Instant::now() < deadline,
            "cancel was not durably settled: {status}"
        );
        thread::sleep(Duration::from_millis(10));
    }
}

#[test]
fn control_lanes_06_stop_drains_silent_connections_and_removes_socket() {
    let mut core = Core::new();
    // Five leave one old responder free to acknowledge stop. This separately
    // catches a shutdown that acknowledges promptly but joins blocked readers.
    let _silent: Vec<_> = (0..5).map(|_| core.connect()).collect();
    thread::sleep(Duration::from_millis(100));
    let response = core.fast("stop", json!({}));
    assert_eq!(response["result"], json!({"stopping":true}));
    assert!(
        wait_child(&mut core.daemon.0, TARGET),
        "stop left Core/reader threads alive for >=500 ms"
    );
    assert!(core.daemon.0.try_wait().unwrap().unwrap().success());
    assert!(!core.home.join("state/core.sock").exists());
    for mut socket in _silent {
        closed_peer_timeout(&socket);
        let mut bytes = Vec::new();
        assert!(
            socket.read_to_end(&mut bytes).is_ok(),
            "silent socket remained open"
        );
    }
}

fn percentiles(samples: &mut [f64]) -> (f64, f64, f64) {
    samples.sort_by(f64::total_cmp);
    (
        samples[(samples.len() - 1) * 50 / 100],
        samples[(samples.len() - 1) * 95 / 100],
        samples[samples.len() - 1],
    )
}

#[test]
#[ignore = "latency evidence: run before and after, serially, with --nocapture"]
fn control_lanes_07_measure_before_and_after() {
    // Twenty independent contention waves per scenario, ten concurrent calls
    // each: exactly 200 attempts per scenario. Fresh homes prevent old timeouts
    // from draining the load halfway through a baseline measurement.
    for scenario in ["silent", "stalled_cli"] {
        let mut attempts = Vec::new();
        let mut answered = Vec::new();
        let mut failures = Vec::new();
        for _ in 0..20 {
            let core = Core::new();
            let id = core.active_run();
            let _pressure = if scenario == "silent" {
                (0..20).map(|_| core.connect()).collect::<Vec<_>>()
            } else {
                core.stalled_scans()
            };
            let wave = thread::scope(|scope| {
                let workers: Vec<_> = (0..10)
                    .map(|index| {
                        let core = &core;
                        scope.spawn(move || {
                            let method = ["health", "snapshot", "cancel"][index % 3];
                            // Match the original missing-run cancel measurement;
                            // repeated samples must not terminate the active run.
                            let params = match method {
                                "health" => json!({}),
                                "cancel" => json!({"id":-1}),
                                _ => json!({"id":id}),
                            };
                            let before = Instant::now();
                            let result = core.call(method, params, Duration::from_secs(6));
                            (method, before.elapsed().as_secs_f64() * 1000.0, result)
                        })
                    })
                    .collect();
                workers
                    .into_iter()
                    .map(|w| w.join().unwrap())
                    .collect::<Vec<_>>()
            });
            for (method, ms, result) in wave {
                attempts.push(ms);
                match result {
                    Ok(v)
                        if (method == "cancel" && v["error"]["message"] == "Run is not active")
                            || (method != "cancel" && v.get("result").is_some()) =>
                    {
                        answered.push(ms)
                    }
                    other => failures.push(format!("{method} at {ms:.3}ms: {other:?}")),
                }
            }
        }
        let (p50, p95, max) = percentiles(&mut attempts);
        eprintln!(
            "D2 {scenario}: attempts={} responses={} failures={} attempt_ms p50={p50:.3} p95={p95:.3} max={max:.3}",
            attempts.len(),
            answered.len(),
            failures.len()
        );
        if !answered.is_empty() {
            let (p50, p95, max) = percentiles(&mut answered);
            eprintln!("D2 {scenario}: response_ms p50={p50:.3} p95={p95:.3} max={max:.3}");
        }
        // Censored timeouts/drops are never passed off as successful latency.
        for failure in failures {
            eprintln!("D2 {scenario}: {failure}");
        }
    }
}
