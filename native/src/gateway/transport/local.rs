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
    cancel: &'a AtomicBool,
    deadline: Instant,
    _temp: tempfile::TempDir,
    pending: Vec<u8>,
    size: usize,
}

impl Drop for Process<'_> {
    fn drop(&mut self) {
        // SAFETY: group leader has not been reaped so its PID cannot be reused.
        unsafe {
            libc::kill(-(self.child.id() as i32), libc::SIGKILL);
        }
        let _ = self.child.wait();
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
        let proc = Self {
            child: cmd.spawn()?,
            cancel,
            deadline,
            _temp: tmp,
            pending: vec![],
            size: 0,
        };
        nonblocking(proc.child.stdin.as_ref().unwrap())?;
        nonblocking(proc.child.stdout.as_ref().unwrap())?;
        Ok(proc)
    }
    fn check(&self) -> Result<()> {
        ensure!(
            !self.cancel.load(Ordering::Acquire) && Instant::now() < self.deadline,
            "MCP interrupted"
        );
        Ok(())
    }
    pub(super) fn exchange(&mut self, msg: &Value) -> Result<Value> {
        let mut bytes = serde_json::to_vec(msg)?;
        bytes.push(b'\n');
        let mut rest = bytes.as_slice();
        while !rest.is_empty() {
            self.check()?;
            match self.child.stdin.as_mut().unwrap().write(rest) {
                Ok(0) => bail!("MCP input closed"),
                Ok(n) => rest = &rest[n..],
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
