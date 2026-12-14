use super::*;
use std::cell::{Cell, RefCell};

struct Fake {
    commit: String,
    parent: String,
    branch: String,
    published: RefCell<Option<String>>,
    writes: Cell<usize>,
    lose_reply: Cell<bool>,
    moved: Cell<bool>,
    other_url: Cell<bool>,
    changed_title: Cell<bool>,
    account: Cell<&'static str>,
    visibility: Cell<&'static str>,
    repo_id: Cell<&'static str>,
}

impl Cli for Fake {
    fn run(&self, tool: Tool, args: &[&str], stdin: &str) -> Result<String> {
        let tip = if self.moved.get() {
            &self.parent
        } else {
            &self.commit
        };
        if tool == Tool::Git {
            assert_eq!(args[0], "ls-remote");
            assert!(args.contains(&"https://github.com/org/demo.git"));
            return Ok(format!(
                "{}\trefs/heads/main\n{}\trefs/heads/{}\n{}\trefs/tags/v1.0\n{}\trefs/tags/v1.0^{{}}\n",
                self.parent, tip, self.branch, self.parent, tip
            ));
        }
        if args.starts_with(&["auth", "status"]) {
            assert!(args.contains(&"--active") && args.contains(&"--jq"));
            assert!(!args.contains(&"--show-token"));
            return Ok(json!([self.account.get()]).to_string());
        }
        assert!(args.contains(&"org/demo"));
        let data = match (args[0], args[1]) {
            ("repo", "view") => {
                json!({"nameWithOwner":"org/demo","visibility":self.visibility.get(),"isArchived":false,"id":self.repo_id.get()})
            }
            ("pr", "list") => match self.published.borrow().as_ref() {
                None => json!([]),
                Some(body) => {
                    json!([{"headRefName":self.branch,"headRefOid":tip,"baseRefName":"main",
                    "baseRefOid":self.parent,"state":"OPEN","isCrossRepository":false,"isDraft":true,
                    "title":if self.changed_title.get(){"Different"}else{"Apply reviewed changes from Omni run 1"},"body":body,"number":17,"url":if self.other_url.get(){"https://other.invalid/PRIVATE"}else{"https://github.com/org/demo/pull/17"}}])
                }
            },
            ("release", "list") => {
                if self.published.borrow().is_none() {
                    json!([])
                } else {
                    json!([{"tagName":"v1.0","isDraft":true}])
                }
            }
            ("release", "view") => {
                json!({"databaseId":133,"tagName":"v1.0","isDraft":true,"name":"Release v1.0","body":*self.published.borrow(),"url":"https://github.com/org/demo/releases/tag/v1.0"})
            }
            (kind, "create") => {
                assert!(args.contains(&"--draft"));
                if kind == "pr" {
                    assert!(args.windows(2).any(|s| s == ["--head", &self.branch]));
                    assert!(args.windows(2).any(|s| s == ["--base", "main"]));
                    assert!(args.windows(2).any(|s| s == ["--body-file", "-"]));
                } else {
                    assert_eq!(args[2], "v1.0");
                    assert!(args.contains(&"--verify-tag"));
                    assert!(args.windows(2).any(|s| s == ["--notes-file", "-"]));
                }
                assert!(!stdin.contains("x=2") && !stdin.contains("PRIVATE"));
                self.writes.set(self.writes.get() + 1);
                self.published.replace(Some(stdin.into()));
                if self.lose_reply.get() {
                    anyhow::bail!("PRIVATE timeout");
                }
                return Ok(String::new());
            }
            _ => panic!("Unexpected command {args:?}"),
        };
        Ok(data.to_string())
    }
}

fn setup(home: &Path, kind: &str, reference: &str) -> (Connection, Request, Fake) {
    let (mut db, project, digest) = super::super::git_tests::repo(home);
    let parent = super::super::git_tests::git(&project, &["rev-parse", "HEAD"]);
    let record = shipping::create(&mut db, 1, &digest, &parent).unwrap();
    let q = Request::new(1, &digest, "org/demo", kind, reference).unwrap();
    let cli = Fake {
        commit: record.commit,
        parent,
        branch: record.branch,
        published: RefCell::new(None),
        writes: Cell::new(0),
        lose_reply: Cell::new(false),
        moved: Cell::new(false),
        other_url: Cell::new(false),
        changed_title: Cell::new(false),
        account: Cell::new("tester"),
        visibility: Cell::new("PRIVATE"),
        repo_id: Cell::new("R_demo"),
    };
    (db, q, cli)
}

#[test]
fn destination_rejects_options_ambiguous_paths_and_unknown_actions() {
    for (repo, kind, name) in [
        ("-org/demo", "pr", "main"),
        ("org/repo/sub", "pr", "main"),
        ("org/repo", "push", "main"),
        ("org/demo", "pr", "--help"),
        ("org/demo", "pr", "me:other"),
        ("org/demo", "pr", "f/../main"),
        ("org/demo", "release", "../bad"),
        ("org/demo", "release", "tag file"),
    ] {
        assert!(Request::new(1, "digest", repo, kind, name).is_err());
    }
    assert!(Request::new(1, "digest", "org/demo", "pr", "release/3.2").is_ok());
}

