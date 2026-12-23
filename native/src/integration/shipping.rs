//! Local Git handoff. A terminal confirmation or Core-owned macOS dialog
//! authorizes a new ref and commit, never an edit to HEAD or the user's index.
use super::*;
use crate::{provider::capture_process, workspace};
use serde::{Deserialize, Serialize};
use std::{collections::BTreeMap, process::Command, sync::atomic::AtomicBool, time::Duration};

struct Git<'a> {
    root: &'a Path,
    index: Option<&'a Path>,
}

impl Git<'_> {
    fn run(&self, args: &[&str], input: &str) -> Result<Vec<u8>> {
        let mut cmd = Command::new("/usr/bin/git");
        cmd.current_dir(self.root)
            .env_clear()
            .env("PATH", "/usr/bin:/bin")
            .env("GIT_ALLOW_PROTOCOL", "")
            .env("GIT_NO_LAZY_FETCH", "1")
            .env("GIT_TERMINAL_PROMPT", "0")
            .env("GIT_OPTIONAL_LOCKS", "0")
            .args([
                "--no-pager",
                "--no-replace-objects",
                "--literal-pathspecs",
                "-c",
                "core.hooksPath=/dev/null",
                "-c",
                "core.fsmonitor=false",
                "-c",
                "core.splitIndex=false",
                "-c",
                "core.sparseCheckout=false",
                "-c",
                "user.useConfigOnly=true",
                "-c",
                "gc.auto=0",
                "-c",
                "maintenance.auto=false",
            ]);
        if let Some(home) = std::env::var_os("HOME") {
            cmd.env("HOME", home);
        }
        if let Some(index) = &self.index {
            cmd.env("GIT_INDEX_FILE", index);
        }
        crate::project_git::disable_hooks(&mut cmd, &AtomicBool::new(false))
            .map_err(|_| anyhow::anyhow!("Local Git command unavailable or timed out"))?;
        cmd.args(args);
        let (status, bytes, _) =
            capture_process(cmd, input, &AtomicBool::new(false), Duration::from_secs(5))
                .map_err(|_| anyhow::anyhow!("Local Git command unavailable or timed out"))?;
        ensure!(status.success(), "Git {} failed", args[0]);
        Ok(bytes)
    }
    fn line(&self, args: &[&str], input: &str) -> Result<String> {
        Ok(String::from_utf8(self.run(args, input)?)?
            .trim_end_matches('\n')
            .to_owned())
    }
    fn signing_required(&self) -> Result<bool> {
        Ok(self.line(
            &[
                "config",
                "--type=bool",
                "--default=false",
                "--get",
                "commit.gpgSign",
            ],
            "",
        )? != "false")
    }
    fn head(&self) -> Result<String> {
        ensure!(
            self.line(&["rev-parse", "--show-toplevel"], "")?
                == self.root.to_str().context("Invalid path")?,
            "Select the Git worktree root"
        );
        self.line(&["rev-parse", "--verify", "HEAD^{commit}"], "")
    }
    fn tip(&self, branch: &str) -> Result<String> {
        let name = format!("refs/heads/{branch}");
        self.line(&["for-each-ref", "--format=%(objectname)", &name], "")
    }

    // Check all tested inputs, including tests, optional configs and new paths.
    // Changes outside this set belong to the user and stay out of our tree.
    fn base_modes(&self, c: &Candidate, head: &str) -> Result<BTreeMap<String, String>> {
        let mut paths = c.base.clone();
        for config in workspace::configs(&c.test) {
            paths
                .entry((*config).into())
                .or_insert_with(|| ABSENT.into());
        }
        let mut args = vec!["ls-tree", "-z", "--full-tree", head, "--"];
        args.extend(paths.keys().map(String::as_str));
        let entries = String::from_utf8(self.run(&args, "")?)?;
        let mut modes = BTreeMap::new();
        for entry in entries.split_terminator('\0') {
            let (meta, name) = entry.split_once('\t').context("Invalid Git tree entry")?;
            let mut fields = meta.split_whitespace();
            let mode = fields.next().context("Missing Git file mode")?;
            ensure!(
                matches!(mode, "100644" | "100755") && fields.next() == Some("blob"),
                "Non-file Git entry"
            );
            let blob = fields.next().context("Missing blob")?;
            let expected = paths.get(name).context("Unexpected Git path")?;
            ensure!(
                expected != ABSENT && hash(self.run(&["cat-file", "blob", blob], "")?) == *expected,
                "Git base differs from the tested snapshot"
            );
            modes.insert(name.to_owned(), mode.to_owned());
        }
        ensure!(
            paths
                .iter()
                .all(|(name, d)| d == ABSENT || modes.contains_key(name)),
            "A tested input is absent from HEAD"
        );
        Ok(modes)
    }

    fn build(&self, c: &Candidate, head: &str, id: i64) -> Result<String> {
        ensure!(
            !self.signing_required()?,
            "Use your signed Git workflow for this project"
        );
        let modes = self.base_modes(c, head)?;
        let dir = crate::private_scratch()?;
        let index = dir.path().join("index");
        let staged = Git {
            root: self.root,
            index: Some(&index),
        };
        staged.run(&["read-tree", head], "")?;
        let mut entries = String::new();
        for (path, text) in &c.changes {
            let oid = self.line(&["hash-object", "-w", "--stdin", "--no-filters"], text)?;
            let mode = modes.get(path).map_or("100644", String::as_str);
            entries.push_str(&format!("{mode} {oid}\t{path}\0"));
        }
        staged.run(&["update-index", "-z", "--index-info"], &entries)?;
        let tree = staged.line(&["write-tree"], "")?;
        let delta = String::from_utf8(self.run(
            &[
                "diff-tree",
                "--no-commit-id",
                "--no-renames",
                "--name-only",
                "-r",
                "-z",
                head,
                &tree,
            ],
            "",
        )?)?;
        ensure!(
            delta
                .split_terminator('\0')
                .eq(c.changes.keys().map(String::as_str)),
            "Git tree contains unexpected edits"
        );
        let message = format!(
            "Apply reviewed Omni run {id}\n\nOmni-Candidate: {}\nOmni-Tested: {}\n",
            c.digest, c.tested_digest
        );
        self.line(&["commit-tree", &tree, "-p", head], &message)
            .context("Cannot create local commit. Check the Git user name and email")
    }
}

