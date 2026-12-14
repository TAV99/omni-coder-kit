//! Post-draft observations are separate from immutable submission receipts.
//! Only the terminal calls the network. Readers can distinguish old evidence
//! from a failed attempt to refresh it.
use super::*;

pub fn github_refresh(home: &Path, id: i64, kind: &str) -> Result<Value> {
    refresh(&mut connect(home, true)?, id, kind, &cli::Local)
}

// Retain the newest attempt and the last good observation per target. Avoid
// scanning the whole run's proposals or loading older tracking snapshots.
pub(crate) fn cached(db: &Connection, id: i64) -> Result<Value> {
    let exists: bool =
        db.query_row("SELECT EXISTS(SELECT 1 FROM runs WHERE id=?1)", [id], |r| {
            r.get(0)
        })?;
    ensure!(exists, "Unknown run");
    let mut view = json!({"id":id,"pr":null,"release":null});
    let mut stmt = db.prepare(
        "SELECT seq,at,kind,message FROM events WHERE seq IN (
            SELECT max(seq) FROM events WHERE run_id=?1 AND phase='ship'
            AND kind IN ('github_observed','github_refresh_failed')
            GROUP BY kind,json_extract(message,'$.kind')
         ) ORDER BY seq DESC",
    )?;
    let mut rows = stmt.query([id])?;
    while let Some(row) = rows.next()? {
        let mut event: Value = serde_json::from_str(&row.get::<_, String>(3)?)?;
        let target = event["kind"]
            .as_str()
            .context("Missing observation target")?;
        ensure!(matches!(target, "pr" | "release"), "Invalid target");
        let slot = &mut view[target];
        let seq: i64 = row.get(0)?;
        let at: i64 = row.get(1)?;
        let success = row.get::<_, String>(2)? == "github_observed";
        if slot.is_null() {
            *slot = json!({"seq":seq,"at":at,"outcome":if success {"ok"}else{"failed"},
                "reason":event["reason"],"last_success":null});
        }
        if success && slot["last_success"].is_null() {
            event["seq"] = json!(seq);
            event["at"] = json!(at);
            slot["last_success"] = event;
        }
    }
    Ok(view)
}

fn oid(value: &Value) -> Result<&str> {
    value
        .as_str()
        .filter(|s| matches!(s.len(), 40 | 64) && s.bytes().all(|b| b.is_ascii_hexdigit()))
        .context("Invalid commit ID")
}

fn allowed(value: &Value, values: &[&str]) -> String {
    value
        .as_str()
        .filter(|s| values.contains(s))
        .unwrap_or("UNKNOWN")
        .to_ascii_lowercase()
}

// gh returns both CheckRun and StatusContext entries. Do not count neutral,
// skipped, unknown or missing checks as positive evidence.
pub(super) fn checks(rows: &Value) -> Value {
    let mut passed = 0;
    let mut failed = 0;
    let mut pending = 0;
    let mut skipped = 0;
    let mut unknown = 0;
    let entries = rows.as_array().map(Vec::as_slice).unwrap_or_default();
    for check in entries {
        // Older gh versions may omit the type. Only infer it from the
        // expected shape when there is no explicit type discriminator.
        let status = match check.get("__typename").map(Value::as_str) {
            Some(Some("StatusContext")) => check["state"].as_str(),
            None if check.get("status").is_none() => check["state"].as_str(),
            Some(Some("CheckRun")) | None => match check["status"].as_str() {
                Some("COMPLETED") => check["conclusion"].as_str(),
                Some("QUEUED" | "IN_PROGRESS" | "WAITING" | "PENDING" | "REQUESTED") => {
                    Some("PENDING")
                }
                _ => None,
            },
            _ => None,
        };
        match status {
            Some("SUCCESS") => passed += 1,
            Some(
                "ERROR" | "FAILURE" | "CANCELLED" | "TIMED_OUT" | "ACTION_REQUIRED"
                | "STARTUP_FAILURE" | "STALE",
            ) => failed += 1,
            Some("PENDING" | "EXPECTED") => pending += 1,
            Some("SKIPPED" | "NEUTRAL") => skipped += 1,
            _ => unknown += 1,
        }
    }
    let state = if failed > 0 {
        "failed"
    } else if pending > 0 {
        "pending"
    } else if unknown > 0 || !rows.is_array() {
        "unknown"
    } else if entries.is_empty() {
        "none"
    } else if skipped > 0 && passed == 0 {
        "skipped"
    } else if skipped > 0 {
        "partial"
    } else {
        "passed"
    };
    json!({"state":state,"total":entries.len(),"passed":passed,"failed":failed,
        "pending":pending,"skipped":skipped,"unknown":unknown})
}

