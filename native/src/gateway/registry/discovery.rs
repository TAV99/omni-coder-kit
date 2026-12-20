//! Read only known per-user declarations. Values in env and headers are discarded
//! before we build either a discovery row or a persisted configuration.
use super::*;
use std::env;

const SOURCES: [(&str, &str, &str); 3] = [
    ("claude", ".claude.json", "mcpServers"),
    ("codex", ".codex/config.toml", "mcp_servers"),
    ("agy", ".gemini/config/mcp_config.json", "mcpServers"),
];

pub(super) fn label(s: &str) -> bool {
    (1..=100).contains(&s.len())
        && s.bytes()
            .all(|b| b.is_ascii_alphanumeric() || b"._-".contains(&b))
        && crate::context::check_text(s).is_ok()
}

fn keys(v: &Value, env: bool) -> Result<Vec<String>> {
    if v.is_null() {
        return Ok(vec![]);
    }
    let obj = v.as_object().context("Expected secret names")?;
    ensure!(obj.len() <= 16, "Too many secret names");
    let mut names: Vec<String> = vec![];
    for key in obj.keys() {
        let upper = key.to_ascii_uppercase();
        ensure!(
            label(key) && !names.iter().any(|name| name.eq_ignore_ascii_case(key)),
            "Invalid secret name"
        );
        if env {
            // Only inject credentials. Never allow an imported definition to
            // change the interpreter, module search path or runtime flags.
            ensure!(
                ["TOKEN", "KEY", "PASSWORD", "SECRET", "CREDENTIALS"]
                    .iter()
                    .any(|suffix| upper.ends_with(suffix))
                    && !["DYLD_", "LD_", "PYTHON", "NODE_", "NPM_", "BASH_", "GIT_"]
                        .iter()
                        .any(|prefix| upper.starts_with(prefix)),
                "Unsupported credential name"
            );
        } else {
            ensure!(
                !matches!(
                    upper.as_str(),
                    "HOST"
                        | "CONTENT-LENGTH"
                        | "TRANSFER-ENCODING"
                        | "CONNECTION"
                        | "UPGRADE"
                        | "PROXY-AUTHORIZATION"
                        | "COOKIE"
                        | "CONTENT-TYPE"
                        | "ACCEPT"
                        | "MCP-SESSION-ID"
                        | "MCP-PROTOCOL-VERSION"
                ),
                "Reserved header"
            );
        }
        names.push(key.clone());
    }
    Ok(names)
}

fn command(s: &str) -> Result<PathBuf> {
    let path = Path::new(s);
    let path = if path.is_absolute() {
        path.to_owned()
    } else {
        ensure!(label(s), "Invalid tool executable");
        env::split_paths(&env::var_os("PATH").unwrap_or_default())
            .filter(|d| d.is_absolute())
            .map(|d| d.join(path))
            .find(|p| p.is_file())
            .context("Tool executable missing")?
    };
    let path = path.canonicalize()?;
    ensure!(
        visible(path.to_str().context("Invalid executable path")?),
        "Unsafe executable path"
    );
    Ok(path)
}

fn args(cmd: &Path, row: &Value) -> Result<Vec<String>> {
    let input: Vec<String> = serde_json::from_value(row.get("args").cloned().unwrap_or(json!([])))
        .map_err(|_| anyhow::anyhow!("Invalid MCP arguments"))?;
    ensure!(input.len() <= 24, "Too many arguments");
    let name = cmd
        .file_name()
        .and_then(|p| p.to_str())
        .context("Invalid executable")?;
    ensure!(
        !matches!(
            name,
            "sh" | "bash"
                | "zsh"
                | "fish"
                | "dash"
                | "ksh"
                | "env"
                | "osascript"
                | "open"
                | "sudo"
                | "curl"
                | "ssh"
                | "xargs"
                | "launchctl"
        ),
        "Unsupported executable"
    );
    if is_npx(cmd) {
        let pkg = match input.as_slice() {
            [p] => p,
            [y, p] if y == "-y" || y == "--yes" => p,
            _ => anyhow::bail!("Expected npx package"),
        };
        let parts = pkg
            .split_once('/')
            .map_or(Some(pkg.as_str()), |(org, p)| {
                org.strip_prefix('@').filter(|s| label(s)).map(|_| p)
            })
            .context("Invalid npm scope")?;
        let (package, version) = parts.split_once('@').unwrap_or((parts, "latest"));
        ensure!(
            label(package)
                && !package.starts_with(['-', '.'])
                && label(version)
                && !version.starts_with('-'),
            "Invalid npm package"
        );
        return Ok(input);
    }
    for a in &input {
        ensure!(
            visible(a) && crate::context::check_text(a).is_ok(),
            "Unsafe argument"
        );
        if a.starts_with('/') {
            let p = Path::new(a);
            ensure!(
                p.canonicalize()? == p
                    && p.is_file()
                    && matches!(
                        p.extension().and_then(|s| s.to_str()),
                        Some("js" | "mjs" | "cjs" | "py")
                    ),
                "Expected a canonical script path"
            );
        } else {
            let lower = a.to_ascii_lowercase();
            ensure!(
                (matches!(
                    a.as_str(),
                    "stdio"
                        | "http"
                        | "serve"
                        | "mcp"
                        | "start"
                        | "--stdio"
                        | "--headless"
                        | "--verbose"
                        | "--transport"
                        | "--read-only"
                        | "--readonly"
                ) || (a.starts_with("--")
                    && label(a)
                    && ![
                        "key",
                        "token",
                        "pass",
                        "secret",
                        "auth",
                        "credential",
                        "cookie"
                    ]
                    .iter()
                    .any(|s| lower.contains(s))))
                    && a != "--no-sandbox",
                "Use named credentials instead of inline arguments"
            );
        }
    }
    Ok(input)
}