#[derive(Serialize, Deserialize)]
pub(super) struct Record {
    pub branch: String,
    pub commit: String,
    head: String,
    digest: String,
}

fn branch(id: i64, digest: &str) -> String {
    format!("codex/omni-{id}-{}", &digest[..12])
}

pub(crate) struct Inspection {
    view: Value,
    project: PathBuf,
    candidate: Option<Candidate>,
    prior: Option<(Record, bool)>,
}

fn idle(db: &Connection, project: &Path) -> Result<bool> {
    Ok(!db.query_row::<bool,_,_>(
        "SELECT EXISTS(SELECT 1 FROM runs WHERE project=?1 AND status IN ('running','paused','cancelling'))",
        [project.to_str().context("Invalid project")?], |r|r.get(0))?)
}

pub(crate) fn inspect(db: &Connection, id: i64) -> Result<Inspection> {
    let tx = db.unchecked_transaction()?;
    let (mut view, mut candidate) = ship_view(&tx, id)?;
    let project: String =
        tx.query_row("SELECT project FROM runs WHERE id=?1", [id], |r| r.get(0))?;
    let project = PathBuf::from(project);
    let row: Option<(String, String)> = tx.query_row(
        "SELECT kind,message FROM events WHERE run_id=?1 AND kind IN ('git_prepared','git_committed') ORDER BY seq DESC LIMIT 1",
        [id], |r| Ok((r.get(0)?, r.get(1)?)),
    ).optional()?;
    let prior = if let Some((kind, msg)) = row {
        Some((serde_json::from_str(&msg)?, kind == "git_committed"))
    } else {
        None
    };
    if candidate.is_some() && !idle(&tx, &project)? {
        view["state"] = json!("project_active");
        candidate = None;
    }
    tx.commit()?;
    view["can_commit"] = json!(false);
    Ok(Inspection {
        view,
        project,
        candidate,
        prior,
    })
}

