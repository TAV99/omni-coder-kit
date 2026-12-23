//! Short-lived MCP sessions. No provider receives a transport handle or a credential.
use super::{Server, Tool};
use anyhow::{Context, Result, bail, ensure};
use serde_json::{Value, json};
use std::{
    path::{Path, PathBuf},
    sync::atomic::{AtomicBool, Ordering},
    time::{Duration, Instant},
};

mod local;
mod login;
mod ownership;
mod remote;
pub(super) use local::node_for_npx;
pub(super) use login::authorize;

fn account(server: &Server) -> String {
    format!("Omni.Native.MCP.{}", server.id)
}
fn check_secret(value: &str) -> Result<()> {
    ensure!(
        !value.is_empty() && value.len() <= 8192 && !value.chars().any(char::is_control),
        "Invalid MCP credential"
    );
    Ok(())
}

#[cfg(target_os = "macos")]
pub(super) fn set_secret(server: &Server, key: &str, value: &str) -> Result<()> {
    check_secret(value)?;
    ensure!(
        server.env.iter().chain(&server.headers).any(|k| k == key)
            || (server.url.is_some() && key == "Authorization"),
        "Undeclared credential"
    );
    security_framework::passwords::set_generic_password(&account(server), key, value.as_bytes())
        .map_err(|_| anyhow::anyhow!("Keychain storage failed"))
}

#[cfg(target_os = "macos")]
pub(super) fn clear_secrets(server: &Server) -> Result<()> {
    for key in server
        .env
        .iter()
        .chain(&server.headers)
        .map(String::as_str)
        .chain(["Authorization"])
    {
        if let Err(e) =
            security_framework::passwords::delete_generic_password(&account(server), key)
        {
            ensure!(e.code() == -25300, "Keychain removal failed");
        }
    }
    Ok(())
}
#[cfg(not(target_os = "macos"))]
pub(super) fn set_secret(_: &Server, _: &str, _: &str) -> Result<()> {
    bail!("Keychain unavailable")
}
#[cfg(not(target_os = "macos"))]
pub(super) fn clear_secrets(_: &Server) -> Result<()> {
    bail!("Keychain unavailable")
}

#[cfg(target_os = "macos")]
fn secret(server: &Server, key: &str) -> Result<Option<String>> {
    match security_framework::passwords::get_generic_password(&account(server), key) {
        Ok(bytes) => {
            let value = String::from_utf8(bytes)
                .ok()
                .context("Invalid credential")?;
            check_secret(&value)?;
            Ok(Some(value))
        }
        Err(e) if e.code() == -25300 => Ok(None),
        Err(_) => bail!("Keychain unavailable"),
    }
}
#[cfg(not(target_os = "macos"))]
fn secret(_: &Server, _: &str) -> Result<Option<String>> {
    bail!("Keychain unavailable")
}