fn definition(
    project: &Path,
    origin: &str,
    name: &str,
    row: &Value,
    seen: &mut HashMap<PathBuf, String>,
) -> Result<Server> {
    ensure!(label(name), "Invalid server name");
    let mut server = Server {
        name: name.into(),
        origin: origin.into(),
        ..Server::default()
    };
    match (
        row.get("command"),
        row.get("url")
            .or_else(|| row.get("serverUrl"))
            .or_else(|| row.get("httpUrl")),
    ) {
        (Some(Value::String(s)), None) => {
            let cmd = command(s)?;
            server.args = args(&cmd, row)?;
            ensure!(
                !cmd.starts_with(project)
                    && !server
                        .args
                        .iter()
                        .any(|a| Path::new(a).starts_with(project)),
                "Project-local executable refused"
            );
            server.command = Some(cmd);
            server.env = keys(&row["env"], true)?;
        }
        (None, Some(Value::String(s))) => {
            let url = url::Url::parse(s)?;
            ensure!(
                visible(s)
                    && url.scheme() == "https"
                    && url.has_host()
                    && url.username().is_empty()
                    && url.password().is_none()
                    && url.query().is_none()
                    && url.fragment().is_none()
                    && !url.path().contains('%')
                    && url.path_segments().is_some_and(
                        |mut parts| parts.all(|p| p.is_empty() || (p.len() <= 40 && label(p)))
                    ),
                "Expected a public HTTPS endpoint without credentials"
            );
            server.url = Some(url.into());
            server.headers = keys(
                row.get("headers")
                    .or_else(|| row.get("http_headers"))
                    .unwrap_or(&Value::Null),
                false,
            )?;
            for key in keys(&row["env_http_headers"], false)? {
                ensure!(
                    !server.headers.iter().any(|s| s.eq_ignore_ascii_case(&key)),
                    "Duplicate header"
                );
                server.headers.push(key);
            }
            if row.get("bearer_token_env_var").is_some()
                && !server
                    .headers
                    .iter()
                    .any(|s| s.eq_ignore_ascii_case("Authorization"))
            {
                server.headers.push("Authorization".into());
            }
        }
        _ => anyhow::bail!("Expected a command or URL"),
    }
    let image = image_digest(&server, seen)?;
    server.id = server_id(project, &server, &image)?;
    server.pin = fingerprint(&server, "source", &image)?;
    Ok(server)
}

pub(super) fn manual(project: &Path, value: &str) -> Result<Server> {
    let parsed = crate::strict_json::parse(value.as_bytes())
        .map_err(|_| anyhow::anyhow!("Invalid MCP JSON"))?;
    let map = parsed["mcpServers"]
        .as_object()
        .filter(|m| m.len() == 1)
        .context("Expected one mcpServers entry")?;
    let (name, row) = map.iter().next().unwrap();
    definition(project, "manual", name, row, &mut HashMap::new())
}

fn source(path: &Path, key: &str) -> Result<Value> {
    let bytes = read_file(path, false)?;
    let value = if key == "mcp_servers" {
        toml::from_str::<Value>(std::str::from_utf8(&bytes)?)?
    } else {
        crate::strict_json::parse(&bytes)?
    };
    Ok(value.get(key).cloned().unwrap_or_default())
}

pub(super) fn scan(dir: &Path, project: &Path) -> Vec<Server> {
    let mut result = vec![];
    let mut seen = HashMap::new();
    for (origin, path, key) in SOURCES {
        if let Ok(Value::Object(map)) = source(&dir.join(path), key) {
            for (name, row) in map.iter().take(32) {
                if let Ok(server) = definition(project, origin, name, row, &mut seen) {
                    result.push(server);
                }
            }
        }
    }
    result
}