impl Inspection {
    pub(crate) fn status(mut self) -> Value {
        if let Some(result) = self.check().unwrap_or(Some("git_unavailable")) {
            self.view["state"] = json!(result);
            self.view["can_commit"] = json!(result == "ready");
        }
        self.view
    }
    fn check(&mut self) -> Result<Option<&'static str>> {
        if self.candidate.is_none() && self.prior.is_none() {
            return Ok(None);
        }
        let marker = self.project.join(".git");
        if !marker.exists() {
            return Ok(Some("not_repository"));
        }
        ensure!(
            !marker.symlink_metadata()?.is_symlink()
                && self.project.canonicalize()? == self.project,
            "Git worktree path changed"
        );
        let git = Git {
            root: &self.project,
            index: None,
        };
        let head = git.head()?;
        self.view["head"] = json!(head);
        if let Some((saved, completed)) = &self.prior {
            let tip = git.tip(&saved.branch)?;
            if *completed || tip == saved.commit {
                self.view["branch"] = json!(saved.branch);
                self.view["commit"] = json!(saved.commit);
                self.view["base_head"] = json!(saved.head);
                self.view["recovered"] = json!(!completed);
                self.view["digest"] = json!(saved.digest);
                return Ok(Some(if tip == saved.commit {
                    "committed"
                } else {
                    "branch_changed"
                }));
            }
        }
        let Some(c) = &self.candidate else {
            return Ok(None);
        };
        let name = branch(
            self.view["id"].as_i64().context("Missing run ID")?,
            &c.digest,
        );
        self.view["branch"] = json!(name);
        if !git.tip(&name)?.is_empty() {
            return Ok(Some("branch_exists"));
        }
        if git.signing_required()? {
            return Ok(Some("signing_required"));
        }
        if git.run(&["var", "GIT_AUTHOR_IDENT"], "").is_err()
            || git.run(&["var", "GIT_COMMITTER_IDENT"], "").is_err()
        {
            return Ok(Some("identity_required"));
        }
        if git.base_modes(c, &head).is_err() {
            return Ok(Some("base_mismatch"));
        }
        // Omit the desktop action for paths that need the terminal's escaped display.
        if let Some(path) = self.project.to_str().filter(|path| dialog_path(path)) {
            self.view["project"] = json!(path);
        }
        Ok(Some("ready"))
    }
}

pub(super) fn recheck(db: &Connection, id: i64, digest: &str) -> Result<Candidate> {
    let c = load(db, id)?;
    ensure!(
        c.digest == digest && selected(db, id)?.as_deref() == Some(digest),
        "Select the current reviewed patch first"
    );
    ensure!(idle(db, &c.project)?, "Project is active");
    Ok(c)
}

