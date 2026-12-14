use super::*;

// Only read commands are permitted during a lifecycle refresh.
struct Reader<'a> {
    fake: &'a Fake,
    data: Value,
}
impl Cli for Reader<'_> {
    fn run(&self, tool: Tool, args: &[&str], input: &str) -> Result<String> {
        assert!(input.is_empty());
        if tool == Tool::Git || args.starts_with(&["repo", "view"]) {
            return self.fake.run(tool, args, input);
        }
        assert!(
            args.starts_with(&["pr", "view", "17"])
                || args.starts_with(&["release", "view", "v1.0"])
        );
        assert!(args.windows(2).any(|w| w == ["--repo", "org/demo"]));
        if self.data.is_null() {
            anyhow::bail!("PRIVATE transport diagnostic");
        }
        Ok(self.data.to_string())
    }
}

#[test]
fn tracking_follows_pr_checks_and_review_without_mutating_the_receipt() {
    let dir = crate::private_scratch().unwrap();
    let home = dir.path().canonicalize().unwrap();
    let (mut db, q, fake) = setup(&home, "pr", "main");
    let plan = prepare(&db, &q, &fake).unwrap();
    let receipt = submit(&mut db, &q, &plan, &fake).unwrap();
    let mut cli = Reader {
        fake: &fake,
        data: json!({
        "number":17,"url":receipt["url"],"state":"OPEN","isDraft":true,
        "headRefName":fake.branch,"headRefOid":fake.commit,"baseRefName":"main","baseRefOid":fake.parent,
        "isCrossRepository":false,"reviewDecision":"","mergeStateStatus":"BLOCKED",
        "statusCheckRollup":[{"__typename":"CheckRun","name":"PRIVATE job","status":"IN_PROGRESS"},
          {"__typename":"StatusContext","state":"SUCCESS","targetUrl":"PRIVATE url"}]}),
    };
    let first = tracking::refresh(&mut db, 1, "pr", &cli).unwrap();
    let item = &first["last_success"];
    assert_eq!(item["state"], "draft");
    assert_eq!(item["ci"]["state"], "pending");
    assert_eq!(item["ci"]["passed"], 1);
    assert_eq!(item["ci"]["pending"], 1);
    assert_eq!(item["review"], "unknown");
    assert!(!first.to_string().contains("PRIVATE"));
    cli.data["isDraft"] = json!(false);
    cli.data["reviewDecision"] = json!("CHANGES_REQUESTED");
    cli.data["statusCheckRollup"] =
        json!([{"status":"COMPLETED","conclusion":"FAILURE"},{"state":"PENDING"}]);
    let next = tracking::refresh(&mut db, 1, "pr", &cli).unwrap();
    assert_eq!(next["last_success"]["ci"]["state"], "failed");
    assert_eq!(next["last_success"]["review"], "changes_requested");
    assert_eq!(next["last_success"]["state"], "open");
    cli.data["state"] = json!("MERGED");
    cli.data["baseRefOid"] = json!("2".repeat(40));
    cli.data["mergeCommit"] = json!({"oid":"3".repeat(40)});
    cli.data["reviewDecision"] = json!("APPROVED");
    cli.data["statusCheckRollup"] = json!([{"status":"COMPLETED","conclusion":"SUCCESS"}]);
    let merged = tracking::refresh(&mut db, 1, "pr", &cli).unwrap();
    assert_eq!(merged["last_success"]["state"], "merged");
    assert_eq!(merged["last_success"]["merge_commit"], "3".repeat(40));
    assert_eq!(merged["last_success"]["ci"]["state"], "passed");
    assert_eq!(merged["last_success"]["base_changed"], true);
    assert_eq!(status(&db, 1).unwrap()["pr"], receipt);
    drop(db);
    let store = crate::store::Store::open(&home).unwrap();
    let view = store
        .inspect(1, "v1.github_tracking", &json!({"id":1}))
        .unwrap();
    assert_eq!(view["pr"], merged);
    assert!(view["release"].is_null());
    assert_eq!(store.run(1).unwrap()["status"], "awaiting_human");
    let timeline = store
        .timeline(serde_json::from_value(json!({"id":1})).unwrap())
        .unwrap();
    let last = timeline["items"].as_array().unwrap().last().unwrap();
    assert_eq!(last["kind"], "github_observed");
    assert_eq!(last["data"]["state"], "merged");
    assert!(!timeline.to_string().contains("PRIVATE"));
    assert!(!store.handoff(1).unwrap().contains("merge_commit"));
    assert_eq!(fake.writes.get(), 1);
}

