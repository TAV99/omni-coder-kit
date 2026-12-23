use super::*;
use std::{
    io::{ErrorKind, Read, Write},
    os::unix::{io::AsRawFd, process::CommandExt},
    process::{Child, Command, Stdio},
    thread,
};

pub(crate) fn node_for_npx(path: &Path) -> Result<PathBuf> {
    let node = path
        .ancestors()
        .nth(5)
        .context("Unexpected npx location")?
        .join("bin/node");
    ensure!(node.is_file(), "Missing node runtime");
    Ok(node.canonicalize()?)
}

pub(super) struct Process<'a> {
    child: Child,
    markers: super::ownership::Markers,
    cleanup_end: Option<Instant>,
    reaped: bool,
    closed: bool,
    cancel: &'a AtomicBool,
    deadline: Instant,
    _temp: tempfile::TempDir,
    pending: Vec<u8>,
    size: usize,
}

impl Drop for Process<'_> {
    fn drop(&mut self) {
        let _ = self.close();
    }
}
fn nonblocking(pipe: &impl AsRawFd) -> Result<()> {
    // SAFETY: private, live subprocess pipe.
    ensure!(
        unsafe { libc::fcntl(pipe.as_raw_fd(), libc::F_SETFL, libc::O_NONBLOCK) } == 0,
        "MCP pipe unavailable"
    );
    Ok(())
}

