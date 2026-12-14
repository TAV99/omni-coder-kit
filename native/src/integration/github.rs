//! The terminal owns all network calls. IPC exposes local journal entries only.
use super::*;
use serde::{Deserialize, Serialize};

mod cli;
#[cfg(all(test, target_os = "macos"))]
mod tests;
pub(super) mod tracking;

#[derive(Clone, Copy, PartialEq, Eq)]
enum Tool {
    Git,
    Gh,
}

trait Cli {
    fn run(&self, tool: Tool, args: &[&str], input: &str) -> Result<String>;
    fn gh(&self, args: &[&str]) -> Result<Value> {
        let raw = self.run(Tool::Gh, args, "")?;
        serde_json::from_str(&raw).map_err(|_| anyhow::anyhow!("Unexpected GitHub CLI reply"))
    }
}

#[derive(Serialize, Deserialize, PartialEq, Eq, Clone)]
struct Request {
    id: i64,
    digest: String,
    repo: String,
    kind: String,
    reference: String,
}

fn component(s: &str) -> bool {
    !s.is_empty()
        && !s.starts_with(['.', '-'])
        && !s.ends_with(['.', '/'])
        && !s.ends_with(".lock")
        && !s.contains("..")
        && s.bytes()
            .all(|c| c.is_ascii_alphanumeric() || b"-_.".contains(&c))
}

impl Request {
    fn new(id: i64, digest: &str, repo: &str, kind: &str, reference: &str) -> Result<Self> {
        let (owner, name) = repo.split_once('/').context("Expected OWNER/REPO")?;
        ensure!(
            owner.len() <= 39
                && name.len() <= 100
                && component(owner)
                && component(name)
                && !name.to_ascii_lowercase().ends_with(".git"),
            "Invalid GitHub repository"
        );
        ensure!(
            reference.len() <= 150
                && match kind {
                    "pr" => reference.split('/').all(component),
                    "release" => component(reference),
                    _ => false,
                },
            "Expected pr BASE or release TAG"
        );
        Ok(Self {
            id,
            digest: digest.into(),
            repo: repo.into(),
            kind: kind.into(),
            reference: reference.into(),
        })
    }
}

#[derive(Serialize, Deserialize, PartialEq, Eq, Clone)]
struct Receipt {
    #[serde(flatten)]
    request: Request,
    repo_id: String,
    visibility: String,
    branch: String,
    base_head: String,
    commit: String,
    body_sha256: String,
    title_sha256: String,
    state: String,
    url: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    release_id: Option<u64>,
}

#[derive(PartialEq, Eq)]
struct Plan {
    account: String,
    receipt: Receipt,
    title: String,
    body: String,
}

pub(crate) fn status(db: &Connection, id: i64) -> Result<Value> {
    let mut data = json!({"id":id,"pr":null,"release":null});
    let mut stmt = db.prepare(
        "SELECT message,at FROM events WHERE run_id=?1 AND phase='ship'
        AND kind IN ('github_pending','github_verified') ORDER BY seq",
    )?;
    let mut rows = stmt.query([id])?;
    while let Some(row) = rows.next()? {
        let receipt: Receipt = serde_json::from_str(&row.get::<_, String>(0)?)?;
        let slot = &mut data[&receipt.request.kind];
        *slot = json!(receipt);
        slot["at"] = json!(row.get::<_, i64>(1)?);
    }
    let exists: bool =
        db.query_row("SELECT EXISTS(SELECT 1 FROM runs WHERE id=?1)", [id], |r| {
            r.get(0)
        })?;
    ensure!(exists, "Unknown run");
    Ok(data)
}

fn record(db: &Connection, receipt: &Receipt) -> Result<Value> {
    let q = &receipt.request;
    let (event, actor) = if receipt.state == "pending" {
        ("github_pending", "Human")
    } else {
        ("github_verified", "Core")
    };
    db.execute(
        "INSERT INTO events(run_id,phase,agent,kind,message) VALUES(?1,'ship',?2,?3,?4)",
        params![q.id, actor, event, serde_json::to_string(receipt)?],
    )?;
    Ok(status(db, q.id)?[&q.kind].take())
}