// Identity changes are actionable. Transport errors and malformed provider
// responses are intentionally kept out of durable diagnostics.
enum Observation {
    Verified(Value),
    Changed(&'static str),
}

fn pull_request(r: &Receipt, cli: &dyn Cli) -> Result<Observation> {
    let q = &r.request;
    let url = r.url.as_deref().context("Missing PR URL")?;
    let number = url
        .strip_prefix(&format!("https://github.com/{}/pull/", q.repo))
        .and_then(|n| n.parse::<u64>().ok())
        .filter(|n| *n > 0)
        .context("Invalid PR number")?;
    let fields = concat!(
        "number,url,state,isDraft,isCrossRepository,headRefName,headRefOid,",
        "baseRefName,baseRefOid,mergeCommit,reviewDecision,mergeStateStatus,statusCheckRollup"
    );
    let pr = cli.gh(&[
        "pr",
        "view",
        &number.to_string(),
        "--repo",
        &q.repo,
        "--json",
        fields,
    ])?;
    ensure!(
        pr["number"] == number
            && pr["url"]
                .as_str()
                .is_some_and(|s| s.eq_ignore_ascii_case(url))
            && pr["isCrossRepository"] == false,
        "Unexpected PR identity"
    );
    if pr["headRefName"] != r.branch || oid(&pr["headRefOid"])? != r.commit {
        return Ok(Observation::Changed("head_changed"));
    }
    if pr["baseRefName"] != q.reference {
        return Ok(Observation::Changed("base_retargeted"));
    }
    let state = match pr["state"].as_str() {
        Some("OPEN") if pr["isDraft"] == true => "draft",
        Some("OPEN") if pr["isDraft"] == false => "open",
        Some("CLOSED") => "closed",
        Some("MERGED") => "merged",
        _ => anyhow::bail!("Invalid PR state"),
    };
    let merge = if state == "merged" {
        Some(oid(&pr["mergeCommit"]["oid"])?)
    } else {
        None
    };
    let review = allowed(
        &pr["reviewDecision"],
        &["APPROVED", "CHANGES_REQUESTED", "REVIEW_REQUIRED"],
    );
    let merge_state = allowed(
        &pr["mergeStateStatus"],
        &[
            "BEHIND",
            "BLOCKED",
            "CLEAN",
            "DIRTY",
            "DRAFT",
            "HAS_HOOKS",
            "UNSTABLE",
        ],
    );
    let base = oid(&pr["baseRefOid"])?;
    Ok(Observation::Verified(json!({
        "state":state,"number":number,"url":url,"review":review,"merge_state":merge_state,
        "base_head":base,"base_changed":base!=r.base_head,"merge_commit":merge,
        "ci":checks(&pr["statusCheckRollup"])
    })))
}

fn release(r: &Receipt, previous: &Value, cli: &dyn Cli) -> Result<Observation> {
    let q = &r.request;
    if !remote_matches(r, cli)? {
        return Ok(Observation::Changed("tag_changed"));
    }
    let pinned = r
        .release_id
        .or_else(|| previous["last_success"]["release_id"].as_u64());
    let fields = if pinned.is_some() {
        "databaseId,tagName,url,isDraft,isPrerelease,publishedAt"
    } else {
        "databaseId,tagName,url,isDraft,isPrerelease,publishedAt,name,body"
    };
    let item = cli.gh(&[
        "release",
        "view",
        &q.reference,
        "--repo",
        &q.repo,
        "--json",
        fields,
    ])?;
    let release_id = item["databaseId"]
        .as_u64()
        .filter(|id| *id > 0)
        .context("Missing release ID")?;
    ensure!(item["tagName"] == q.reference, "Tag changed");
    if let Some(id) = pinned {
        if release_id != id {
            return Ok(Observation::Changed("release_replaced"));
        }
    } else {
        // P4 did not record databaseId. Require the original content at least
        // once before trusting a release that could have been recreated.
        ensure!(
            item["name"]
                .as_str()
                .is_some_and(|s| hash(s) == r.title_sha256)
                && item["body"]
                    .as_str()
                    .is_some_and(|s| body_hash(s) == r.body_sha256),
            "Original release content cannot be verified"
        );
    }
    let url = release_url(q, &item)?;
    let draft = item["isDraft"].as_bool().context("Missing draft flag")?;
    let prerelease = item["isPrerelease"]
        .as_bool()
        .context("Missing prerelease flag")?;
    if !draft {
        ensure!(
            item["publishedAt"].as_str().is_some_and(|s| !s.is_empty()),
            "Missing publication time"
        );
    }
    Ok(Observation::Verified(json!({
        "release_id":release_id,"state":if draft {"draft"} else {"published"},
        "prerelease":prerelease,"url":url
    })))
}

pub(super) fn refresh(db: &mut Connection, id: i64, kind: &str, cli: &dyn Cli) -> Result<Value> {
    ensure!(matches!(kind, "pr" | "release"), "Expected pr or release");
    let receipt = status(db, id)?[kind].take();
    ensure!(
        receipt["state"] == "verified",
        "Expected a verified draft receipt. Use github-check for pending attempts"
    );
    let r: Receipt = serde_json::from_value(receipt)?;
    let q = &r.request;
    ensure!(
        q.id == id
            && q.kind == kind
            && *q == Request::new(id, &q.digest, &q.repo, kind, &q.reference)?,
        "Invalid receipt"
    );
    let previous = cached(db, id)?[kind].take();
    let result = match repository(cli, &q.repo) {
        Err(_) => Err("repository_unavailable"),
        Ok((repo_id, visibility)) if repo_id != r.repo_id || visibility != r.visibility => {
            Err("repository_changed")
        }
        Ok(_) => {
            if kind == "pr" {
                pull_request(&r, cli).map_err(|_| "pr_unverified")
            } else {
                release(&r, &previous, cli).map_err(|_| "release_unverified")
            }
        }
    };
    let (event, mut data, failure) = match result {
        Ok(Observation::Verified(value)) => ("github_observed", value, None),
        Ok(Observation::Changed(reason)) | Err(reason) => (
            "github_refresh_failed",
            json!({"reason":reason}),
            Some(reason),
        ),
    };
    data["kind"] = json!(kind);
    data["commit"] = json!(r.commit);
    // Do not let a slow refresh overwrite a newer observation of this target.
    let tx = db.transaction_with_behavior(TransactionBehavior::Immediate)?;
    ensure!(
        cached(&tx, id)?[kind]["seq"] == previous["seq"],
        "A newer refresh is already available"
    );
    tx.execute(
        "INSERT INTO events(run_id,phase,agent,kind,message) VALUES(?1,'ship','Core',?2,?3)",
        params![id, event, data.to_string()],
    )?;
    let slot = cached(&tx, id)?[kind].take();
    tx.commit()?;
    if let Some(reason) = failure {
        anyhow::bail!(
            "GitHub refresh failed ({reason}). Check github-tracking for previous evidence"
        );
    }
    Ok(slot)
}