#[test]
fn drafts_require_matching_remote_objects_and_verified_receipts_survive_restart() {
    for (kind, name) in [("pr", "main"), ("release", "v1.0")] {
        let dir = crate::private_scratch().unwrap();
        let home = dir.path().canonicalize().unwrap();
        let (mut db, q, cli) = setup(&home, kind, name);
        let plan = prepare(&db, &q, &cli).unwrap();
        assert_eq!(cli.writes.get(), 0);
        cli.moved.set(true);
        assert!(submit(&mut db, &q, &plan, &cli).is_err());
        assert_eq!(cli.writes.get(), 0);
        cli.moved.set(false);
        let result = submit(&mut db, &q, &plan, &cli).unwrap();
        assert_eq!(result["state"], "verified");
        assert_eq!(result["commit"], cli.commit);
        assert!(submit(&mut db, &q, &plan, &cli).is_err());
        assert_eq!(cli.writes.get(), 1);
        drop(db);
        let saved = status(&connect(&home, false).unwrap(), 1).unwrap();
        assert_eq!(saved[kind], result);
        assert!(saved[kind].get("body").is_none());
        assert!(!saved.to_string().contains("omni-run-"));
        assert!(!saved.to_string().contains("tester"));
        assert_eq!(saved[kind]["body_sha256"], body_hash(&plan.body));
        assert_eq!(saved[kind]["repo"], "org/demo");
    }
}

#[test]
fn ambiguous_creation_is_reconciled_without_reposting_or_trusting_arbitrary_links() {
    let dir = crate::private_scratch().unwrap();
    let home = dir.path().canonicalize().unwrap();
    let (mut db, q, cli) = setup(&home, "pr", "main");
    let plan = prepare(&db, &q, &cli).unwrap();
    cli.lose_reply.set(true);
    let err = submit(&mut db, &q, &plan, &cli).unwrap_err();
    assert!(!err.to_string().contains("PRIVATE"));
    assert_eq!(status(&db, 1).unwrap()["pr"]["state"], "pending");
    assert!(submit(&mut db, &q, &plan, &cli).is_err());
    assert!(tracking::refresh(&mut db, 1, "pr", &cli).is_err());
    assert!(tracking::cached(&db, 1).unwrap()["pr"].is_null());
    cli.other_url.set(true);
    assert!(check(&mut db, &q, &cli).is_err());
    assert_eq!(status(&db, 1).unwrap()["pr"]["state"], "pending");
    cli.other_url.set(false);
    assert_eq!(check(&mut db, &q, &cli).unwrap()["state"], "verified");
    assert_eq!(cli.writes.get(), 1);
}

#[test]
fn repository_and_draft_drift_never_confirm_a_different_action() {
    let dir = crate::private_scratch().unwrap();
    let home = dir.path().canonicalize().unwrap();
    let (mut db, q, cli) = setup(&home, "pr", "main");
    let plan = prepare(&db, &q, &cli).unwrap();
    cli.account.set("different");
    assert!(submit(&mut db, &q, &plan, &cli).is_err());
    cli.account.set("tester");
    cli.repo_id.set("R_other");
    assert!(submit(&mut db, &q, &plan, &cli).is_err());
    cli.repo_id.set("R_demo");
    cli.visibility.set("PUBLIC");
    assert!(submit(&mut db, &q, &plan, &cli).is_err());
    cli.visibility.set("PRIVATE");
    cli.published.replace(Some("Someone else's draft".into()));
    assert!(submit(&mut db, &q, &plan, &cli).is_err());
    assert_eq!(cli.writes.get(), 0);
    cli.published.replace(None);
    cli.changed_title.set(true);
    assert!(submit(&mut db, &q, &plan, &cli).is_err());
    assert_eq!(status(&db, 1).unwrap()["pr"]["state"], "pending");
    cli.changed_title.set(false);
    cli.published.replace(Some("Edited".into()));
    assert!(check(&mut db, &q, &cli).is_err());
    assert_eq!(cli.writes.get(), 1);
}

#[test]
fn receipts_are_visible_in_timeline_but_excluded_from_model_handoffs() {
    use crate::store::Store;
    let dir = crate::private_scratch().unwrap();
    let home = dir.path().canonicalize().unwrap();
    let (mut db, q, cli) = setup(&home, "pr", "main");
    let plan = prepare(&db, &q, &cli).unwrap();
    submit(&mut db, &q, &plan, &cli).unwrap();
    drop(db);
    let store = Store::open(&home).unwrap();
    let timeline = store
        .timeline(serde_json::from_value(json!({"id":1})).unwrap())
        .unwrap();
    let items = timeline["items"].as_array().unwrap();
    let last = items.last().unwrap();
    assert_eq!(items[items.len() - 2]["kind"], "github_pending");
    assert_eq!(last["kind"], "github_verified");
    assert_eq!(last["data"]["url"], "https://github.com/org/demo/pull/17");
    assert!(!last.to_string().contains("omni-run-"));
    assert!(!store.handoff(1).unwrap().contains("org/demo"));
    assert_eq!(store.run(1).unwrap()["status"], "awaiting_human");
}

mod tracking_tests;