#[test]
fn failed_refresh_preserves_previous_observation_and_detects_changed_pr_identity() {
    let dir = crate::private_scratch().unwrap();
    let home = dir.path().canonicalize().unwrap();
    let (mut db, q, fake) = setup(&home, "pr", "main");
    let plan = prepare(&db, &q, &fake).unwrap();
    let receipt = submit(&mut db, &q, &plan, &fake).unwrap();
    let mut cli = Reader {
        fake: &fake,
        data: json!({"number":17,"state":"CLOSED","isDraft":false,
        "headRefName":fake.branch,"baseRefName":"main","headRefOid":fake.commit,"baseRefOid":fake.parent,
        "isCrossRepository":false,"url":receipt["url"],"statusCheckRollup":[]}),
    };
    let prev = tracking::refresh(&mut db, 1, "pr", &cli).unwrap();
    assert_eq!(prev["last_success"]["state"], "closed");
    assert_eq!(prev["last_success"]["ci"]["state"], "none");
    for (key, value) in [
        ("number", json!(18)),
        ("headRefOid", json!("8".repeat(40))),
        ("baseRefName", json!("other")),
        ("isCrossRepository", json!(true)),
        ("url", json!("https://other.invalid/PRIVATE")),
    ] {
        let old = std::mem::replace(&mut cli.data[key], value);
        assert!(tracking::refresh(&mut db, 1, "pr", &cli).is_err(), "{key}");
        if key == "headRefOid" {
            assert_eq!(
                tracking::cached(&db, 1).unwrap()["pr"]["reason"],
                "head_changed"
            );
        }
        cli.data[key] = old;
    }
    fake.repo_id.set("R_replaced");
    assert!(tracking::refresh(&mut db, 1, "pr", &cli).is_err());
    fake.repo_id.set("R_demo");
    cli.data = Value::Null;
    let err = tracking::refresh(&mut db, 1, "pr", &cli).unwrap_err();
    assert!(!err.to_string().contains("PRIVATE"));
    let cache = tracking::cached(&db, 1).unwrap();
    assert_eq!(cache["pr"]["last_success"], prev["last_success"]);
    assert_eq!(cache["pr"]["outcome"], "failed");
    assert!(!cache.to_string().contains("PRIVATE"));
    assert_eq!(fake.writes.get(), 1);
}

#[test]
fn release_tracking_checks_tag_commit_and_stable_release_id() {
    let dir = crate::private_scratch().unwrap();
    let home = dir.path().canonicalize().unwrap();
    let (mut db, q, fake) = setup(&home, "release", "v1.0");
    let plan = prepare(&db, &q, &fake).unwrap();
    let receipt = submit(&mut db, &q, &plan, &fake).unwrap();
    assert_eq!(receipt["release_id"], 133);
    let mut cli = Reader {
        fake: &fake,
        data: json!({"databaseId":133,"tagName":"v1.0","isDraft":true,
        "isPrerelease":false,"publishedAt":null,"url":receipt["url"],"body":"PRIVATE"}),
    };
    let draft = tracking::refresh(&mut db, 1, "release", &cli).unwrap();
    assert_eq!(draft["last_success"]["state"], "draft");
    cli.data["isDraft"] = json!(false);
    assert!(tracking::refresh(&mut db, 1, "release", &cli).is_err());
    cli.data["publishedAt"] = json!("2026-12-14T10:23:54Z");
    cli.data["isPrerelease"] = json!(true);
    let observed = tracking::refresh(&mut db, 1, "release", &cli).unwrap();
    assert_eq!(observed["last_success"]["state"], "published");
    assert_eq!(observed["last_success"]["prerelease"], true);
    assert!(!observed.to_string().contains("PRIVATE"));
    fake.moved.set(true);
    assert!(tracking::refresh(&mut db, 1, "release", &cli).is_err());
    assert_eq!(
        tracking::cached(&db, 1).unwrap()["release"]["reason"],
        "tag_changed"
    );
    fake.moved.set(false);
    cli.data["databaseId"] = json!(134);
    assert!(tracking::refresh(&mut db, 1, "release", &cli).is_err());
    assert_eq!(
        tracking::cached(&db, 1).unwrap()["release"]["last_success"],
        observed["last_success"]
    );
    assert_eq!(fake.writes.get(), 1);
}

