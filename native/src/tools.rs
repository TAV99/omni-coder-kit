//! Explicit, one-shot access to vetted local adapters during Lead planning.
use crate::{context, workspace::hash};
use anyhow::{Context, Result, ensure};
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};
use std::{
    collections::HashSet,
    fs::OpenOptions,
    io::Read,
    os::unix::fs::{MetadataExt, OpenOptionsExt},
    path::{Path, PathBuf},
    sync::atomic::AtomicBool,
};

mod mcp;
mod plugin;
mod runner;

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Registry {
    adapters: Vec<Adapter>,
}

#[derive(Deserialize, Serialize)]
#[serde(deny_unknown_fields)]
struct Adapter {
    adapter: String,
    transport: String,
    operation: String,
    access: String,
    executable: PathBuf,
    sha256: String,
    arguments: Vec<String>,
    inputs: Vec<String>,
    result: String,
}

fn identifier(key: &str) -> bool {
    context::skill_name(key) && context::check_text(key).is_ok()
}

// Validate the opened inode. Never run a path supplied by a project or client.
fn read_owned(path: &Path, project: &Path, registry: bool) -> Result<Vec<u8>> {
    ensure!(
        path.is_absolute()
            && !path.starts_with(project)
            && path.canonicalize()?.as_os_str() == path.as_os_str(),
        "Untrusted tool path"
    );
    #[cfg(target_os = "macos")]
    let flag = libc::O_NOFOLLOW_ANY;
    #[cfg(not(target_os = "macos"))]
    let flag = libc::O_NOFOLLOW;
    let file = OpenOptions::new()
        .read(true)
        .custom_flags(flag | libc::O_NONBLOCK)
        .open(path)?;
    let m = file.metadata()?;
    // SAFETY: geteuid takes no arguments and has no preconditions.
    ensure!(
        m.is_file()
            && m.nlink() == 1
            && m.uid() == unsafe { libc::geteuid() }
            && if registry {
                m.mode() & 0o7177 == 0
            } else {
                m.mode() & 0o7022 == 0 && m.mode() & 0o100 != 0
            },
        "Unsafe tool file"
    );
    let max = if registry { 65536 } else { 32 * 1024 * 1024 };
    ensure!(m.len() <= max, "Tool file too large");
    let mut bytes = Vec::new();
    file.take(max + 1).read_to_end(&mut bytes)?;
    ensure!(bytes.len() as u64 == m.len(), "Tool file changed");
    Ok(bytes)
}

fn read_registry(home: &Path, project: &Path) -> Result<Vec<Adapter>> {
    crate::client::private_dir(home)?;
    ensure!(
        project.canonicalize()?.as_os_str() == project.as_os_str(),
        "Project moved"
    );
    let registry: Registry =
        serde_json::from_slice(&read_owned(&home.join("tools.json"), project, true)?)?;
    let mut names = HashSet::new();
    ensure!(registry.adapters.len() <= 8, "Too many adapters");
    for a in &registry.adapters {
        ensure!(
            identifier(&a.adapter) && identifier(&a.operation) && names.insert(&a.adapter),
            "Invalid tool identifier"
        );
    }
    Ok(registry.adapters)
}

impl Adapter {
    fn binary(&self, project: &Path) -> Result<Vec<u8>> {
        ensure!(
            self.access == "read_only"
                && self.result == "text"
                && matches!(self.transport.as_str(), "plugin_json" | "mcp_stdio"),
            "Unsupported tool contract"
        );
        let mut keys = HashSet::new();
        ensure!(
            self.arguments.len() <= 16
                && self
                    .arguments
                    .iter()
                    .all(|k| k != "inputs" && identifier(k) && keys.insert(k)),
            "Invalid allowed arguments"
        );
        let mut paths = HashSet::new();
        ensure!(
            self.inputs.len() <= 32
                && self.inputs.iter().all(|s| s.len() <= 240
                    && s.split('/').all(|c| !c.is_empty() && context::eligible(c))
                    && paths.insert(s)),
            "Invalid input paths"
        );
        let bytes = read_owned(&self.executable, project, false)?;
        ensure!(
            runner::valid_image(&bytes, &self.sha256),
            "Executable not verified"
        );
        Ok(bytes)
    }

    fn select(&self, source: &Value) -> Result<Value> {
        let mut inputs = json!({});
        for name in &self.inputs {
            let text = source[name].as_str().context("Outside Lead scope")?;
            context::check_text(text)?;
            inputs[name] = json!(text);
        }
        ensure!(inputs.to_string().len() <= 16384, "Oversized inputs");
        Ok(inputs)
    }