// Require both ends of a PR to identify the one-commit P3 delta. Annotated
// tags resolve through the peeled ref. GitHub is never asked to create a tag.
fn remote_matches(r: &Receipt, cli: &dyn Cli) -> Result<bool> {
    let q = &r.request;
    let url = format!("https://github.com/{}.git", q.repo);
    let (a, b) = if q.kind == "pr" {
        (
            format!("refs/heads/{}", r.branch),
            format!("refs/heads/{}", q.reference),
        )
    } else {
        (
            format!("refs/tags/{}", q.reference),
            format!("refs/tags/{}^{{}}", q.reference),
        )
    };
    let refs = cli.run(Tool::Git, &["ls-remote", &url, &a, &b], "")?;
    let mut map = std::collections::BTreeMap::new();
    for line in refs.lines() {
        let (oid, name) = line.split_once('\t').context("Invalid remote ref")?;
        ensure!(map.insert(name, oid).is_none(), "Ambiguous remote ref");
    }
    let first = map
        .get(a.as_str())
        .context("Remote branch or tag is missing")?;
    let second = map.get(b.as_str());
    Ok(if q.kind == "pr" {
        *first == r.commit && second.copied() == Some(r.base_head.as_str())
    } else {
        *second.unwrap_or(first) == r.commit
    })
}

fn verify_remote(r: &Receipt, cli: &dyn Cli) -> Result<()> {
    ensure!(
        remote_matches(r, cli)?,
        "Remote branch, base or tag differs from the reviewed commit"
    );
    Ok(())
}

// Only the active login enters the transient preview. Exclude all other
// authentication metadata from the command output and the journal.
fn account(cli: &dyn Cli) -> Result<String> {
    let users = cli.gh(&[
        "auth",
        "status",
        "--active",
        "--hostname",
        "github.com",
        "--json",
        "hosts",
        "--jq",
        r#"[.hosts["github.com"][] | select(.state == "success") | .login]"#,
    ])?;
    let login = users
        .as_array()
        .filter(|users| users.len() == 1)
        .and_then(|users| users[0].as_str())
        .filter(|name| component(name) && name.len() <= 100)
        .context("Sign in to github.com with GitHub CLI")?;
    Ok(login.to_owned())
}

fn repository(cli: &dyn Cli, repo: &str) -> Result<(String, String)> {
    let info = cli.gh(&[
        "repo",
        "view",
        repo,
        "--json",
        "id,nameWithOwner,visibility,isArchived",
    ])?;
    ensure!(
        info["nameWithOwner"]
            .as_str()
            .is_some_and(|name| name.eq_ignore_ascii_case(repo))
            && info["isArchived"] == false,
        "GitHub repository mismatch or archived"
    );
    let visibility = info["visibility"].as_str().context("Missing visibility")?;
    let id = info["id"].as_str().context("Missing repository ID")?;
    ensure!(
        matches!(visibility, "PRIVATE" | "PUBLIC" | "INTERNAL")
            && !id.is_empty()
            && id.len() < 128
            && id
                .bytes()
                .all(|b| b.is_ascii_alphanumeric() || b"-_=".contains(&b)),
        "Invalid repository metadata"
    );
    Ok((id.into(), visibility.into()))
}

fn body_hash(text: &str) -> String {
    hash(text.replace("\r\n", "\n").trim_end_matches('\n'))
}

fn release_url<'a>(q: &Request, item: &'a Value) -> Result<&'a str> {
    let prefix = format!("https://github.com/{}/releases/", q.repo);
    let url = item["url"].as_str().context("Missing release URL")?;
    let suffix = url.get(prefix.len()..).context("Invalid release URL")?;
    ensure!(
        url[..prefix.len()].eq_ignore_ascii_case(&prefix)
            && (suffix == format!("tag/{}", q.reference)
                || suffix.starts_with("untagged-") && component(suffix)),
        "Unexpected release URL"
    );
    Ok(url)
}

struct Found {
    url: String,
    release_id: Option<u64>,
}