#[test]
fn ci_summary_never_promotes_skips_or_missing_data_to_success() {
    for (rows, expected) in [
        (Value::Null, "unknown"),
        (
            json!([{"__typename":"Unknown","state":"SUCCESS"}]),
            "unknown",
        ),
        (
            json!([{"__typename":"CheckRun","state":"SUCCESS"}]),
            "unknown",
        ),
        (
            json!([{"__typename":"StatusContext","state":"SUCCESS"}]),
            "passed",
        ),
        (json!([]), "none"),
        (json!([{"state":"ERROR"}]), "failed"),
        (
            json!([{"status":"COMPLETED","conclusion":"CANCELLED"}]),
            "failed",
        ),
        (
            json!([{"status":"COMPLETED","conclusion":"SKIPPED"}]),
            "skipped",
        ),
        (
            json!([{"status":"COMPLETED","conclusion":"NEUTRAL"},{"state":"SUCCESS"}]),
            "partial",
        ),
        (json!([{"status":"QUEUED"}]), "pending"),
        (
            json!([{"state":"SUCCESS"},{"status":"COMPLETED","conclusion":"NEW"}]),
            "unknown",
        ),
        (
            json!([{"status":"COMPLETED","conclusion":"SUCCESS"},{"state":"SUCCESS"}]),
            "passed",
        ),
    ] {
        assert_eq!(tracking::checks(&rows)["state"], expected, "{rows}");
    }
}

#[test]
fn legacy_release_requires_original_content_then_pins_the_first_observed_id() {
    let dir = crate::private_scratch().unwrap();
    let home = dir.path().canonicalize().unwrap();
    let (mut db, q, fake) = setup(&home, "release", "v1.0");
    let plan = prepare(&db, &q, &fake).unwrap();
    let receipt = submit(&mut db, &q, &plan, &fake).unwrap();
    db.execute("UPDATE events SET message=json_remove(message,'$.release_id') WHERE kind='github_verified'",[]).unwrap();
    let mut cli = Reader {
        fake: &fake,
        data: json!({"databaseId":133,"tagName":"v1.0","isDraft":true,
        "isPrerelease":false,"name":"Release v1.0","body":"edited","url":receipt["url"]}),
    };
    assert!(tracking::refresh(&mut db, 1, "release", &cli).is_err());
    let failed = tracking::cached(&db, 1).unwrap();
    assert_eq!(failed["release"]["outcome"], "failed");
    assert!(failed["release"]["last_success"].is_null());
    cli.data["body"] = json!(plan.body);
    let first = tracking::refresh(&mut db, 1, "release", &cli).unwrap();
    assert_eq!(first["last_success"]["release_id"], 133);
    assert_eq!(first["outcome"], "ok");
    assert!(first["reason"].is_null());
    cli.data["body"] = json!("new notes");
    assert!(tracking::refresh(&mut db, 1, "release", &cli).is_ok());
    cli.data["databaseId"] = json!(455);
    assert!(tracking::refresh(&mut db, 1, "release", &cli).is_err());
    assert_eq!(
        tracking::cached(&db, 1).unwrap()["release"]["reason"],
        "release_replaced"
    );
}

#[test]
fn overlapping_refresh_cannot_overwrite_an_observation_already_recorded() {
    struct Racing<'a> {
        cli: Reader<'a>,
        home: &'a Path,
    }
    impl Cli for Racing<'_> {
        fn run(&self, tool: Tool, args: &[&str], input: &str) -> Result<String> {
            if args.starts_with(&["pr", "view"]) {
                let mut nested = connect(self.home, true).unwrap();
                tracking::refresh(&mut nested, 1, "pr", &self.cli).unwrap();
                let mut slow = self.cli.data.clone();
                slow["state"] = json!("CLOSED");
                return Ok(slow.to_string());
            }
            self.cli.run(tool, args, input)
        }
    }
    let dir = crate::private_scratch().unwrap();
    let home = dir.path().canonicalize().unwrap();
    let (mut db, q, fake) = setup(&home, "pr", "main");
    let plan = prepare(&db, &q, &fake).unwrap();
    let receipt = submit(&mut db, &q, &plan, &fake).unwrap();
    let racing = Racing {
        home: &home,
        cli: Reader {
            fake: &fake,
            data: json!({"number":17,"state":"OPEN","isDraft":false,
        "headRefName":fake.branch,"baseRefName":"main","headRefOid":fake.commit,"baseRefOid":fake.parent,
        "isCrossRepository":false,"url":receipt["url"],"statusCheckRollup":[]}),
        },
    };
    let err = tracking::refresh(&mut db, 1, "pr", &racing).unwrap_err();
    assert!(err.to_string().contains("newer refresh"));
    let view = tracking::cached(&db, 1).unwrap();
    assert_eq!(view["pr"]["outcome"], "ok");
    assert_eq!(view["pr"]["last_success"]["state"], "open");
}
