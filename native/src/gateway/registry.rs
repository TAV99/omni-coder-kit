//! Each installed server belongs to one project. Discovery never spawns a
//! process, enables a tool, writes provider files or reads Keychain.
use super::*;
use crate::workspace::hash;
use std::{
    collections::HashMap,
    fs::{File, OpenOptions},
    io::{Read, Write},
    os::unix::fs::{MetadataExt, OpenOptionsExt},
};
mod discovery;

const MAX: usize = 2 * 1024 * 1024;
#[cfg(test)]
mod run_tests;
#[cfg(test)]
mod tests;

fn visible(text: &str) -> bool {
    !text.is_empty() && text.len() <= 512 && !text.chars().any(|c| c.is_control() || matches!(c,'\u{061c}'|'\u{200b}'..='\u{200f}'|'\u{2028}'..='\u{202e}'|'\u{2060}'..='\u{206f}'|'\u{feff}'))
}

fn identity(project: &Path) -> Result<String> {
    ensure!(
        project.is_absolute()
            && project.canonicalize()?.as_os_str() == project.as_os_str()
            && project.is_dir(),
        "Invalid project"
    );
    let m = project.metadata()?;
    Ok(hash(serde_json::to_vec(&(project, m.dev(), m.ino()))?))
}

fn open(path: &Path) -> std::io::Result<File> {
    #[cfg(target_os = "macos")]
    let flags = libc::O_NOFOLLOW_ANY;
    #[cfg(not(target_os = "macos"))]
    let flags = libc::O_NOFOLLOW;
    OpenOptions::new()
        .read(true)
        .custom_flags(flags | libc::O_NONBLOCK)
        .open(path)
}

fn read_file(path: &Path, private: bool) -> Result<Vec<u8>> {
    let file = open(path)?;
    let m = file.metadata()?;
    // SAFETY: geteuid reads the effective user id with no preconditions.
    ensure!(
        m.is_file()
            && m.nlink() == 1
            && m.uid() == unsafe { libc::geteuid() }
            && m.mode() & if private { 0o7177 } else { 0o7022 } == 0
            && m.len() <= MAX as u64,
        "Unsafe MCP file"
    );
    let mut bytes = vec![];
    file.take(MAX as u64 + 1).read_to_end(&mut bytes)?;
    ensure!(bytes.len() == m.len() as usize, "Changed MCP file");
    Ok(bytes)
}

fn is_npx(path: &Path) -> bool {
    matches!(
        path.file_name().and_then(|s| s.to_str()),
        Some("npx" | "npx-cli.js")
    )
}

fn runtime(server: &Server) -> Result<String> {
    image_digest(server, &mut HashMap::new())
}

// The cache lives only during one passive scan. Every invocation reopens the
// approved files and verifies their bytes independently.
fn image_digest(server: &Server, files_seen: &mut HashMap<PathBuf, String>) -> Result<String> {
    use sha2::{Digest, Sha256};
    let mut digests = vec![];
    if let Some(cmd) = &server.command {
        let mut files = vec![cmd.clone()];
        if is_npx(cmd) {
            files.push(transport::node_for_npx(cmd)?);
        }
        files.extend(
            server
                .args
                .iter()
                .map(PathBuf::from)
                .filter(|p| p.is_absolute()),
        );
        ensure!(files.len() <= 4, "Too many script files");
        for path in files {
            if let Some(digest) = files_seen.get(&path) {
                digests.push((path, digest.clone()));
                continue;
            }
            let f = open(&path)?;
            let meta = f.metadata()?;
            // SAFETY: geteuid has no preconditions.
            ensure!(
                meta.is_file()
                    && (meta.uid() == 0 || meta.uid() == unsafe { libc::geteuid() })
                    && meta.mode() & 0o6022 == 0
                    && (path != *cmd || meta.mode() & 0o111 != 0)
                    && meta.len() <= 256 * 1024 * 1024,
                "Unsafe executable or script"
            );
            let mut h = Sha256::new();
            ensure!(
                std::io::copy(&mut f.take(meta.len() + 1), &mut h)? == meta.len(),
                "Changed executable or script"
            );
            let digest = format!("{:x}", h.finalize());
            files_seen.insert(path.clone(), digest.clone());
            digests.push((path, digest));
        }
    }
    Ok(hash(serde_json::to_vec(&digests)?))
}

fn server_id(project: &Path, server: &Server, image: &str) -> Result<String> {
    Ok(hash(serde_json::to_vec(&(
        identity(project)?,
        &server.name,
        &server.origin,
        &server.command,
        &server.args,
        &server.url,
        &server.env,
        &server.headers,
        image,
    ))?))
}

fn fingerprint(server: &Server, nonce: &str, image: &str) -> Result<String> {
    let mut state = server.clone();
    state.pin.clear();
    Ok(format!(
        "{nonce}:{image}:{}",
        hash(serde_json::to_vec(&(nonce, image, state))?)
    ))
}

