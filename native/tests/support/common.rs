use omni_native::{Agent, default_team};
use serde_json::json;
use sha2::{Digest, Sha256};
use std::{
    fs,
    os::unix::fs::PermissionsExt,
    path::Path,
    process::{Command, Stdio},
};

pub fn recovery_command(home: &Path) -> Command {
    let mut cmd = Command::new(env!("CARGO_BIN_EXE_omni-core"));
    cmd.current_dir(home)
        .env_clear()
        .env("OMNI_LEGACY_WORKERS", "1")
        .env("HOME", home)
        .env("OMNI_NATIVE_HOME", home.join("state"))
        .env("PATH", std::env::var_os("PATH").unwrap())
        .stdin(Stdio::null());
    cmd
}

pub fn node_project(home: &Path) -> Vec<Agent> {
    let project = home.join("project");
    fs::write(project.join("a.js"), "// BASE_A").unwrap();
    fs::write(project.join("b.js"), "// BASE_B").unwrap();
    fs::write(project.join("test.js"),"require('node:test')('sum',()=>require('node:assert').equal(require('./a.js')+require('./b.js'),3));").unwrap();
    let mut team = default_team();
    team[1].permission = "edit".into();
    team[1].scope = "a.js".into();
    team[2].permission = "edit".into();
    team[2].scope = "b.js".into();
    team[2].fallback_workers.push("Backend".into());
    fs::write(home.join("team.json"), serde_json::to_vec(&team).unwrap()).unwrap();
    team
}

pub fn docs_project(home: &Path, team: &mut [Agent]) {
    team[0].permission = "read".into();
    team[0].scope = "docs".into();
    fs::write(home.join("team.json"), serde_json::to_vec(team).unwrap()).unwrap();
    fs::create_dir(home.join("project/docs")).unwrap();
    fs::write(home.join("project/docs/checkout.md"), "Checkout guide").unwrap();
    fs::write(
        home.join("project/.mcp.json"),
        r#"{"mcpServers":{"project-only":{"command":"NEVER_RUN"}}}"#,
    )
    .unwrap();
}

pub fn register_tool(home: &Path, transport: &str) {
    let exe = home.join("adapter");
    assert!(
        Command::new("/usr/bin/cc")
            .args(["tests/fixtures/tool.c", "-o"])
            .arg(&exe)
            .status()
            .unwrap()
            .success()
    );
    let pin = format!("{:x}", Sha256::digest(fs::read(&exe).unwrap()));
    let config = home.join("state/tools.json");
    let registry = json!({"adapters":[{
        "adapter":"docs-local", "operation":"search", "transport":transport,
        "executable":exe, "sha256":pin, "access":"read_only", "arguments":["query"],
        "inputs":["docs/checkout.md"], "result":"text"
    }]});
    fs::write(&config, registry.to_string()).unwrap();
    fs::set_permissions(config, fs::Permissions::from_mode(0o600)).unwrap();
}

pub fn structural_project(home: &Path, team: &mut [Agent]) {
    team[1].edit_files = vec!["c.js".into()];
    team[2].edit_files = vec!["d.js".into()];
    for path in ["c.js", "d.js"] {
        std::fs::write(home.join("project").join(path), "// original").unwrap();
    }
    std::fs::write(home.join("project/test.js"),"require('node:test')('sum',()=>require('node:assert').equal(require('./a.js')+require('./b.js')+require('./c.js')+require('./d.js'),10));").unwrap();
    std::fs::write(home.join("team.json"), serde_json::to_vec(team).unwrap()).unwrap();
}

/// A cached model catalog for one CLI in a Core data directory, as a scan
/// would leave it. Each entry is `id` or `id:effort,effort`.
pub fn seed_catalog(state: &Path, provider: &str, models: &[&str]) {
    let dir = state.join("catalog");
    fs::create_dir_all(&dir).unwrap();
    fs::set_permissions(&dir, fs::Permissions::from_mode(0o700)).unwrap();
    let rows: Vec<_> = models
        .iter()
        .map(|entry| {
            let (id, efforts) = entry.split_once(':').unwrap_or((entry, ""));
            let efforts: Vec<_> = efforts.split(',').filter(|e| !e.is_empty()).collect();
            json!({"id": id, "label": id, "efforts": efforts})
        })
        .collect();
    let catalog = json!({"provider": provider, "source": "cli", "cli_version": "offline 1.0",
        "scanned_at": 4_102_444_800i64, "models": rows});
    let file = dir.join(format!("{provider}.json"));
    fs::write(&file, catalog.to_string()).unwrap();
    fs::set_permissions(file, fs::Permissions::from_mode(0o600)).unwrap();
}