    fn digest(&self) -> String {
        hash(serde_json::to_vec(self).expect("Adapter decoded from UTF-8 JSON"))
    }
    fn public(&self) -> Value {
        json!({"adapter":self.adapter,"operation":self.operation,"arguments":self.arguments,"transport":self.transport,"access":self.access,"sha256":self.sha256,"adapter_digest":self.digest()})
    }
}

pub(crate) fn inventory(home: &Path, project: &Path, source: Option<&Value>) -> Value {
    let Ok(adapters) = read_registry(home, project) else {
        let state = if home
            .join("tools.json")
            .symlink_metadata()
            .is_err_and(|e| e.kind() == std::io::ErrorKind::NotFound)
        {
            "absent"
        } else {
            "blocked"
        };
        return json!({"registry":state,"adapters":[]});
    };
    let adapters: Vec<_> = adapters
        .iter()
        .map(|a| {
            let mut item = json!({"adapter":a.adapter,"operation":a.operation,"state":"blocked"});
            if a.binary(project).is_ok() && source.is_none_or(|s| a.select(s).is_ok()) {
                item = a.public();
                item["state"] = json!(if runner::available() {
                    "trusted"
                } else {
                    "unavailable"
                });
            }
            item
        })
        .collect();
    json!({"registry":"ok","adapters":adapters})
}

struct Prepared {
    gate: Value,
    binary: Vec<u8>,
    inputs: Value,
}

fn prepare(
    home: &Path,
    project: &Path,
    id: i64,
    version: u64,
    call: &Value,
    source: &Value,
) -> Result<Prepared> {
    ensure!(runner::available(), "Isolation unavailable");
    let a = read_registry(home, project)?
        .into_iter()
        .find(|a| call["adapter"] == a.adapter && call["operation"] == a.operation)
        .context("Unknown adapter")?;
    let args = call["arguments"]
        .as_object()
        .context("Expected arguments")?;
    ensure!(
        call.as_object().is_some_and(|c| c.len() == 3)
            && args.len() == a.arguments.len()
            && a.arguments
                .iter()
                .all(|k| args
                    .get(k)
                    .and_then(Value::as_str)
                    .is_some_and(|v| !v.trim().is_empty()
                        && !v.chars().any(char::is_control)
                        && context::check_text(v).is_ok())),
        "Invalid tool arguments"
    );
    let binary = a.binary(project)?;
    let inputs = a.select(source)?;
    let document = json!({"operation":a.operation,"arguments":args,"inputs":inputs});
    ensure!(
        document.to_string().len() <= 16384,
        "Oversized tool request"
    );
    let mut gate = json!({"id":id,"kind":"tool","role":"lead","request_id":format!("t{version}"),"version":version,
        "adapter":a.adapter,"transport":a.transport,"operation":a.operation,"access":a.access,"arguments":args,"inputs":a.inputs,
        "timeout_ms":10000,"sha256":a.sha256,"input_digest":hash(inputs.to_string()),"argument_digest":hash(serde_json::to_vec(args)?),
        "adapter_digest":a.digest(),"project_digest":hash(project.as_os_str().as_encoded_bytes())});
    gate["request_digest"] = json!(hash(gate.to_string()));
    Ok(Prepared {
        gate,
        binary,
        inputs,
    })
}

// Re-open only the previewed paths and compare against the original snapshot.
// Dispatch uses the verified bytes, never the executable path.
pub(crate) fn recheck(home: &Path, project: &Path, gate: &Value) -> Result<()> {
    verified(home, project, gate).map(drop)
}
fn verified(home: &Path, project: &Path, gate: &Value) -> Result<Prepared> {
    let mut source = json!({});
    let mut budget = 16384;
    for name in gate["inputs"].as_array().context("Invalid input list")? {
        let name = name.as_str().context("Missing path")?;
        let path = context::checked_path(project, Path::new(name))?;
        source[name] = json!(context::read_text(&path, &mut budget)?);
    }
    let call = json!({"adapter":gate["adapter"],"operation":gate["operation"],"arguments":gate["arguments"]});
    let prepared = prepare(
        home,
        project,
        gate["id"].as_i64().context("Missing run")?,
        gate["version"].as_u64().context("Missing version")?,
        &call,
        &source,
    )?;
    ensure!(&prepared.gate == gate, "Tool request expired");
    Ok(prepared)
}

