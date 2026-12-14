//! One disposable, pinned image per approved call. All three pipes are
//! nonblocking so a stalled adapter cannot prevent cancellation or shutdown.
use crate::strict_json::parse;
use crate::workspace::hash;
use anyhow::{Context, Result, bail, ensure};
use serde_json::Value;
use std::{
    fs::{self, Permissions},
    io::{self, ErrorKind, Read, Write},
    os::unix::{fs::PermissionsExt, io::AsRawFd, process::CommandExt},
    path::Path,
    process::{Child, Command, Stdio},
    sync::atomic::{AtomicBool, Ordering},
    thread,
    time::{Duration, Instant},
};

#[cfg(test)]
thread_local! { pub(super) static LAUNCHES: std::cell::Cell<usize> = const { std::cell::Cell::new(0) }; }

const SANDBOX: &str = "/usr/bin/sandbox-exec";
const TIMEOUT: Duration = Duration::from_secs(10);
const POLL: Duration = Duration::from_millis(5);
// In addition to the 16 KiB input document and 32 KiB returned text, allow
// bounded protocol envelopes, negotiation frames and JSON escaping.
const MAX_SENT: usize = 24 * 1024;
const MAX_RECEIVED: usize = 256 * 1024;
const MAX_STDERR: usize = 32 * 1024;

pub(super) fn available() -> bool {
    cfg!(target_os = "macos")
        && Path::new(SANDBOX)
            .metadata()
            .is_ok_and(|m| m.is_file() && m.permissions().mode() & 0o111 != 0)
}

fn check(cancelled: &AtomicBool, deadline: Instant) -> Result<()> {
    ensure!(!cancelled.load(Ordering::Acquire), "Tool cancelled");
    ensure!(Instant::now() < deadline, "Tool timed out");
    Ok(())
}

pub(super) fn valid_image(binary: &[u8], expected_sha256: &str) -> bool {
    // Check MH_MAGIC_64, MH_EXECUTE and the load command region. The kernel
    // remains responsible for verifying executable format and signatures.
    fn executable(bytes: &[u8]) -> bool {
        bytes.len() >= 32
            && bytes.starts_with(b"\xcf\xfa\xed\xfe")
            && bytes[12..16] == 2u32.to_le_bytes()
            && (8..=bytes.len() - 32)
                .contains(&(u32::from_le_bytes(bytes[20..24].try_into().unwrap()) as usize))
    }
    if hash(binary) != expected_sha256 || binary.len() < 32 {
        return false;
    }
    // Universal images have a big-endian fat_header and fat_arch[_64] table.
    let stride = match &binary[..4] {
        b"\xca\xfe\xba\xbe" => 20,
        b"\xca\xfe\xba\xbf" => 32,
        _ => return executable(binary),
    };
    let count = u32::from_be_bytes(binary[4..8].try_into().unwrap()) as usize;
    let mut entries = binary[8..].chunks_exact(stride);
    if count == 0 || count > entries.len() {
        return false;
    }
    entries.by_ref().take(count).all(|entry| {
        let (offset, size) = if stride == 20 {
            (
                u32::from_be_bytes(entry[8..12].try_into().unwrap()) as usize,
                u32::from_be_bytes(entry[12..16].try_into().unwrap()) as usize,
            )
        } else {
            (
                u64::from_be_bytes(entry[8..16].try_into().unwrap()) as usize,
                u64::from_be_bytes(entry[16..24].try_into().unwrap()) as usize,
            )
        };
        binary
            .get(offset..)
            .and_then(|rest| rest.get(..size))
            .is_some_and(executable)
    })
}

pub(super) fn run(
    binary: &[u8],
    expected_sha256: &str,
    cancelled: &AtomicBool,
    exchange: impl FnOnce(&mut Channel) -> Result<String>,
) -> Result<String> {
    run_with_timeout(binary, expected_sha256, cancelled, TIMEOUT, exchange)
}