fn check_state(server: &Server) -> Result<&str> {
    let mut fields = server.pin.split(':');
    let nonce = fields.next().context("Missing revision")?;
    let image = fields.next().context("Missing runtime")?;
    ensure!(
        server.pin == fingerprint(server, nonce, image)?,
        "Invalid MCP revision"
    );
    Ok(image)
}

fn rotate(server: &mut Server) -> Result<()> {
    let image = server.pin.split(':').nth(1).context("Missing runtime")?;
    server.pin = fingerprint(server, &hash(&server.pin), image)?;
    Ok(())
}

pub(super) fn verify(server: &Server) -> Result<()> {
    ensure!(
        check_state(server)? == runtime(server)?,
        "MCP runtime changed. Remove and import again"
    );
    Ok(())
}

#[derive(Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
struct Registry {
    servers: Vec<Server>,
    limit: usize,
}

fn location(home: &Path, project: &Path) -> Result<PathBuf> {
    crate::client::private_dir(home)?;
    Ok(home.join(format!("mcp-{}.json", identity(project)?)))
}

pub(super) fn load(home: &Path, project: &Path) -> Result<(Vec<Server>, usize)> {
    let path = location(home, project)?;
    if !path.try_exists()? {
        return Ok((vec![], 3));
    }
    let r: Registry =
        serde_json::from_slice(&read_file(&path, true)?).context("Invalid MCP registry")?;
    ensure!(
        (1..=3).contains(&r.limit) && r.servers.len() <= 32,
        "Invalid MCP limits"
    );
    for s in &r.servers {
        ensure!(
            s.id == server_id(project, s, check_state(s)?)?,
            "Invalid MCP project binding"
        );
    }
    Ok((r.servers, r.limit))
}

fn save(home: &Path, project: &Path, registry: &Registry) -> Result<()> {
    let bytes = serde_json::to_vec(registry)?;
    ensure!(
        registry.servers.len() <= 32 && bytes.len() <= MAX,
        "MCP registry full"
    );
    let mut f = tempfile::NamedTempFile::new_in(home)?;
    f.write_all(&bytes)?;
    f.as_file().sync_all()?;
    f.persist(location(home, project)?)?;
    Ok(())
}

fn found(project: &Path) -> Vec<Server> {
    std::env::var_os("HOME")
        .map(PathBuf::from)
        .filter(|p| p.is_absolute())
        .map(|p| discovery::scan(&p, project))
        .unwrap_or_default()
}

// A package resolver or interpreter can execute code outside the hashed file.
// Keep those tools available with a fresh confirmation on each invocation.
fn standing_eligible(server: &Server) -> bool {
    let Some(path) = server.command.as_deref() else {
        return server.url.is_some();
    };
    let name = path
        .file_name()
        .unwrap_or_default()
        .to_string_lossy()
        .to_ascii_lowercase();
    if is_npx(path)
        || [
            "node", "python", "ruby", "perl", "deno", "bun", "java", "php", "swift",
        ]
        .iter()
        .any(|prefix| name.starts_with(prefix))
        || server.args.iter().any(|arg| Path::new(arg).is_absolute())
    {
        return false;
    }
    let mut header = [0u8; 4];
    open(path)
        .and_then(|mut f| f.read_exact(&mut header))
        .is_ok()
        && matches!(
            u32::from_be_bytes(header),
            0xcffaedfe | 0xcafebabe | 0xcafebabf
        )
}

fn row(server: &Server) -> Value {
    let mut v = json!(server);
    v["standing_eligible"] = json!(standing_eligible(server));
    v
}

pub(super) fn inventory(home: &Path, project: &Path) -> Result<Value> {
    let (servers, limit) = load(home, project)?;
    let found = found(project)
        .into_iter()
        .filter(|s| !servers.iter().any(|v| v.id == s.id))
        .collect::<Vec<_>>();
    Ok(
        json!({"servers":servers.iter().map(row).collect::<Vec<_>>(),"limit":limit,"found":found.iter().map(row).collect::<Vec<_>>()}),
    )
}

fn select(servers: &[Server], req: &Configure) -> Result<usize> {
    servers
        .iter()
        .position(|s| Some(&s.id) == req.id.as_ref() && Some(&s.pin) == req.pin.as_ref())
        .context("MCP configuration changed. Refresh Tools")
}

fn review_server(home: &Path, req: &Configure) -> Result<Server> {
    match req.action.as_str() {
        "add" => discovery::manual(
            &req.project,
            req.value.as_deref().context("Missing server")?,
        ),
        "import" => {
            let servers = found(&req.project);
            Ok(servers[select(&servers, req)?].clone())
        }
        _ => {
            let (servers, _) = load(home, &req.project)?;
            Ok(servers[select(&servers, req)?].clone())
        }
    }
}

