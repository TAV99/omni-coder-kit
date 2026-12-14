use omni_native::{default_team, validate_team};
#[test]
fn rejects_missing_review_conflicting_identity_unsafe_scope_and_invalid_api() {
    let agents = default_team();
    assert!(validate_team(&agents).is_ok());
    assert!(validate_team(&agents[..3]).is_err());
    for (ix, field, value) in [
        (1, "name", "Lead"),
        (0, "scope", "../secret"),
        (3, "permission", "propose"),
        (0, "connection", "api"),
        (2, "scope", "/private"),
        (1, "role", "lead"),
    ] {
        let mut team = agents.clone();
        let a = &mut team[ix];
        match field {
            "name" => a.name = value.into(),
            "role" => a.role = value.into(),
            "permission" => a.permission = value.into(),
            "connection" => a.connection = value.into(),
            _ => {
                a.permission = "read".into();
                a.scope = value.into()
            }
        }
        assert!(validate_team(&team).is_err(), "{field}");
    }
}

#[test]
fn edits_require_distinct_explicit_worker_files_and_cli_connections() {
    let mut team = default_team();
    team[1].permission = "edit".into();
    assert!(validate_team(&team).is_err());
    team[1].scope = "src/calc.py".into();
    assert!(validate_team(&team).is_ok());
    team[2].permission = "edit".into();
    team[2].scope = "src/CALC.py".into();
    assert!(validate_team(&team).is_err());
    team[2].scope = "src/items.py".into();
    assert!(validate_team(&team).is_ok());
    team[0].connection = "api".into();
    team[0].model = "test".into();
    assert!(validate_team(&team).is_err());
}

#[test]
fn one_worker_can_own_many_distinct_existing_and_new_files() {
    let mut roster = serde_json::json!(default_team());
    roster[1]["permission"] = "edit".into();
    roster[1]["scope"] = "src/lib.rs".into();
    roster[1]["edit_files"] = serde_json::json!(["src/pricing.rs"]);
    roster[1]["create_files"] = serde_json::json!(["src/pricing/tax.rs"]);
    let valid = |v: serde_json::Value| {
        serde_json::from_value::<Vec<omni_native::Agent>>(v)
            .is_ok_and(|team| validate_team(&team).is_ok())
    };
    assert!(valid(roster.clone()));
    for path in [
        "../unsafe.rs",
        "src/LIB.rs",
        "src/pricing.rs",
        "Cargo.toml",
        "src/.env.rs",
        "src/lib.rs/sub.rs",
    ] {
        let mut bad = roster.clone();
        bad[1]["create_files"] = serde_json::json!([path]);
        assert!(!valid(bad), "{path}");
    }
    roster[2]["permission"] = "edit".into();
    roster[2]["create_files"] = serde_json::json!(["src/pricing/TAX.rs"]);
    assert!(!valid(roster));
}

#[test]
fn a_shared_file_requires_all_writers_to_opt_in_and_cannot_be_created_twice() {
    let mut t = serde_json::json!(default_team());
    for i in [1, 2] {
        t[i]["permission"] = "edit".into();
        t[i]["scope"] = "src/lib.rs".into();
        t[i]["shared_files"] = serde_json::json!(["src/lib.rs"]);
    }
    let valid = |t: serde_json::Value| {
        serde_json::from_value::<Vec<omni_native::Agent>>(t)
            .is_ok_and(|team| validate_team(&team).is_ok())
    };
    assert!(valid(t.clone()));
    t[1]["shared_files"] = serde_json::json!([]);
    assert!(!valid(t.clone()));
    t[1]["shared_files"] = serde_json::json!(["src/lib.rs"]);
    t[1]["scope"] = "".into();
    t[1]["create_files"] = serde_json::json!(["src/lib.rs"]);
    assert!(!valid(t));
}

