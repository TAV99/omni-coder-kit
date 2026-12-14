//! One bounded JSON-RPC transaction per local socket connection.
use anyhow::{Context, Result, bail, ensure};
use serde_json::{Value, json};
use std::{
    env, fs,
    io::{BufRead, BufReader, Read, Write},
    os::unix::{fs::MetadataExt, net::UnixStream},
    path::{Path, PathBuf},
    time::Duration,
};
pub(crate) const MAX_REQUEST: usize = 256 * 1024;
pub(crate) const MAX_RESPONSE: usize = 4 * 1024 * 1024;

/// Decode a small CLI input with the same duplicate-key checks as the socket.
pub fn json_input(path: &Path) -> Result<Value> {
    let file = fs::File::open(path)?;
    ensure!(file.metadata()?.is_file(), "Expected a regular JSON file");
    let mut data = Vec::new();
    file.take(MAX_REQUEST as u64 + 1).read_to_end(&mut data)?;
    ensure!(
        data.len() <= MAX_REQUEST,
        "JSON file exceeds the request limit"
    );
    crate::strict_json::parse(&data)
}

pub fn home() -> Result<PathBuf> {
    let root = match env::var_os("OMNI_NATIVE_HOME") {
        Some(path) => PathBuf::from(path),
        None => PathBuf::from(env::var_os("HOME").context("Set HOME or OMNI_NATIVE_HOME")?)
            .join(".omni-native"),
    };
    ensure!(root.is_absolute(), "Expected an absolute data directory");
    Ok(root)
}

pub(crate) fn private_dir(home: &Path) -> Result<()> {
    let meta = fs::symlink_metadata(home)
        .context("Core data directory missing. Start omni-core serve first")?;
    // SAFETY: geteuid has no preconditions and does not mutate process state.
    ensure!(
        meta.is_dir() && meta.uid() == unsafe { libc::geteuid() } && meta.mode() & 0o077 == 0,
        "Core data directory must be a private owner-only directory (0700)"
    );
    Ok(())
}

pub(crate) fn read_frame(stream: &mut UnixStream, max: usize) -> Result<Vec<u8>> {
    let mut bytes = Vec::new();
    BufReader::new(stream.take((max + 1) as u64)).read_until(b'\n', &mut bytes)?;
    ensure!(
        bytes.len() <= max && bytes.last() == Some(&b'\n'),
        "Oversized or incomplete IPC message"
    );
    Ok(bytes)
}

pub fn request(home: &Path, method: &str, params: Value) -> Result<Value> {
    private_dir(home)?;
    let mut bytes = serde_json::to_vec(
        &json!({"jsonrpc":"2.0","id":1,"method":format!("v1.{method}"),"params":params}),
    )?;
    bytes.push(b'\n');
    ensure!(bytes.len() <= MAX_REQUEST, "Request too large");
    let mut stream = UnixStream::connect(home.join("core.sock"))
        .context("Core unavailable. Start omni-core serve")?;
    stream.set_write_timeout(Some(Duration::from_secs(4)))?;
    stream.set_read_timeout(Some(Duration::from_secs(30)))?;
    stream.write_all(&bytes)?;
    let mut response: Value = serde_json::from_slice(&read_frame(&mut stream, MAX_RESPONSE)?)?;
    ensure!(
        response["id"] == 1 && response["jsonrpc"] == "2.0",
        "Mismatched response"
    );
    if let Some(err) = response.get("error") {
        bail!(
            "{}",
            err["message"].as_str().unwrap_or("Core refused request")
        )
    }
    Ok(response
        .get_mut("result")
        .context("Missing response")?
        .take())
}