fn run_with_timeout(
    binary: &[u8],
    expected_sha256: &str,
    cancelled: &AtomicBool,
    timeout: Duration,
    exchange: impl FnOnce(&mut Channel) -> Result<String>,
) -> Result<String> {
    let deadline = Instant::now() + timeout;
    check(cancelled, deadline)?;
    ensure!(available(), "Tool isolation unavailable");
    ensure!(valid_image(binary, expected_sha256), "Invalid tool image");

    // Never consult project-controlled TMPDIR, PATH, or the registry path.
    let work = tempfile::Builder::new()
        .permissions(Permissions::from_mode(0o700))
        .tempdir_in("/private/tmp")?;
    let exe = work.path().join("adapter");
    let mut file = fs::File::create_new(&exe)?;
    file.write_all(binary)?;
    file.set_permissions(Permissions::from_mode(0o500))?;
    drop(file);

    let mut cmd = Command::new(SANDBOX);
    cmd.env_clear()
        .current_dir(work.path())
        .arg("-D")
        .arg(format!("EXE={}", exe.display()))
        .args(["-p", include_str!("tool.sb")])
        .arg(exe)
        .process_group(0)
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped());
    // Rust opens its own descriptors CLOEXEC. Also seal any descriptors
    // inherited by the service from its launcher before entering the sandbox.
    let mut inherited = vec![];
    for entry in fs::read_dir("/dev/fd")? {
        let fd = entry?.file_name().to_string_lossy().parse::<i32>()?;
        if fd > 2 {
            inherited.push(fd);
        }
    }
    // SAFETY: the post-fork child uses only async-signal-safe system calls.
    // A best-effort alarm survives exec if Core dies. The parent independently
    // enforces the real deadline even if the adapter resets its own alarm.
    unsafe {
        cmd.pre_exec(move || {
            for &fd in &inherited {
                if libc::fcntl(fd, libc::F_SETFD, libc::FD_CLOEXEC) < 0 {
                    let error = io::Error::last_os_error();
                    if error.raw_os_error() != Some(libc::EBADF) {
                        return Err(error);
                    }
                }
            }
            libc::alarm(TIMEOUT.as_secs() as u32 + 1);
            Ok(())
        });
    }
    check(cancelled, deadline)?;
    let mut channel = Channel {
        child: cmd.spawn().context("Could not start isolated tool")?,
        cancelled,
        deadline,
        pending: Vec::new(),
        sent: 0,
        received: 0,
        stderr: 0,
        reaped: false,
    };
    #[cfg(test)]
    LAUNCHES.set(LAUNCHES.get() + 1);
    nonblocking(channel.child.stdin.as_ref().unwrap())?;
    nonblocking(channel.child.stdout.as_ref().unwrap())?;
    nonblocking(channel.child.stderr.as_ref().unwrap())?;
    let result = exchange(&mut channel)?;
    ensure!(result.len() <= 32 * 1024, "Tool result too large");
    channel.finish()?;
    Ok(result)
}

fn nonblocking(pipe: &impl AsRawFd) -> io::Result<()> {
    // SAFETY: the descriptor belongs to a live, privately owned pipe.
    if unsafe { libc::fcntl(pipe.as_raw_fd(), libc::F_SETFL, libc::O_NONBLOCK) } < 0 {
        return Err(io::Error::last_os_error());
    }
    Ok(())
}

pub(super) struct Channel<'a> {
    child: Child,
    cancelled: &'a AtomicBool,
    deadline: Instant,
    pending: Vec<u8>,
    sent: usize,
    received: usize,
    stderr: usize,
    reaped: bool,
}

impl Drop for Channel<'_> {
    fn drop(&mut self) {
        if !self.reaped {
            // SAFETY: process_group(0) created this group. Until wait reaps
            // our direct child its PID cannot be reused by another process.
            unsafe {
                libc::kill(-(self.child.id() as i32), libc::SIGKILL);
            }
            let _ = self.child.kill();
            let _ = self.child.wait();
        }
    }
}

