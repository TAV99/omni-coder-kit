//! Inherited sandbox permissions identify one local call, including detached descendants.
use super::*;
use std::{ffi::CString, io::Read};

pub(super) struct Markers {
    allowed: CString,
    denied: CString,
}
impl Markers {
    pub(super) fn new() -> Result<Self> {
        fn name() -> Result<CString> {
            let mut bytes = [0; 32];
            std::fs::File::open("/dev/urandom")?.read_exact(&mut bytes)?;
            Ok(CString::new(format!(
                "omni.mcp.{}",
                bytes.iter().map(|b| format!("{b:02x}")).collect::<String>()
            ))?)
        }
        let allowed = name()?;
        let denied = name()?;
        ensure!(allowed != denied, "MCP marker collision");
        Ok(Self { allowed, denied })
    }
    pub(super) fn rule(&self) -> String {
        format!(
            "(allow mach-lookup (global-name \"{}\"))\n",
            self.allowed.to_str().expect("ASCII marker")
        )
    }
    #[cfg(target_os = "macos")]
    pub(super) fn matches(&self, pid: libc::pid_t) -> bool {
        if pid <= 1 || pid == std::process::id() as i32 {
            return false;
        }
        // SAFETY: sandbox_check accepts a PID and NUL-terminated operation/name strings.
        // Only the exact allow/deny pair is authority to signal; errors are not matches.
        unsafe {
            let flags = 2 | SANDBOX_CHECK_NO_REPORT; // SANDBOX_FILTER_GLOBAL_NAME
            sandbox_check(pid, c"mach-lookup".as_ptr(), flags, self.allowed.as_ptr()) == 0
                && sandbox_check(pid, c"mach-lookup".as_ptr(), flags, self.denied.as_ptr()) == 1
        }
    }
    #[cfg(target_os = "macos")]
    pub(super) fn cleanup(&self, end: Instant) -> Result<()> {
        let mut empty = 0;
        let mut pids = vec![0i32; 1024];
        while Instant::now() < end {
            // PROC_UID_ONLY = 4 (libproc.h); proc_listpids returns bytes, not PID count.
            // SAFETY: writable allocation with the supplied byte capacity; geteuid has no preconditions.
            let bytes = unsafe {
                libc::proc_listpids(
                    4,
                    libc::geteuid(),
                    pids.as_mut_ptr().cast(),
                    (pids.len() * size_of::<i32>()) as i32,
                )
            };
            ensure!(bytes > 0, "MCP process inventory unavailable");
            let count = bytes as usize / size_of::<i32>();
            if count >= pids.len() {
                ensure!(pids.len() < 1_048_576, "MCP process inventory too large");
                pids.resize(pids.len() * 2, 0);
                continue;
            }
            let mut found = false;
            for &pid in &pids[..count] {
                ensure!(Instant::now() < end, "MCP cleanup timed out");
                if self.matches(pid) {
                    found = true;
                    // Recheck the inherited identity immediately before signalling.
                    if self.matches(pid) {
                        // SAFETY: matches excludes 0, 1, Core and every process failing either marker check.
                        let result = unsafe { libc::kill(pid, libc::SIGKILL) };
                        ensure!(
                            result == 0
                                || std::io::Error::last_os_error().raw_os_error()
                                    == Some(libc::ESRCH),
                            "MCP cleanup failed"
                        );
                    }
                }
            }
            empty = if found { 0 } else { empty + 1 };
            if empty == 2 {
                return Ok(());
            }
            std::thread::sleep(
                Duration::from_millis(5).min(end.saturating_duration_since(Instant::now())),
            );
        }
        bail!("MCP cleanup timed out")
    }
    #[cfg(not(target_os = "macos"))]
    pub(super) fn cleanup(&self, _: Instant) -> Result<()> {
        let _ = &self.denied;
        bail!("MCP sandbox unavailable")
    }
}

#[cfg(target_os = "macos")]
unsafe extern "C" {
    static SANDBOX_CHECK_NO_REPORT: libc::c_int;
    fn sandbox_check(
        pid: libc::pid_t,
        operation: *const libc::c_char,
        filter: libc::c_int,
        ...
    ) -> libc::c_int;
}