// A matching name alone cannot prove a draft was created by this operation.
fn lookup(r: &Receipt, cli: &dyn Cli) -> Result<Option<Found>> {
    let q = &r.request;
    let (item, url) = if q.kind == "pr" {
        let fields = concat!(
            "number,headRefName,headRefOid,baseRefName,baseRefOid,",
            "state,isCrossRepository,isDraft,title,body,url"
        );
        let list = cli.gh(&[
            "pr", "list", "--repo", &q.repo, "--head", &r.branch, "--state", "all", "--limit", "2",
            "--json", fields,
        ])?;
        let rows = list.as_array().context("Invalid PR list")?;
        if rows.is_empty() {
            return Ok(None);
        }
        let p = &rows[0];
        ensure!(
            rows.len() == 1
                && p["headRefName"] == r.branch
                && p["headRefOid"] == r.commit
                && p["baseRefName"] == q.reference
                && p["baseRefOid"] == r.base_head
                && p["state"] == "OPEN"
                && p["isCrossRepository"] == false,
            "Conflicting pull request on this branch"
        );
        let number = p["number"]
            .as_u64()
            .filter(|n| *n > 0)
            .context("Invalid PR number")?;
        (
            p.clone(),
            format!("https://github.com/{}/pull/{number}", q.repo),
        )
    } else {
        let list = cli.gh(&[
            "release",
            "list",
            "--repo",
            &q.repo,
            "--limit",
            "100",
            "--json",
            "tagName,isDraft",
        ])?;
        let rows = list.as_array().context("Invalid release list")?;
        let matches = rows.iter().filter(|v| v["tagName"] == q.reference).count();
        if matches == 0 {
            ensure!(
                rows.len() < 100,
                "Release listing incomplete. Inspect the repository manually"
            );
            return Ok(None);
        }
        ensure!(matches == 1, "Ambiguous release tag");
        let item = cli.gh(&[
            "release",
            "view",
            &q.reference,
            "--repo",
            &q.repo,
            "--json",
            "tagName,isDraft,name,body,url,databaseId",
        ])?;
        ensure!(item["tagName"] == q.reference, "Release tag mismatch");
        let url = release_url(q, &item)?;
        (item.clone(), url.into())
    };
    let title_key = if q.kind == "pr" { "title" } else { "name" };
    ensure!(
        item["isDraft"] == true
            && item[title_key]
                .as_str()
                .is_some_and(|s| hash(s) == r.title_sha256)
            && item["body"]
                .as_str()
                .is_some_and(|s| body_hash(s) == r.body_sha256)
            && item["url"]
                .as_str()
                .is_some_and(|s| s.eq_ignore_ascii_case(&url)),
        "Conflicting draft or unexpected URL"
    );
    let release_id = if q.kind == "release" {
        Some(
            item["databaseId"]
                .as_u64()
                .filter(|id| *id > 0)
                .context("Missing release identifier")?,
        )
    } else {
        None
    };
    Ok(Some(Found { url, release_id }))
}

fn prepare(db: &Connection, q: &Request, cli: &dyn Cli) -> Result<Plan> {
    let v = shipping::inspect(db, q.id)?.status();
    ensure!(
        v["state"] == "committed" && v["digest"] == q.digest,
        "A matching P3 local commit and reviewed digest are required"
    );
    let c = shipping::recheck(db, q.id, &q.digest)?;
    ensure!(
        status(db, q.id)?[&q.kind].is_null(),
        "Draft already attempted. Use github-check"
    );
    let draft = shipping::draft(q.id, &c);
    let (title, notes) = if q.kind == "pr" {
        (
            draft["pull_request"]["title"]
                .as_str()
                .context("Missing title")?
                .to_owned(),
            &draft["pull_request"]["body"],
        )
    } else {
        (format!("Release {}", q.reference), &draft["release_notes"])
    };
    let body = format!(
        "{}\n\n<!-- omni-run-{}-{} -->",
        notes.as_str().context("Missing draft")?,
        q.id,
        q.digest
    );
    let account = account(cli)?;
    let (repo_id, visibility) = repository(cli, &q.repo)?;
    let receipt = Receipt {
        request: q.clone(),
        repo_id,
        visibility,
        branch: serde_json::from_value(v["branch"].clone())?,
        base_head: serde_json::from_value(v["base_head"].clone())?,
        commit: serde_json::from_value(v["commit"].clone())?,
        state: "pending".into(),
        url: None,
        release_id: None,
        body_sha256: body_hash(&body),
        title_sha256: hash(&title),
    };
    verify_remote(&receipt, cli)?;
    ensure!(
        lookup(&receipt, cli)?.is_none(),
        "An existing draft requires manual review"
    );
    Ok(Plan {
        account,
        receipt,
        title,
        body,
    })
}