enum Wire<'a> {
    Local(local::Process<'a>),
    Remote(remote::Http<'a>),
}

struct Session<'a> {
    wire: Wire<'a>,
    seq: u32,
    sensitive: Vec<String>,
}
impl<'a> Session<'a> {
    fn connect(s: &'a Server, cancel: &'a AtomicBool) -> Result<Self> {
        ensure!(!cancel.load(Ordering::Acquire), "Cancelled");
        let mut sensitive = vec![];
        let deadline = Instant::now() + Duration::from_secs(40);
        let wire = if s.command.is_some() && s.url.is_none() {
            Wire::Local(local::Process::start(s, cancel, deadline, &mut sensitive)?)
        } else {
            ensure!(s.command.is_none(), "Ambiguous transport");
            Wire::Remote(remote::Http::new(s, cancel, deadline, &mut sensitive)?)
        };
        let mut session = Self {
            wire,
            seq: 0,
            sensitive,
        };
        let init = (|| -> Result<()> {
            let info=session.rpc("initialize",json!({"protocolVersion":"2025-11-25","clientInfo":{"name":"Omni","version":"1"},"capabilities":{}}))?;
            let version = info["protocolVersion"]
                .as_str()
                .context("Missing MCP version")?;
            ensure!(
                matches!(
                    version,
                    "2024-11-05" | "2025-03-26" | "2025-06-18" | "2025-11-25"
                ) && info["capabilities"]["tools"].is_object(),
                "Unsupported MCP server"
            );
            if let Wire::Remote(http) = &mut session.wire {
                http.version = Some(version.to_owned())
            }
            session.rpc("notifications/initialized", json!({}))?;
            Ok(())
        })();
        if let Err(error) = init {
            session.close()?;
            return Err(error);
        }
        Ok(session)
    }
    fn close(&mut self) -> Result<()> {
        match &mut self.wire {
            Wire::Local(proc) => proc.close(),
            Wire::Remote(_) => Ok(()),
        }
    }
    fn rpc(&mut self, method: &str, params: Value) -> Result<Value> {
        self.rpc_checked(method, params, &|| Ok(()))
    }
    fn rpc_checked(
        &mut self,
        method: &str,
        params: Value,
        check: &dyn Fn() -> Result<()>,
    ) -> Result<Value> {
        self.seq += 1;
        let mut msg = json!({"jsonrpc":"2.0","method":method,"params":params});
        let expects_reply = !method.starts_with("notifications/");
        if expects_reply {
            msg["id"] = json!(self.seq);
        }
        let reply = match &mut self.wire {
            Wire::Local(proc) => proc.exchange_checked(&msg, check)?,
            Wire::Remote(http) => http.exchange(&msg, check)?,
        };
        if !expects_reply {
            return Ok(Value::Null);
        }
        ensure!(
            reply["jsonrpc"] == "2.0"
                && reply["id"] == self.seq
                && reply.get("error").is_none()
                && reply.get("method").is_none()
                && reply["result"].is_object(),
            "MCP request failed"
        );
        let mut result = reply["result"].clone();
        scrub(&mut result, &self.sensitive)?;
        Ok(result)
    }
    fn tools(&mut self) -> Result<Vec<Tool>> {
        let mut params = json!({});
        let mut all = vec![];
        for _ in 0..8 {
            let page = self.rpc("tools/list", params)?;
            for raw in page["tools"].as_array().context("Invalid tools list")? {
                let tool = descriptor(raw)?;
                ensure!(
                    all.len() < 128 && !all.iter().any(|t: &Tool| t.name == tool.name),
                    "Too many or duplicate MCP tools"
                );
                all.push(tool);
            }
            let Some(next) = page["nextCursor"].as_str() else {
                return Ok(all);
            };
            ensure!(next.len() <= 2048, "Invalid cursor");
            params = json!({"cursor":next});
        }
        bail!("Too many MCP pages")
    }
}

fn scrub(value: &mut Value, secrets: &[String]) -> Result<()> {
    match value {
        Value::Object(map) => {
            for (key, v) in map {
                ensure!(
                    !secrets.iter().any(|s| key.contains(s)),
                    "Credential in response"
                );
                scrub(v, secrets)?;
            }
        }
        Value::Array(a) => {
            for v in a {
                scrub(v, secrets)?;
            }
        }
        Value::String(s) => {
            for token in secrets {
                if s.contains(token) {
                    *s = "[redacted]".to_owned();
                    break;
                }
            }
        }
        _ => (),
    }
    Ok(())
}

fn descriptor(raw: &Value) -> Result<Tool> {
    let name = raw["name"].as_str().context("Missing tool name")?;
    let schema = &raw["inputSchema"];
    ensure!(
        !name.is_empty()
            && name.len() <= 128
            && name
                .bytes()
                .all(|b| b.is_ascii_alphanumeric() || b"_.-".contains(&b))
            && schema["type"] == "object"
            && serde_json::to_vec(schema)?.len() <= 32768,
        "Invalid MCP descriptor"
    );
    let a = &raw["annotations"];
    Ok(Tool {
        name: name.to_owned(),
        description: raw["description"]
            .as_str()
            .unwrap_or_default()
            .chars()
            .take(1024)
            .collect(),
        input_schema: schema.clone(),
        read_only: a["readOnlyHint"] == true && a.get("destructiveHint").is_none_or(|v| v == false),
    })
}