impl<'a> Process<'a> {
    pub(super) fn start(
        s: &Server,
        cancel: &'a AtomicBool,
        deadline: Instant,
        sensitive: &mut Vec<String>,
    ) -> Result<Self> {
        let tmp = crate::private_scratch()?;
        let dir = tmp.path().canonicalize()?;
        let exe = s.command.as_ref().context("Missing executable")?;
        ensure!(
            exe.canonicalize()? == *exe && exe.is_file(),
            "Invalid MCP command"
        );
        let npx = exe.ends_with("npx-cli.js");
        let runtime = if npx { node_for_npx(exe)? } else { exe.clone() };
        let mut cmd = Command::new("/usr/bin/sandbox-exec");
        cmd.env_clear()
            .current_dir(&dir)
            .env("HOME", &dir)
            .env("TMPDIR", &dir)
            .env("PATH", "/usr/bin:/bin")
            .env("PYTHONDONTWRITEBYTECODE", "1");
        let markers = super::ownership::Markers::new()?;
        let mut policy = String::from(
            r#"(version 1)
(deny default)
(allow sysctl-read file-read-metadata)
(allow file-read* (literal "/") (literal (param "EXE")) (subpath "/System") (subpath "/usr/lib") (subpath "/usr/share") (subpath "/Library/Developer/CommandLineTools/Library/Frameworks") (subpath "/Library/Frameworks/Python.framework") (subpath "/opt/homebrew/Cellar") (subpath "/opt/homebrew/opt") (literal "/dev/random") (literal "/dev/urandom") (literal "/private/etc/hosts") (literal "/private/etc/resolv.conf") (literal "/private/etc/ssl/cert.pem"))
(allow file-read* file-write* (subpath (param "DIR")) (literal "/dev/null"))
(allow process-exec (literal (param "EXE")))
(allow mach-lookup (global-name "com.apple.system.opendirectoryd.libinfo") (global-name "com.apple.SystemConfiguration.DNSConfiguration") (global-name "com.apple.trustd.agent"))
(allow network-outbound (remote tcp "*:*") (literal "/private/var/run/mDNSResponder"))
"#,
        );
        policy.push_str(&markers.rule());
        cmd.arg("-D")
            .arg(format!("EXE={}", runtime.display()))
            .arg("-D")
            .arg(format!("DIR={}", dir.display()));
        for (index, arg) in s.args.iter().enumerate() {
            let p = Path::new(arg);
            if p.is_absolute() && p.is_file() {
                ensure!(p.canonicalize()? == p, "Invalid script path");
                cmd.arg("-D").arg(format!("ARG{index}={arg}"));
                policy.push_str(&format!(
                    "(allow file-read* (literal (param \"ARG{index}\")))\n"
                ));
            }
        }
        if npx {
            let npm = exe.ancestors().nth(2).context("Invalid npx")?;
            cmd.arg("-D")
                .arg(format!("NPM={}", npm.display()))
                .env(
                    "PATH",
                    format!(
                        "{}:/usr/bin:/bin",
                        runtime.parent().context("Runtime")?.display()
                    ),
                )
                .env("npm_config_ignore_scripts", "true")
                .env("npm_config_audit", "false");
            policy.push_str(r#"(allow file-read* (subpath (param "NPM")) (literal "/bin/sh") (literal "/usr/bin/env"))
(allow process-fork)
(allow process-exec (literal "/bin/sh") (literal "/usr/bin/env") (subpath (param "DIR")))
"#);
        }
        for key in &s.env {
            let value = secret(s, key)?.context("Missing MCP credential")?;
            cmd.env(key, &value);
            sensitive.push(value);
        }
        cmd.args(["-p", &policy]).arg(&runtime);
        if npx {
            cmd.arg(exe);
        }
        cmd.args(&s.args)
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .stderr(Stdio::null())
            .process_group(0);
        let mut inherited = Vec::new();
        for file in std::fs::read_dir("/dev/fd")? {
            let fd = file?.file_name().to_string_lossy().parse::<i32>()?;
            if fd > 2 {
                inherited.push(fd);
            }
        }
        // SAFETY: only async-signal-safe operations in the forked child.
        unsafe {
            cmd.pre_exec(move || {
                for &fd in &inherited {
                    if libc::fcntl(fd, libc::F_SETFD, libc::FD_CLOEXEC) < 0 {
                        let e = std::io::Error::last_os_error();
                        if e.raw_os_error() != Some(libc::EBADF) {
                            return Err(e);
                        }
                    }
                }
                libc::alarm(42);
                Ok(())
            });
        }
        let mut proc = Self {
            child: cmd.spawn()?,
            markers,
            cleanup_end: None,
            reaped: false,
            closed: false,
            cancel,
            deadline,
            _temp: tmp,
            pending: vec![],
            size: 0,
        };
        let pipes = nonblocking(proc.child.stdin.as_ref().unwrap())
            .and_then(|()| nonblocking(proc.child.stdout.as_ref().unwrap()));
        if let Err(error) = pipes {
            proc.close()?;
            return Err(error);
        }
        Ok(proc)
    }
    pub(super) fn close(&mut self) -> Result<()> {
        if self.closed {
            return Ok(());
        }
        let end = *self
            .cleanup_end
            .get_or_insert_with(|| Instant::now() + Duration::from_secs(2));
        if !self.reaped {
            // SAFETY: the unreaped direct child retains the process group identity.
            let result = unsafe { libc::kill(-(self.child.id() as i32), libc::SIGKILL) };
            ensure!(
                result == 0 || std::io::Error::last_os_error().raw_os_error() == Some(libc::ESRCH),
                "MCP group cleanup failed"
            );
            loop {
                if self.child.try_wait()?.is_some() {
                    self.reaped = true;
                    break;
                }
                ensure!(Instant::now() < end, "MCP child cleanup timed out");
                thread::sleep(Duration::from_millis(5));
            }
        }
        self.markers.cleanup(end)?;
        self.closed = true;
        Ok(())
    }
    fn check(&self) -> Result<()> {
        ensure!(
            !self.cancel.load(Ordering::Acquire) && Instant::now() < self.deadline,
            "MCP interrupted"
        );
        Ok(())
    }
    #[cfg(test)]
    pub(super) fn exchange(&mut self, msg: &Value) -> Result<Value> {
        self.exchange_checked(msg, &|| Ok(()))
    }
    pub(super) fn exchange_checked(
        &mut self,
        msg: &Value,
        check: &dyn Fn() -> Result<()>,
    ) -> Result<Value> {
        let mut bytes = serde_json::to_vec(msg)?;
        bytes.push(b'\n');
        let mut rest = bytes.as_slice();
        let mut first = true;
        while !rest.is_empty() {
            self.check()?;
            if first {
                check()?;
            }
            match self.child.stdin.as_mut().unwrap().write(rest) {
                Ok(0) => bail!("MCP input closed"),
                Ok(n) => {
                    first = false;
                    rest = &rest[n..];
                }
                Err(e) if e.kind() == ErrorKind::WouldBlock => {
                    thread::sleep(Duration::from_millis(5))
                }
                Err(e) => return Err(e.into()),
            }
        }
        if msg.get("id").is_none() {
            return Ok(Value::Null);
        }
        loop {
            self.check()?;
            if let Some(i) = self.pending.iter().position(|b| *b == b'\n') {
                let val = crate::strict_json::parse(&self.pending[..i])
                    .map_err(|_| anyhow::anyhow!("Invalid MCP message"))?;
                self.pending.drain(..=i);
                if val.get("id").is_none()
                    && val["method"]
                        .as_str()
                        .is_some_and(|s| s.starts_with("notifications/"))
                {
                    continue;
                }
                return Ok(val);
            }
            let mut buf = [0; 16384];
            match self.child.stdout.as_mut().unwrap().read(&mut buf) {
                Ok(0) => bail!("MCP output closed"),
                Ok(n) => {
                    self.size += n;
                    ensure!(self.size <= 2 * 1024 * 1024, "MCP output too large");
                    self.pending.extend_from_slice(&buf[..n]);
                }
                Err(e) if e.kind() == ErrorKind::WouldBlock => {
                    thread::sleep(Duration::from_millis(5))
                }
                Err(e) => return Err(e.into()),
            }
        }
    }
}

#[cfg(all(test, target_os = "macos"))]
mod sec1_tests {
    use super::*;
    use std::fs;