impl Channel<'_> {
    fn check(&mut self) -> Result<()> {
        check(self.cancelled, self.deadline)?;
        // Count diagnostics without retaining them or including them in errors.
        while let Some(stderr) = self.child.stderr.as_mut() {
            match stderr.read(&mut [0; 4096]) {
                Ok(0) => self.child.stderr = None,
                Ok(n) => {
                    self.stderr += n;
                    ensure!(self.stderr <= MAX_STDERR, "Tool diagnostics too large");
                }
                Err(e) if e.kind() == ErrorKind::WouldBlock => break,
                Err(e) => return Err(e.into()),
            }
        }
        Ok(())
    }

    pub(super) fn send(&mut self, msg: &Value) -> Result<()> {
        let mut bytes = serde_json::to_vec(msg)?;
        bytes.push(b'\n');
        self.sent += bytes.len();
        ensure!(self.sent <= MAX_SENT, "Tool input too large");
        let mut remaining = bytes.as_slice();
        while !remaining.is_empty() {
            self.check()?;
            let stdin = self.child.stdin.as_mut().context("Tool input closed")?;
            match stdin.write(remaining) {
                Ok(0) => bail!("Tool write failed"),
                Ok(n) => remaining = &remaining[n..],
                Err(e) if e.kind() == ErrorKind::WouldBlock => thread::sleep(POLL),
                Err(e) => return Err(e.into()),
            }
        }
        Ok(())
    }

    pub(super) fn close(&mut self) {
        self.child.stdin = None;
    }

    fn read_more(&mut self) -> Result<bool> {
        let mut buf = [0; 8192];
        loop {
            self.check()?;
            match self.child.stdout.as_mut().unwrap().read(&mut buf) {
                Ok(0) => return Ok(false),
                Ok(n) => {
                    self.received += n;
                    ensure!(self.received <= MAX_RECEIVED, "Tool output too large");
                    self.pending.extend_from_slice(&buf[..n]);
                    return Ok(true);
                }
                Err(e) if e.kind() == ErrorKind::WouldBlock => thread::sleep(POLL),
                Err(e) => return Err(e.into()),
            }
        }
    }

    pub(super) fn receive(&mut self) -> Result<Value> {
        let mut start = 0;
        loop {
            if let Some(i) = self.pending[start..].iter().position(|b| *b == b'\n') {
                let end = start + i + 1;
                let value = parse(&self.pending[..end])?;
                self.pending.drain(..end);
                return Ok(value);
            }
            start = self.pending.len();
            if !self.read_more()? {
                // A plugin can end its single document at EOF. MCP requires LF.
                ensure!(
                    self.child.stdin.is_none() && start != 0,
                    "Missing tool response"
                );
                return parse(&std::mem::take(&mut self.pending));
            }
        }
    }

    fn finish(&mut self) -> Result<()> {
        self.close();
        ensure!(
            self.pending.is_empty() && !self.read_more()?,
            "Unexpected tool output"
        );
        loop {
            self.check()?;
            if self.child.stderr.is_none()
                && let Some(status) = self.child.try_wait()?
            {
                self.reaped = true;
                ensure!(status.success(), "Tool exited unsuccessfully");
                return Ok(());
            }
            thread::sleep(POLL);
        }
    }
}

#[cfg(all(test, target_os = "macos"))]
mod tests {
    use super::*;
    use crate::workspace::hash;
    use serde_json::json;
    use std::{
        fs,
        process::Command,
        sync::{OnceLock, atomic::Ordering},
        time::Instant,
    };

