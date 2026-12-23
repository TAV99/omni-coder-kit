//! A separate owner for one sandboxed provider and its private directory.
//! The daemon owns the only write end. EOF covers cancellation, unwinding
//! and abrupt daemon exit without a durable PID registry.
use super::{binary, cli_request_mode, sandbox};
use anyhow::{Result, ensure};
use std::{
    env,
    io::{self, Write},
    os::{fd::AsRawFd, unix::process::CommandExt},
    process::{Child, Command, ExitStatus},
};

pub(super) fn command(
    provider: &str,
    model: &str,
    effort: &str,
    mode: &str,
) -> Result<(Command, io::PipeWriter)> {
    binary(provider)?;
    let (reader, mut writer) = io::pipe()?;
    let mut command = Command::new(env::current_exe()?);
    command
        .env_clear()
        .arg("__provider_owner")
        .arg(reader.as_raw_fd().to_string())
        .args([provider, model, effort, mode]);
    for key in ["HOME", "USER", "PATH", "TMPDIR"] {
        if let Some(value) = env::var_os(key) {
            command.env(key, value);
        }
    }
    // SAFETY: fcntl is async-signal-safe. Only the forked child changes
    // close-on-exec. Concurrent provider launches cannot inherit our writer.
    unsafe {
        command.pre_exec(move || {
            if libc::fcntl(reader.as_raw_fd(), libc::F_SETFD, 0) == -1 {
                return Err(io::Error::last_os_error());
            }
            Ok(())
        });
    }
    writer.write_all(b"G")?;
    Ok((command, writer))
}

fn disconnected(fd: i32, timeout: i32) -> bool {
    let mut event = libc::pollfd {
        fd,
        events: libc::POLLIN,
        revents: 0,
    };
    // SAFETY: poll receives a single initialized entry. Any data, hangup
    // or descriptor error ends the lease.
    let n = unsafe { libc::poll(&mut event, 1, timeout) };
    n > 0 || (n < 0 && io::Error::last_os_error().kind() != io::ErrorKind::Interrupted)
}

pub(super) fn supervise(child: &mut Child, fd: i32) -> io::Result<ExitStatus> {
    let pid = child.id() as libc::pid_t;
    loop {
        // SAFETY: WNOWAIT leaves our direct child unreaped, reserving its
        // process group ID until descendants holding output pipes are stopped.
        let mut info: libc::siginfo_t = unsafe { std::mem::zeroed() };
        let rc = unsafe {
            libc::waitid(
                libc::P_PID,
                pid as _,
                &mut info,
                libc::WEXITED | libc::WNOHANG | libc::WNOWAIT,
            )
        };
        if rc < 0 {
            let error = io::Error::last_os_error();
            if error.kind() == io::ErrorKind::Interrupted {
                continue;
            }
            if error.raw_os_error() == Some(libc::ECHILD) {
                return Err(error);
            }
            break;
        }
        if info.si_pid == pid || disconnected(fd, 10) {
            break;
        }
    }
    // SAFETY: process_group(0) created this group for our unreaped child.
    unsafe {
        libc::kill(-pid, libc::SIGKILL);
    }
    child.wait()
}

// Internal re-entry for the same executable. Never accept a command, path,
// scratch directory, process ID or prompt as an argument to the owner.
#[doc(hidden)]
pub fn provider_owner(args: &[String]) -> Result<i32> {
    let [fd, provider, model, effort, mode] = args else {
        anyhow::bail!("Invalid provider owner")
    };
    ensure!(crate::valid_model(model), "Invalid model ID");
    ensure!(super::catalog::valid_effort(effort), "Invalid effort");
    let fd: i32 = fd.parse()?;
    let mut marker = 0u8;
    // SAFETY: the descriptor is validated by the kernel. The marker is a
    // single writable byte. Do not pass the control pipe into the sandbox.
    ensure!(
        fd > 2
            && unsafe {
                libc::fcntl(fd, libc::F_SETFD, libc::FD_CLOEXEC) == 0
                    && libc::read(fd, (&mut marker as *mut u8).cast(), 1) == 1
            }
            && marker == b'G'
            && !disconnected(fd, 0),
        "Missing provider owner pipe"
    );
    let scratch = crate::private_scratch()?;
    let mut cmd = sandbox(&binary(provider)?, provider, scratch.path())?;
    match mode.as_str() {
        "probe" => {
            cmd.arg("--version");
        }
        "turn" | "stream" => {
            cli_request_mode(
                &mut cmd,
                provider,
                model,
                effort,
                scratch.path(),
                mode == "stream",
            )?;
        }
        "discovery" => {
            super::cli_discovery_request_mode(&mut cmd, provider, model, effort, scratch.path())?;
        }
        "status" | "models" if model.is_empty() && effort.is_empty() => {
            cmd.args(if mode == "status" {
                super::check::status_args(provider)?
            } else {
                super::check::models_args(provider)?
            });
        }
        _ => anyhow::bail!("Invalid provider mode"),
    }
    let mut child = cmd.process_group(0).spawn()?;
    let status = supervise(&mut child, fd)?;
    scratch.close()?;
    let code = super::owner_code(status);
    Ok(if mode == "status" {
        super::check::status_code(code)
    } else {
        code
    })
}