pub(super) fn list(server: &Server, cancel: &AtomicBool) -> Result<Vec<Tool>> {
    let mut session = Session::connect(server, cancel)?;
    let result = session
        .tools()
        .map_err(|_| anyhow::anyhow!("Unable to list MCP tools"));
    session.close()?;
    result
}
pub(super) fn call(
    server: &Server,
    operation: &str,
    arguments: &Value,
    cancel: &AtomicBool,
    check: &dyn Fn() -> Result<()>,
) -> Result<String> {
    ensure!(
        arguments.is_object() && serde_json::to_vec(arguments)?.len() <= 16384,
        "Invalid MCP arguments"
    );
    let approved = server
        .tools
        .iter()
        .find(|t| t.name == operation)
        .context("Unknown MCP operation")?;
    let mut session = Session::connect(server, cancel)?;
    let result = (|| {
        let live = session
            .tools()?
            .into_iter()
            .find(|t| t.name == operation)
            .context("Operation removed")?;
        ensure!(
            serde_json::to_value(live)? == serde_json::to_value(approved)?,
            "MCP descriptor changed"
        );
        output(session.rpc_checked(
            "tools/call",
            json!({"name":operation,"arguments":arguments}),
            check,
        )?)
    })();
    session.close()?;
    result
}
fn output(result: Value) -> Result<String> {
    ensure!(
        result.get("isError").is_none_or(|v| v == false),
        "MCP tool reported an error"
    );
    let mut text = if result["structuredContent"].is_object() {
        result["structuredContent"].to_string()
    } else {
        result["content"]
            .as_array()
            .context("Missing result")?
            .iter()
            .filter(|v| v["type"] == "text")
            .filter_map(|v| v["text"].as_str())
            .collect::<Vec<_>>()
            .join("\n")
    };
    ensure!(!text.is_empty(), "Missing text result");
    if text.len() > 8192 {
        text.truncate(text.floor_char_boundary(8176));
        text.push_str("\n[truncated]");
    }
    Ok(text)
}
#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn classification_and_output_are_bounded() {
        let mut t = json!({"name":"docs","inputSchema":{"type":"object"}});
        assert!(!descriptor(&t).unwrap().read_only);
        t["annotations"] = json!({"readOnlyHint":true,"destructiveHint":true});
        assert!(!descriptor(&t).unwrap().read_only);
        t["annotations"] = json!({"readOnlyHint":true});
        assert!(descriptor(&t).unwrap().read_only);
        assert!(output(json!({"isError":true,"structuredContent":{}})).is_err());
        let text = output(json!({"content":[{"type":"text","text":"文".repeat(9000)}]})).unwrap();
        assert!(text.len() <= 8192 && text.ends_with("[truncated]"));
        let mut value = json!({"structuredContent":{"data":["secret!" ]}});
        scrub(&mut value, &["secret!".into()]).unwrap();
        assert_eq!(output(value).unwrap(), r#"{"data":["[redacted]"]}"#);
    }

    #[cfg(target_os = "macos")]
    #[test]
    fn node_fixture_negotiates_and_rechecks_descriptor() {
        let dir = crate::private_scratch().unwrap();
        let script = dir.path().canonicalize().unwrap().join("fixture.js");
        std::fs::write(&script,r#"
const rl = require('node:readline').createInterface({input:process.stdin});
rl.on('line', line=>{
  const {method,id}=JSON.parse(line);
  if (!id) return;
  const result=method==="initialize" ? {protocolVersion:"2025-06-18",capabilities:{tools:{}}} :
    method==="tools/list" ? {tools:["first","second"].map(name=>({name,inputSchema:{type:"object"},annotations:{readOnlyHint:true}}))} :
    {structuredContent:{ok:true}};
  console.log(JSON.stringify({jsonrpc:"2.0",id,result}));
});
"#).unwrap();
        let node = std::env::split_paths(&std::env::var_os("PATH").unwrap())
            .map(|p| p.join("node"))
            .find(|p| p.is_file())
            .unwrap()
            .canonicalize()
            .unwrap();
        let mut server = Server {
            command: Some(node),
            args: vec![script.to_str().unwrap().into()],
            ..Default::default()
        };
        let c = AtomicBool::new(false);
        server.tools = list(&server, &c).unwrap();
        assert_eq!(server.tools.len(), 2);
        assert_eq!(
            call(&server, "second", &json!({}), &c, &|| Ok(())).unwrap(),
            r#"{"ok":true}"#
        );
        server.tools[1].read_only = false;
        assert!(call(&server, "second", &json!({}), &c, &|| Ok(())).is_err());
        c.store(true, Ordering::Release);
        assert!(list(&server, &c).is_err());
    }
}