    fn fixture() -> &'static [u8] {
        static BINARY: OnceLock<Vec<u8>> = OnceLock::new();
        BINARY.get_or_init(|| {
            let dir = tempfile::tempdir().unwrap();
            let src = dir.path().join("probe.c");
            let exe = dir.path().join("probe");
            fs::write(
                &src,
                r#"
#include <arpa/inet.h>
#include <errno.h>
#include <stdio.h>
#include <stdlib.h>
#include <unistd.h>
int main(void) {
    char line[2048];
    if (!fgets(line, sizeof line, stdin)) return 1;
    setbuf(stdout, NULL);
    printf("%d\n", getpid());
    if (line[0] == '0') { sleep(15); return 1; }
    if (getchar() != EOF) return 1;
    switch (line[0]) {
    case '1': sleep(15); break;
    case '2': case '3': {
        char bytes[4096] = {0};
        for (;;) write(line[0] == '2' ? 1 : 2, bytes, sizeof bytes);
    }
    case '4': puts("private payload"); sleep(15); break;
    case '5': puts("true\nfalse"); break;
    case '6': puts("true"); return 1;
    case '7': puts("true"); fclose(stdout); sleep(15); break;
    case '8': printf("true"); break;
    case '9': puts("{\"nested\":[{\"text\":\"bad\",\"text\":\"ok\"}]}"); break;
    default: {
        char path[1024];
        int fd;
        if (sscanf(line, "[%d,\"%1023[^\"]", &fd, path) != 2) return 2;
        if (alarm(0) == 0) return 8;
        if (getenv("PATH") || getenv("HOME") || getenv("USER")) return 3;
        if (fopen(path, "r") || fopen(path, "a") || fopen("local", "w")) return 4;
        char c;
        if (read(fd, &c, 1) >= 0) return 5;
        int s = socket(AF_INET, SOCK_STREAM, 0);
        struct sockaddr_in addr = {.sin_family=AF_INET, .sin_addr.s_addr=htonl(INADDR_LOOPBACK)};
        if (s >= 0 && (!connect(s, (struct sockaddr *)&addr, sizeof addr) ||
                        (errno != EPERM && errno != EACCES))) return 6;
        if (fork() >= 0) return 7;
        execl("/usr/bin/true", "true", NULL);
        puts("true");
    }
    }
    return 0;
}
"#,
            )
            .unwrap();
            assert!(
                Command::new("/usr/bin/cc")
                    .arg(src)
                    .arg("-o")
                    .arg(&exe)
                    .status()
                    .unwrap()
                    .success()
            );
            fs::read(exe).unwrap()
        })
    }

    fn probe(request: Value, cancel: bool) -> Result<String> {
        let binary = fixture();
        let cancelled = AtomicBool::new(false);
        let mut pid = 0;
        let result = run_with_timeout(
            binary,
            &hash(binary),
            &cancelled,
            Duration::from_secs(2),
            |io| {
                io.send(&request)?;
                pid = io.receive()?.as_i64().unwrap() as i32;
                io.close();
                cancelled.store(cancel, Ordering::Release);
                Ok(io.receive()?.to_string())
            },
        );
        assert!(pid > 0, "probe did not run: {result:?}");
        // SAFETY: signal zero only checks whether the process still exists.
        assert_eq!(unsafe { libc::kill(pid, 0) }, -1);
        assert_eq!(
            std::io::Error::last_os_error().raw_os_error(),
            Some(libc::ESRCH)
        );
        result
    }

    #[test]
    fn p12_tool_isolation_blocks_files_environment_network_and_children() {
        use std::os::fd::{AsRawFd, FromRawFd, OwnedFd};
        assert!(available());
        let file = tempfile::NamedTempFile::new().unwrap();
        // SAFETY: duplicate a live descriptor without CLOEXEC to model inherited state.
        let fd = unsafe { libc::fcntl(file.as_raw_fd(), libc::F_DUPFD, 100) };
        assert!(fd >= 100);
        // SAFETY: F_DUPFD returns a new descriptor exclusively owned here.
        let fd = unsafe { OwnedFd::from_raw_fd(fd) };
        assert_eq!(
            probe(json!([fd.as_raw_fd(), file.path()]), false).unwrap(),
            "true"
        );
    }

    #[test]
    fn p12_tool_runner_cancels_and_reaps() {
        let _ = fixture();
        let start = Instant::now();
        assert!(
            probe(json!(1), true)
                .unwrap_err()
                .to_string()
                .contains("cancel")
        );
        assert!(start.elapsed() < Duration::from_secs(2));
    }

    #[test]
    fn p12_tool_runner_deadline_includes_read_and_clean_exit() {
        for mode in [1, 7] {
            let start = Instant::now();
            assert!(
                probe(json!(mode), false)
                    .unwrap_err()
                    .to_string()
                    .contains("timed out")
            );
            assert!(start.elapsed() < Duration::from_secs(5));
        }
    }

    #[test]
    fn p12_tool_runner_rejects_overflow_malformed_and_extra_frames() {
        assert_eq!(probe(json!(8), false).unwrap(), "true");
        for mode in [2, 3, 4, 5, 6, 9] {
            let error = probe(json!(mode), false).unwrap_err().to_string();
            assert!(
                !error.contains("private") && !error.contains("timed out"),
                "{mode}: {error}"
            );
        }
    }

    #[test]
    fn p12_tool_runner_blocked_stdin_obeys_deadline() {
        let binary = fixture();
        let result = run_with_timeout(
            binary,
            &hash(binary),
            &AtomicBool::new(false),
            Duration::from_secs(2),
            |io| {
                io.send(&json!(0))?;
                io.receive()?;
                let pipe = io.child.stdin.as_mut().unwrap();
                while pipe.write(&[0; 4096]).is_ok() {}
                io.send(&json!("x".repeat(8192)))?;
                panic!("blocked write should time out");
            },
        );
        assert!(result.unwrap_err().to_string().contains("timed out"));
    }

    #[test]
    fn p12_tool_runner_requires_executable_macho_headers() {
        for bytes in [fixture().to_vec(), fs::read("/usr/bin/true").unwrap()] {
            assert!(valid_image(&bytes, &hash(&bytes)));
            let truncated = &bytes[..32];
            assert!(!valid_image(truncated, &hash(truncated)));
        }
        let mut dylib = fixture().to_vec();
        dylib[12] = 6;
        assert!(!valid_image(&dylib, &hash(&dylib)));
    }

    #[test]
    fn p12_tool_runner_checks_pinned_image_and_cancellation_before_dispatch() {
        let binary = fixture();
        let script = b"#!/bin/sh\nexit 1";
        for (image, digest, cancelled) in [
            (binary, hash(b"changed"), false),
            (script.as_slice(), hash(script), false),
            (binary, hash(binary), true),
        ] {
            let result = run(image, &digest, &AtomicBool::new(cancelled), |_| {
                panic!("dispatched")
            });
            assert!(result.is_err());
        }
    }
}