#[cfg(all(test, target_os = "macos"))]
mod sec1_tests {
    use super::*;
    use std::{
        io::Read,
        os::fd::AsRawFd,
        process::{Child, Command, Stdio},
    };
    struct Owned(Child);
    impl Drop for Owned {
        fn drop(&mut self) {
            let _ = self.0.kill();
            let _ = self.0.wait();
        }
    }
    fn process(policy: Option<String>, exe: &Path) -> Owned {
        let mut cmd = if let Some(policy) = policy {
            let mut cmd = Command::new("/usr/bin/sandbox-exec");
            cmd.args(["-p", &policy]).arg(exe);
            cmd
        } else {
            Command::new(exe)
        };
        cmd.env_clear()
            .current_dir("/")
            .stdin(Stdio::null())
            .stdout(Stdio::piped())
            .stderr(Stdio::null());
        let mut child = Owned(cmd.spawn().unwrap());
        let stdout = child.0.stdout.as_mut().unwrap();
        // SAFETY: stdout is an owned, live pipe.
        assert_eq!(
            unsafe { libc::fcntl(stdout.as_raw_fd(), libc::F_SETFL, libc::O_NONBLOCK) },
            0
        );
        let end = Instant::now() + Duration::from_secs(2);
        loop {
            let mut ready = [0];
            match stdout.read(&mut ready) {
                Ok(1) => {
                    assert_eq!(ready[0], b'R');
                    break;
                }
                Err(e) if e.kind() == std::io::ErrorKind::WouldBlock => (),
                result => panic!("marker control failed to start: {result:?}"),
            }
            assert!(Instant::now() < end, "marker control startup timed out");
            std::thread::sleep(Duration::from_millis(5));
        }
        child
    }
    #[test]
    fn marker_requires_this_calls_exact_allow_deny_pair() {
        let dir = crate::private_scratch().unwrap();
        let root = dir.path().canonicalize().unwrap();
        let source = root.join("wait.c");
        let exe = root.join("wait");
        std::fs::write(
            &source,
            "#include <unistd.h>\nint main(void){alarm(6);write(1,\"R\",1);for(;;)pause();}\n",
        )
        .unwrap();
        let mut cc = Command::new("/usr/bin/cc");
        cc.arg(&source).arg("-o").arg(&exe);
        let (status, _, _) = crate::provider::capture_process(
            cc,
            "",
            &AtomicBool::new(false),
            Duration::from_secs(20),
        )
        .unwrap();
        assert!(status.success());
        let ours = Markers::new().unwrap();
        let other = Markers::new().unwrap();
        let profile = |marker: &Markers| {
            format!(
                "(version 1)(deny default)(allow process-exec (literal \"{}\"))(allow file-read* (literal \"/\") (subpath \"/usr/lib\") (subpath \"/System\") (literal \"{}\"))(allow sysctl-read file-read-metadata){}",
                exe.display(),
                exe.display(),
                marker.rule()
            )
        };
        let unsandboxed = process(None, &exe);
        let default = process(Some("(version 1)(allow default)".into()), &exe);
        let theirs = process(Some(profile(&other)), &exe);
        let owned = process(Some(profile(&ours)), &exe);
        assert!(!ours.matches(0));
        assert!(!ours.matches(1));
        assert!(!ours.matches(std::process::id() as i32));
        for child in [&unsandboxed, &default, &theirs] {
            assert!(!ours.matches(child.0.id() as i32));
        }
        assert!(ours.matches(owned.0.id() as i32));
        assert!(!other.matches(owned.0.id() as i32));
        // Reap the positive control as soon as cleanup kills it, just as Process::close
        // reaps its direct child. A retained zombie must not be a fixture artifact.
        let cleanup = std::thread::scope(|scope| {
            let reaper = scope.spawn(move || {
                let mut owned = owned;
                owned.0.wait().unwrap()
            });
            let result = ours.cleanup(Instant::now() + Duration::from_secs(2));
            reaper.join().unwrap();
            result
        });
        cleanup.unwrap();
        // Negative controls must still be alive after the real inventory/kill scan.
        for mut child in [unsandboxed, default, theirs] {
            assert!(child.0.try_wait().unwrap().is_none());
        }
    }
}
