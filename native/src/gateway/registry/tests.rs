use super::*;
use std::{
    fs,
    os::unix::fs::{PermissionsExt, symlink},
};

fn tmp() -> (tempfile::TempDir, PathBuf, PathBuf) {
    let dir = crate::private_scratch().unwrap();
    let home = dir.path().canonicalize().unwrap();
    let project = home.join("project");
    fs::create_dir(&project).unwrap();
    (dir, home, project)
}

#[test]
fn passive_sources_are_bounded_read_only_and_secret_free() {
    let (_dir, home, p) = tmp();
    let sources = [
        (
            ".claude.json",
            r#"{"mcpServers":{"docs":{"command":"/usr/bin/true","env":{"MY_API_KEY":"RAW_SECRET"}}}}"#,
        ),
        (
            ".codex/config.toml",
            "[mcp_servers.docs]\nurl='https://example.invalid/docs'\nhttp_headers={Authorization='RAW_SECRET'}",
        ),
        (
            ".gemini/config/mcp_config.json",
            r#"{"mcpServers":{"docs":{"httpUrl":"https://example.invalid/mcp","headers":{"API-Key":"RAW_SECRET"}}}}"#,
        ),
    ];
    for (name, content) in sources {
        let path = home.join(name);
        fs::create_dir_all(path.parent().unwrap()).unwrap();
        fs::write(path, content).unwrap();
    }
    let found = discovery::scan(&home, &p);
    assert_eq!(found.len(), 3);
    assert!(
        found
            .iter()
            .all(|s| !s.enabled && s.roles.is_empty() && s.grants.is_empty())
    );
    assert!(!json!(found).to_string().contains("RAW_SECRET"));
    assert_ne!(found[0].id, found[1].id);
    assert_eq!(found[0].env, vec!["MY_API_KEY"]);
    assert_eq!(found[1].headers, vec!["Authorization"]);
    for (name, content) in sources {
        assert_eq!(fs::read_to_string(home.join(name)).unwrap(), content);
    }
    assert!(load(&home, &p).unwrap().0.is_empty());
    let path = home.join(".claude.json");
    fs::rename(&path, home.join("target")).unwrap();
    symlink(home.join("target"), &path).unwrap();
    fs::write(home.join(".codex/config.toml"), "broken [[ TOML").unwrap();
    assert_eq!(discovery::scan(&home, &p).len(), 1);
}

#[test]
fn refuses_inline_credentials_and_interpreter_injection() {
    let (_dir, home, p) = tmp();
    for def in [
        json!({"url":"https://example.invalid/mcp?key=RAW_SECRET"}),
        json!({"url":"https://user:RAW_SECRET@example.invalid/mcp"}),
        json!({"url":"http://example.invalid/mcp"}),
        json!({"url":"https://example.invalid/mcp","headers":{"Host":"localhost"}}),
        json!({"command":"/usr/bin/true","args":["--key","RAW_SECRET"]}),
        json!({"command":"/usr/bin/true","args":["--flag=RAW_SECRET"]}),
        json!({"command":"/usr/bin/true","env":{"DYLD_LIBRARY_PATH":"RAW_SECRET"}}),
        json!({"command":"/bin/sh","args":["-c","exit"]}),
    ] {
        assert!(discovery::manual(&p, &json!({"mcpServers":{"x":def}}).to_string()).is_err());
    }
    assert!(!location(&home, &p).unwrap().exists());
}

fn request(p: &Path, s: &Server, action: &str, enabled: bool, op: &str) -> Configure {
    serde_json::from_value(json!({"project":p,"action":action,"id":s.id,"pin":s.pin,"enabled":enabled,"operation":op,"role":"worker"})).unwrap()
}

#[test]
fn project_and_revision_bound_grants_are_revocable() {
    let (_dir, home, p) = tmp();
    let raw=json!({"mcpServers":{"docs":{"url":"https://example.invalid/mcp","headers":{"Authorization":"RAW_SECRET"}}}}).to_string();
    configure(
        &home,
        serde_json::from_value(json!({"action":"add","project":p,"value":raw})).unwrap(),
    )
    .unwrap();
    let file = location(&home, &p).unwrap();
    assert_eq!(file.metadata().unwrap().permissions().mode() & 0o777, 0o600);
    assert!(!fs::read_to_string(&file).unwrap().contains("RAW_SECRET"));
    let current = || load(&home, &p).unwrap().0.remove(0);
    let mut s = current();
    assert!(!s.enabled);
    s.tools = vec![
        Tool {
            name: "lookup".into(),
            read_only: true,
            ..Tool::default()
        },
        Tool {
            name: "write".into(),
            ..Tool::default()
        },
    ];
    rotate(&mut s).unwrap();
    save(
        &home,
        &p,
        &Registry {
            servers: vec![s.clone()],
            limit: 3,
        },
    )
    .unwrap();
    assert!(configure(&home, request(&p, &s, "grant", true, "lookup")).is_err());
    configure(&home, request(&p, &s, "role", true, "lookup")).unwrap();
    assert!(configure(&home, request(&p, &s, "grant", true, "lookup")).is_err());
    assert!(configure(&home, request(&p, &current(), "grant", true, "write")).is_err());
    configure(&home, request(&p, &current(), "grant", true, "lookup")).unwrap();
    assert_eq!(current().grants.len(), 1);
    configure(&home, request(&p, &current(), "role", false, "lookup")).unwrap();
    assert!(current().grants.is_empty());
    let other = home.join("other");
    fs::create_dir(&other).unwrap();
    assert!(load(&home, &other).unwrap().0.is_empty());
    fs::copy(&file, location(&home, &other).unwrap()).unwrap();
    assert!(load(&home, &other).is_err());
}

#[test]
fn changed_runtime_cannot_execute_or_prevent_revocation() {
    let (_dir, home, p) = tmp();
    let binary = home.join("tool");
    fs::copy("/usr/bin/true", &binary).unwrap();
    fs::set_permissions(&binary, fs::Permissions::from_mode(0o700)).unwrap();
    let script = home.join("script.py");
    fs::write(&script, "pass").unwrap();
    let value = json!({"mcpServers":{"local":{"command":binary,"args":[script]}}}).to_string();
    configure(
        &home,
        serde_json::from_value(json!({"action":"add","project":p,"value":value})).unwrap(),
    )
    .unwrap();
    let s = load(&home, &p).unwrap().0.remove(0);
    assert!(!standing_eligible(&s));
    verify(&s).unwrap();
    fs::write(&script, "pass # changed").unwrap();
    assert!(verify(&s).is_err());
    fs::remove_file(binary).unwrap();
    assert!(configure(&home, request(&p, &s, "enable", true, "")).is_err());
    configure(&home, request(&p, &s, "remove", false, "")).unwrap();
    assert!(load(&home, &p).unwrap().0.is_empty());
}