    fn detached_case(mode: &str) {
        let dir = crate::private_scratch().unwrap();
        let root = dir.path().canonicalize().unwrap();
        let exe = root.join("lib/node_modules/npm/bin/npx-cli.js");
        fs::create_dir_all(exe.parent().unwrap()).unwrap();
        fs::create_dir(root.join("bin")).unwrap();
        fs::write(&exe, "/* offline resolver double */").unwrap();
        let source = root.join("detached.c");
        fs::write(
            &source,
            r#"
#include <unistd.h>
#include <sys/wait.h>
#include <stdio.h>
#include <stdlib.h>
int main(void) {
    alarm(6);
    char line[1024];
    if (!fgets(line, sizeof(line), stdin)) return 1;
    int fds[2]; if (pipe(fds)) return 2;
    pid_t first=fork(); if (first<0) return 3;
    if (!first) {
        close(fds[0]);
        if (setsid()<0) _exit(4);
        pid_t second=fork(); if(second<0) _exit(5);
        if(second) _exit(0);
        alarm(3);
        pid_t me=getpid(); write(fds[1], &me, sizeof(me));
        close(fds[1]); close(0); close(1); close(2);
        for (;;) pause();
    }
    close(fds[1]); pid_t detached=0;
    ssize_t n=read(fds[0], &detached, sizeof(detached)); close(fds[0]);
    waitpid(first, NULL, 0);
    if(n!=sizeof(detached)) return 6;
    printf("{\"pid\":%d}\n", detached); fflush(stdout);
    // Malformed reply exercises transport failure after the child has detached.
    if (fgets(line, sizeof(line), stdin)) { puts("not-json"); fflush(stdout); }
    for (;;) pause();
}
"#,
        )
        .unwrap();
        let mut cc = Command::new("/usr/bin/cc");
        cc.args(["-Wall", "-Wextra", "-Werror"])
            .arg(source)
            .arg("-o")
            .arg(root.join("bin/node"));
        let (status, _, err) = crate::provider::capture_process(
            cc,
            "",
            &AtomicBool::new(false),
            Duration::from_secs(20),
        )
        .unwrap();
        assert!(status.success(), "{}", String::from_utf8_lossy(&err));
        let server = Server {
            command: Some(exe),
            ..Default::default()
        };
        let cancel = AtomicBool::new(false);
        let mut proc = Process::start(
            &server,
            &cancel,
            Instant::now() + Duration::from_secs(2),
            &mut vec![],
        )
        .unwrap();
        // The detached fixture owns an independent 3s alarm. Always wait past it on unwind,
        // without signalling a PID that might have been recycled by launchd.
        struct Expiry(Instant);
        impl Drop for Expiry {
            fn drop(&mut self) {
                if let Some(left) = self.0.checked_duration_since(Instant::now()) {
                    thread::sleep(left);
                }
            }
        }
        let expiry = Expiry(Instant::now() + Duration::from_secs(6));
        let ready = proc.exchange(&json!({"id":1,"method":"spawn"})).unwrap();
        let pid = ready["pid"].as_i64().unwrap() as i32;
        assert!(pid > 1 && pid != std::process::id() as i32);
        match mode {
            "success" => (),
            "failure" => {
                assert!(proc.exchange(&json!({"id":2,"method":"stall"})).is_err());
            }
            "cancel" => {
                cancel.store(true, Ordering::SeqCst);
                assert!(proc.exchange(&json!({"id":2,"method":"stall"})).is_err());
            }
            "timeout" => {
                proc.deadline = Instant::now();
                assert!(proc.exchange(&json!({"id":2,"method":"stall"})).is_err());
            }
            _ => unreachable!(),
        }
        let cleanup_start = Instant::now();
        proc.close().unwrap();
        assert!(cleanup_start.elapsed() <= Duration::from_millis(2100));
        drop(proc);
        // Allow a killed grandchild to be reaped by launchd before probing it.
        thread::sleep(Duration::from_millis(100));
        // SAFETY: signal zero only probes this fixture-reported PID, never sends a signal.
        let survived = unsafe { libc::kill(pid, 0) } == 0;
        drop(expiry);
        assert!(
            !survived,
            "detached setsid/double-fork child survived {mode}"
        );
    }
    #[test]
    fn sec1_detached_child_success() {
        detached_case("success");
    }
    #[test]
    fn sec1_detached_child_failure() {
        detached_case("failure");
    }
    #[test]
    fn sec1_detached_child_cancel() {
        detached_case("cancel");
    }
    #[test]
    fn sec1_detached_child_timeout() {
        detached_case("timeout");
    }
}