pub(super) fn create(db: &mut Connection, id: i64, digest: &str, head: &str) -> Result<Record> {
    let c = recheck(db, id, digest)?;
    let status = inspect(db, id)?.status();
    ensure!(
        status["can_commit"] == true && status["head"] == head,
        "Git plan changed. Inspect git-status again"
    );
    let git = Git {
        root: &c.project,
        index: None,
    };
    let record = Record {
        branch: branch(id, digest),
        head: head.into(),
        digest: digest.into(),
        commit: git.build(&c, head, id)?,
    };
    let message = serde_json::to_string(&record)?;
    // Persist the expected OID first. A crash after ref creation can then be
    // reconciled by comparing that object to the branch tip on the next read.
    let tx = db.transaction_with_behavior(TransactionBehavior::Immediate)?;
    recheck(&tx, id, digest)?;
    ensure!(
        tx.execute(
            "INSERT INTO events(run_id,phase,agent,kind,message)
        SELECT ?1,'ship','Human','git_prepared',?2 WHERE NOT EXISTS
        (SELECT 1 FROM events WHERE run_id=?1 AND kind='git_committed')",
            params![id, message]
        )? == 1,
        "Run already committed"
    );
    let seq = tx.last_insert_rowid();
    tx.commit()?;
    let tx = db.transaction_with_behavior(TransactionBehavior::Immediate)?;
    let latest: i64 = tx.query_row("SELECT max(seq) FROM events WHERE run_id=?1", [id], |r| {
        r.get(0)
    })?;
    ensure!(latest == seq, "Concurrent Git operation");
    recheck(&tx, id, digest)?;
    ensure!(!git.signing_required()?, "Git signing policy changed");
    git.run(
        &["update-ref", "--stdin"],
        &format!(
            "verify HEAD {head}\noption no-deref\ncreate refs/heads/{} {}\n",
            record.branch, record.commit
        ),
    )
    .context("Unable to create branch. Recheck HEAD and branch availability")?;
    tx.execute("INSERT INTO events(run_id,phase,agent,kind,message) VALUES(?1,'ship','Human','git_committed',?2)",params![id,message])?;
    tx.commit()?;
    Ok(record)
}

pub fn commit_branch(home: &Path, id: i64, digest: &str) -> Result<()> {
    ensure!(
        io::stdin().is_terminal() && io::stdout().is_terminal(),
        "Git commit requires human confirmation on a terminal"
    );
    let plan = inspect(&connect(home, false)?, id)?.status();
    ensure!(
        plan["can_commit"] == true && plan["digest"] == digest,
        "Run git-status and select a current candidate first"
    );
    let head = plan["head"].as_str().context("No HEAD")?;
    ensure!(preview(home, id)? == digest, "Review has changed");
    println!(
        "Create one unsigned local commit on {} from {head}. Git hooks will not run. HEAD and staging stay unchanged.",
        plan["branch"]
    );
    let mut nonce = [0u8; 4];
    File::open("/dev/urandom")?.read_exact(&mut nonce)?;
    let code = format!(
        "COMMIT {id} {} {:08x}",
        &digest[..12],
        u32::from_be_bytes(nonce)
    );
    print!("Type {code} to create the local branch. Any other input cancels. > ");
    io::stdout().flush()?;
    let mut line = String::new();
    io::stdin().read_line(&mut line)?;
    ensure!(line.trim_end() == code, "Cancelled");
    let record = create(&mut connect(home, true)?, id, digest, head)?;
    println!("{}", serde_json::to_string(&record)?);
    Ok(())
}

// Generate local copy only from the verified manifest. Never embed the goal,
// provider output, absolute project location, remotes or test diagnostics.
pub(super) fn draft(id: i64, c: &Candidate) -> Value {
    let files = c
        .changes
        .keys()
        .map(|name| {
            let action = if c.before.contains_key(name) {
                "Update"
            } else {
                "Add"
            };
            format!("- {action} `{name}`")
        })
        .collect::<Vec<_>>()
        .join("\n");
    let title = format!("Apply reviewed changes from Omni run {id}");
    let body = format!(
        "## Changes\n\n{files}\n\n## Verification\n\n- Passed `{}` in the isolated candidate workspace.\n- Reviewed candidate `{}`\n- Tested workspace `{}`\n\nRun the full project checks before merging.",
        c.test, c.digest, c.tested_digest
    );
    json!({"id":id,"digest":c.digest,"tested_digest":c.tested_digest,"published":false,
        "suggested_branch":branch(id,&c.digest),"pull_request":{"title":title,"body":body,"draft":true},
        "release_notes":format!("## Proposed changes\n\n{files}")})
}