impl Prepared {
    fn run(self, cancel: &AtomicBool) -> Result<String> {
        let gate = &self.gate;
        let exchange = if gate["transport"] == "mcp_stdio" {
            mcp::exchange
        } else {
            plugin::exchange
        };
        let text = runner::run(
            &self.binary,
            gate["sha256"].as_str().context("Missing pin")?,
            cancel,
            |io| {
                exchange(
                    io,
                    gate["operation"].as_str().context("Missing operation")?,
                    &gate["arguments"],
                    &self.inputs,
                )
            },
        )?;
        ensure!(
            !text.trim().is_empty() && text.len() <= 32768 && !text.contains('\0'),
            "Invalid tool result"
        );
        context::check_text(&text)?;
        Ok(text)
    }
}
#[cfg(all(test, target_os = "macos"))]
mod tests {
    use super::*;
    use std::{
        fs,
        os::unix::fs::{PermissionsExt, symlink},
    };

    #[test]
    fn p12_tool_policy() -> Result<()> {
        let dir = tempfile::tempdir()?;
        let root = dir.path().canonicalize()?;
        let home = root.join("state");
        let project = root.join("project");
        fs::create_dir(&home)?;
        fs::set_permissions(&home, fs::Permissions::from_mode(0o700))?;
        fs::create_dir(&project)?;
        let exe = root.join("trusted");
        fs::copy("/usr/bin/true", &exe)?;
        let config = home.join("tools.json");
        let path = "guide.md";
        fs::write(project.join(path), "guide")?;
        let source = json!({"guide.md":"guide"});
        let registry = json!({"adapters":[{"adapter":"docs","transport":"plugin_json","executable":exe,"operation":"search","arguments":["query"],"inputs":[path],"result":"text","access":"read_only","sha256":hash(fs::read(&exe)?)}]});
        let call = json!({"adapter":"docs","operation":"search","arguments":{"query":"checkout"}});
        let resolve = |call: &Value| prepare(&home, &project, 1, 1, call, &source);
        fs::write(project.join(".mcp.json"), registry.to_string())?;
        assert!(resolve(&call).is_err());
        fs::write(&config, registry.to_string())?;
        fs::set_permissions(&config, fs::Permissions::from_mode(0o644))?;
        assert!(resolve(&call).is_err());
        fs::set_permissions(&config, fs::Permissions::from_mode(0o600))?;
        let approved = resolve(&call)?.gate;
        for args in [
            json!({"query":"x","extra":"no"}),
            json!({"query":2}),
            json!({"query":"password=abc"}),
            json!({}),
            json!({"query":"x".repeat(17000)}),
        ] {
            let mut bad = call.clone();
            bad["arguments"] = args;
            assert!(resolve(&bad).is_err());
        }
        for (key, value) in [
            ("executable", json!(project.join("run"))),
            ("inputs", json!(["other.md"])),
            ("access", json!("write")),
            ("transport", json!("https")),
            ("result", json!("file")),
        ] {
            let mut bad = registry.clone();
            bad["adapters"][0][key] = value;
            fs::write(&config, bad.to_string())?;
            assert!(resolve(&call).is_err());
        }
        fs::write(&config, registry.to_string())?;
        fs::write(project.join(path), "different")?;
        assert!(recheck(&home, &project, &approved).is_err());
        fs::write(project.join(path), "guide")?;
        recheck(&home, &project, &approved)?;
        fs::rename(&exe, root.join("prior"))?;
        symlink(root.join("prior"), &exe)?;
        assert!(resolve(&call).is_err());
        fs::remove_file(&exe)?;
        fs::copy("/usr/bin/false", &exe)?;
        assert!(recheck(&home, &project, &approved).is_err());
        fs::rename(&config, root.join("original"))?;
        symlink(root.join("original"), config)?;
        assert!(read_registry(&home, &project).is_err());
        Ok(())
    }
}

mod planning;
pub(crate) use planning::{Planning, decode};

pub(crate) fn summary(value: &Value) -> Value {
    let mut item = json!({});
    for field in [
        "request_id",
        "version",
        "adapter",
        "operation",
        "transport",
        "state",
        "decision",
        "result_digest",
    ] {
        if let Some(v) = value.get(field) {
            item[field] = v.clone();
        }
    }
    item
}

pub(crate) fn receipt(p: &Value, replayed: bool) -> Value {
    json!({"id":p["id"],"request_id":p["request_id"],"version":p["version"],"decision":p["decision"],"accepted":true,"replayed":replayed})
}