fn check(db: &mut Connection, q: &Request, cli: &dyn Cli) -> Result<Value> {
    let prior = status(db, q.id)?[&q.kind].take();
    if prior.is_null() {
        let plan = prepare(db, q, cli)?;
        return Ok(
            json!({"state":"ready","repo":q.repo,"kind":q.kind,"reference":q.reference,
            "id":q.id,"account":plan.account,"branch":plan.receipt.branch,"base_head":plan.receipt.base_head,
            "visibility":plan.receipt.visibility,"commit":plan.receipt.commit,
            "title":plan.title,"body":plan.body,"digest":q.digest}),
        );
    }
    let mut r: Receipt = serde_json::from_value(prior)?;
    ensure!(
        &r.request == q,
        "Use the recorded repository, digest and destination"
    );
    ensure!(
        repository(cli, &q.repo)? == (r.repo_id.clone(), r.visibility.clone()),
        "Repository identity or visibility changed"
    );
    verify_remote(&r, cli)?;
    let found = lookup(&r, cli)?
        .context("No matching draft found. Inspect GitHub before taking further action")?;
    let tx = db.transaction_with_behavior(TransactionBehavior::Immediate)?;
    let current = status(&tx, q.id)?[&q.kind].take();
    if current["state"] == "verified" {
        ensure!(
            current["url"] == found.url
                && (current["release_id"].is_null()
                    || current["release_id"] == json!(found.release_id)),
            "Draft identity changed"
        );
        return Ok(current);
    }
    r.state = "verified".into();
    r.url = Some(found.url);
    r.release_id = found.release_id;
    let result = record(&tx, &r)?;
    tx.commit()?;
    Ok(result)
}

fn submit(db: &mut Connection, q: &Request, approved: &Plan, cli: &dyn Cli) -> Result<Value> {
    ensure!(
        prepare(db, q, cli)? == *approved,
        "GitHub plan changed. Review again"
    );
    let r = &approved.receipt;
    // Network checks can take several seconds. Re-read the local branch before
    // reserving the attempt. Never hold a SQLite write transaction across gh.
    let local = shipping::inspect(db, q.id)?.status();
    ensure!(
        local["state"] == "committed"
            && local["commit"] == r.commit
            && local["branch"] == r.branch
            && local["digest"] == q.digest,
        "Local branch changed"
    );
    ensure!(
        account(cli)? == approved.account,
        "Active GitHub account changed"
    );
    verify_remote(r, cli)?;
    let tx = db.transaction_with_behavior(TransactionBehavior::Immediate)?;
    shipping::recheck(&tx, q.id, &q.digest)?;
    ensure!(
        status(&tx, q.id)?[&q.kind].is_null(),
        "Draft already attempted"
    );
    record(&tx, r)?;
    tx.commit()?;
    let args = if q.kind == "pr" {
        vec![
            "pr",
            "create",
            "--repo",
            &q.repo,
            "--head",
            &r.branch,
            "--base",
            &q.reference,
            "--draft",
            "--no-maintainer-edit",
            "--title",
            &approved.title,
            "--body-file",
            "-",
        ]
    } else {
        vec![
            "release",
            "create",
            &q.reference,
            "--repo",
            &q.repo,
            "--draft",
            "--verify-tag",
            "--target",
            &r.commit,
            "--title",
            &approved.title,
            "--notes-file",
            "-",
        ]
    };
    cli.run(Tool::Gh, &args, &approved.body).map_err(|_| {
        anyhow::anyhow!("Unconfirmed GitHub draft. Use github-check before further action")
    })?;
    check(db, q, cli).context("Draft sent but unverified. Reconcile with github-check")
}

pub fn github(
    home: &Path,
    id: i64,
    digest: &str,
    repo: &str,
    kind: &str,
    reference: &str,
    write: bool,
) -> Result<Value> {
    ensure!(
        !write || io::stdin().is_terminal() && io::stdout().is_terminal(),
        "GitHub draft creation requires human confirmation on a terminal"
    );
    let q = Request::new(id, digest, repo, kind, reference)?;
    let mut db = connect(home, true)?;
    let cli = cli::Local;
    if !write {
        return check(&mut db, &q, &cli);
    }
    let plan = prepare(&db, &q, &cli)?;
    let r = &plan.receipt;
    println!(
        "GitHub {} draft · {} · {} · signed in as {}\nDestination {} · branch {} · commit {}\n{}\n{}",
        kind,
        repo,
        r.visibility,
        plan.account,
        reference,
        r.branch,
        r.commit,
        visible(&plan.title),
        visible(&plan.body)
    );
    let mut nonce = [0u8; 4];
    File::open("/dev/urandom")?.read_exact(&mut nonce)?;
    let code = format!("DRAFT {id} {kind} {:08x}", u32::from_be_bytes(nonce));
    print!(
        "This sends the displayed draft to GitHub. Type {code} to confirm. Any other input cancels. > "
    );
    io::stdout().flush()?;
    let mut line = String::new();
    io::stdin().read_line(&mut line)?;
    ensure!(line.trim_end() == code, "Cancelled");
    submit(&mut db, &q, &plan, &cli)
}