#[test]
fn role_routes_only_authorize_distinct_cli_providers_and_fixed_grants() {
    let mut preset = serde_json::json!(default_team());
    let valid = |v: &serde_json::Value| {
        serde_json::from_value::<Vec<omni_native::Agent>>(v.clone())
            .is_ok_and(|team| validate_team(&team).is_ok())
    };
    for ix in [0, 3] {
        preset[ix]["fallback_clis"] =
            serde_json::json!([{"provider":"claude","model":"sonnet"},{"provider":"agy"}]);
    }
    assert!(valid(&preset));
    for invalid in [
        serde_json::json!([{"provider":"codex"}]),
        serde_json::json!([{"provider":"unknown"}]),
        serde_json::json!([{"provider":"agy","model":"--unsafe"}]),
        serde_json::json!([{"provider":"agy","scope":"private"}]),
        serde_json::json!([{"provider":"agy","connection":"api"}]),
        serde_json::json!([{"provider":"agy"},{"provider":"agy","model":"other"}]),
    ] {
        let mut copy = preset.clone();
        copy[0]["fallback_clis"] = invalid;
        assert!(!valid(&copy), "{copy}");
    }
    let mut worker = preset.clone();
    worker[1]["fallback_clis"] = serde_json::json!([{"provider":"agy"}]);
    assert!(!valid(&worker));
    preset[0]["connection"] = serde_json::json!("api");
    preset[0]["model"] = serde_json::json!("test");
    assert!(!valid(&preset));
}

#[test]
fn skills_require_unique_names_and_complete_lowercase_pins() {
    use serde_json::{Value, json};
    let valid = |skills: Value, pins: Value| {
        let mut roster = json!(default_team());
        roster[0]["skills"] = skills;
        roster[0]["skill_pins"] = pins;
        serde_json::from_value::<Vec<omni_native::Agent>>(roster)
            .is_ok_and(|team| validate_team(&team).is_ok())
    };
    let pins = json!({"guide":"a".repeat(64)});
    assert!(!valid(json!(["guide", "guide"]), json!({})));
    assert!(!valid(json!(["guide", "Guide"]), json!({})));
    assert!(valid(json!(["guide"]), pins.clone()));
    assert!(!valid(json!(["guide", "other"]), pins.clone()));
    assert!(!valid(json!([]), pins));
    assert!(!valid(json!(["guide"]), json!({"guide":"A".repeat(64)})));
    assert!(!valid(json!(["guide"]), json!({"guide":"bad"})));
}

#[test]
fn project_extensions_cannot_grant_tools_through_agent_json() {
    use serde_json::json;
    for (name, value) in [
        ("mcp", json!({"docs":"read"})),
        ("plugins", json!({"test":true})),
    ] {
        let mut team = json!(default_team());
        team[1][name] = value;
        assert!(serde_json::from_value::<Vec<omni_native::Agent>>(team).is_err());
    }
}

#[test]
fn p12_tool_requires_interactive_cli_opt_in() {
    use omni_native::client::request;
    use serde_json::json;
    let dir = tempfile::tempdir().unwrap();
    let project = dir.path().canonicalize().unwrap();
    let home = project.join("svc");
    let mut child = std::process::Command::new(env!("CARGO_BIN_EXE_omni-core"))
        .arg("serve")
        .env("OMNI_NATIVE_HOME", &home)
        .spawn()
        .unwrap();
    let deadline = std::time::Instant::now() + std::time::Duration::from_secs(5);
    while request(&home, "health", json!({})).is_err() {
        assert!(std::time::Instant::now() < deadline);
        std::thread::sleep(std::time::Duration::from_millis(20));
    }
    let invalid = request(
        &home,
        "start",
        json!({"key":"blocked","goal":"test","project":project,"team":default_team(),"rehearsal":true,"local_tools":true}),
    );
    let _ = child.kill();
    let _ = child.wait();
    assert!(
        invalid
            .unwrap_err()
            .to_string()
            .contains("Local tools require")
    );
}