pub(super) fn review(home: &Path, req: &Configure) -> Result<String> {
    ensure!(
        visible(req.project.to_str().unwrap_or("")),
        "Unsafe project path"
    );
    identity(&req.project)?;
    let mut text = format!("{} · {}", req.project.display(), req.action);
    if req.action == "limit" {
        return Ok(format!("{text} · {}", req.limit.context("Missing limit")?));
    }
    let s = review_server(home, req)?;
    let endpoint = if let Some(cmd) = &s.command {
        format!("{} {}", cmd.display(), json!(s.args))
    } else {
        s.url.clone().context("Missing endpoint")?
    };
    text.push_str(&format!("\n{} · {}\n{}", s.origin, s.name, endpoint));
    for field in [&req.role, &req.operation, &req.key].into_iter().flatten() {
        ensure!(discovery::label(field), "Invalid MCP label");
        text.push_str(&format!("\n{field}"));
    }
    if let Some(enabled) = req.enabled {
        text.push_str(if enabled { " · ON" } else { " · OFF" });
    }
    if req.action == "grant" && req.enabled == Some(true) {
        text.push_str("\nChỉ đọc do máy chủ tự báo cáo; Omni không thể xác minh.");
    }
    ensure!(
        visible(&req.action) && text.len() <= 1600,
        "Unsafe MCP request"
    );
    Ok(text)
}

fn change(s: &mut Server, req: &Configure) -> Result<()> {
    let enabled = req.enabled.context("Missing permission decision")?;
    if enabled {
        verify(s)?;
    }
    if req.action == "enable" {
        s.enabled = enabled;
        if !enabled {
            s.grants.clear();
        }
        return Ok(());
    }
    let role = req.role.clone().context("Missing role")?;
    ensure!(
        matches!(role.as_str(), "lead" | "worker" | "reviewer"),
        "Unknown MCP role"
    );
    if req.action == "role" {
        s.roles.retain(|r| r != &role);
        if enabled {
            s.roles.push(role);
        } else {
            s.grants.retain(|g| g.role != role);
        }
    } else {
        let operation = req.operation.clone().context("Missing operation")?;
        s.grants
            .retain(|g| g.role != role || g.operation != operation);
        if enabled {
            ensure!(
                s.roles.contains(&role)
                    && s.tools.iter().any(|t| t.name == operation && t.read_only)
                    && standing_eligible(s),
                "Only reviewed, pinned read-only tools qualify"
            );
            s.grants.push(Grant { role, operation });
        }
    }
    Ok(())
}

pub(super) fn configure(home: &Path, req: Configure) -> Result<()> {
    // The gateway holds CONFIG across review, approval and this mutation.
    let project = &req.project;
    ensure!(
        visible(project.to_str().unwrap_or("")),
        "Unsafe project path"
    );
    let (servers, limit) = load(home, project)?;
    let mut r = Registry { servers, limit };
    match req.action.as_str() {
        "limit" => {
            r.limit = req
                .limit
                .filter(|n| (1..=3).contains(n))
                .context("Choose a limit from 1 to 3")?
        }
        "add" | "import" => {
            let mut s = review_server(home, &req)?;
            ensure!(!r.servers.iter().any(|a| a.id == s.id), "Already imported");
            // A removed and reinstalled definition must never revive old requests.
            let nonce = std::time::SystemTime::now()
                .duration_since(std::time::UNIX_EPOCH)?
                .as_nanos()
                .to_string();
            s.pin = fingerprint(&s, &nonce, check_state(&s)?)?;
            r.servers.push(s);
        }
        _ => {
            let i = select(&r.servers, &req)?;
            let s = &mut r.servers[i];
            match req.action.as_str() {
                "refresh" => {
                    verify(s)?;
                    let tools = transport::list(s, &AtomicBool::new(false))?;
                    verify(s)?;
                    if serde_json::to_value(&tools)? != serde_json::to_value(&s.tools)? {
                        s.grants.clear();
                    }
                    s.tools = tools;
                }
                "role" | "grant" | "enable" => change(s, &req)?,
                "secret" | "authorize" | "remove" => {
                    // Revoke prior authority before an external account mutation.
                    if req.action != "remove" {
                        verify(s)?;
                    }
                    s.grants.clear();
                    s.enabled = false;
                    rotate(s)?;
                    save(home, project, &r)?;
                    let s = &r.servers[i];
                    if req.action == "authorize" {
                        return transport::authorize(s);
                    }
                    if req.action == "secret" {
                        let key = req.key.as_deref().context("Missing credential key")?;
                        ensure!(
                            s.headers.iter().chain(&s.env).any(|k| k == key),
                            "Unknown credential"
                        );
                        return transport::set_secret(
                            s,
                            key,
                            req.value.as_deref().context("Missing credential")?,
                        );
                    }
                    if s.url.is_some() || !s.env.is_empty() {
                        transport::clear_secrets(s)?;
                    }
                    r.servers.remove(i);
                    return save(home, project, &r);
                }
                _ => anyhow::bail!("Unknown MCP action"),
            }
            rotate(s)?;
        }
    }
    save(home, project, &r)
}