// The socket carries a proposed plan only. Consent is collected separately by Core.
#[derive(Deserialize, Debug, PartialEq)]
#[serde(deny_unknown_fields)]
pub(crate) struct Delivery {
    id: i64,
    project: String,
    head: String,
    branch: String,
    digest: String,
    tested_digest: String,
}

fn dialog_path(path: &str) -> bool {
    path.len() <= 512 && !path.contains('\n') && visible(path) == path
}

#[cfg(test)]
#[test]
fn unsafe_dialog_paths_keep_terminal_delivery_only() {
    assert!(dialog_path("/Users/Đạt/Project A"));
    for path in ["/a\nb", "/a\u{202e}b", "/a\\b", &"/".repeat(513)] {
        assert!(!dialog_path(path));
    }
}

impl Delivery {
    fn validate(&self, db: &Connection) -> Result<()> {
        let view = inspect(db, self.id)?.status();
        ensure!(
            view["can_commit"] == true
                && view["project"] == self.project
                && view["head"] == self.head
                && view["branch"] == self.branch
                && view["digest"] == self.digest
                && view["tested_digest"] == self.tested_digest,
            "Git delivery changed. Refresh the selected candidate"
        );
        Ok(())
    }

    #[cfg(target_os = "macos")]
    fn confirm(&self) -> Result<bool> {
        // Fixed script, no interpolated source, no shell. Escape and timeout both decline.
        let mut cmd = Command::new("/usr/bin/osascript");
        cmd.env_clear().env("PATH","/usr/bin:/bin").current_dir("/")
           .arg("-").arg(format!(
            "Run {} · {}\nNhánh {}\nHEAD {}\nĐã test {}\nĐã review {}\n\nTạo một commit cục bộ không ký. Không chạy Git hook, đổi checkout, staging hay push.",
            self.id, self.project, self.branch, self.head, self.tested_digest, self.digest));
        let (status, out, _) = capture_process(
            cmd,
            include_str!("delivery.applescript"),
            &AtomicBool::new(false),
            Duration::from_secs(95),
        )?;
        ensure!(status.success(), "macOS could not confirm Git delivery");
        Ok(out == b"create-local-branch\n")
    }

    #[cfg(not(target_os = "macos"))]
    fn confirm(&self) -> Result<bool> {
        anyhow::bail!("The native Git dialog requires macOS")
    }
}

pub(crate) fn deliver(home: &Path, plan: Delivery) -> Result<Value> {
    plan.validate(&connect(home, false)?)?;
    if !plan.confirm()? {
        return Ok(json!({"id":plan.id,"created":false}));
    }
    let mut db = connect(home, true)?;
    plan.validate(&db)?;
    let record = create(&mut db, plan.id, &plan.digest, &plan.head)?;
    Ok(json!({"id":plan.id,"created":true,"branch":record.branch,"commit":record.commit}))
}

#[cfg(test)]
#[test]
fn delivery_binds_every_displayed_field_and_rejects_wire_consent() {
    let dir = crate::private_scratch().unwrap();
    let (db, project, digest) = super::git_tests::repo(&dir.path().canonicalize().unwrap());
    let v = inspect(&db, 1).unwrap().status();
    let plan = json!({"id":1,"project":project,"head":v["head"],"branch":v["branch"],
        "digest":digest,"tested_digest":v["tested_digest"]});
    let decode = serde_json::from_value::<Delivery>;
    decode(plan.clone()).unwrap().validate(&db).unwrap();
    for field in ["project", "head", "branch", "digest", "tested_digest"] {
        let mut stale = plan.clone();
        stale[field] = json!("stale");
        assert!(decode(stale).unwrap().validate(&db).is_err());
    }
    let mut forged = plan.clone();
    forged["confirmed"] = json!(true);
    assert!(decode(forged).is_err());
    std::fs::write(project.join("value.py"), "changed").unwrap();
    assert!(decode(plan).unwrap().validate(&db).is_err());
}
