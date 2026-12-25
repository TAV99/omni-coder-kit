//! Local consent scopes and one-time legacy provider coverage.
use super::*;
#[derive(Deserialize, Serialize)]
#[serde(deny_unknown_fields)]
pub(crate) struct Setting {
    pub project: String,
    allow: Option<bool>,
    revision: Option<i64>,
    key: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    scope: Option<String>,
}
pub(super) fn migrate(db: &Connection) -> Result<()> {
    let covers:bool=db.query_row("SELECT EXISTS(SELECT 1 FROM pragma_table_info('project_read_settings') WHERE name='covers')",[],|r|r.get(0))?;
    if !covers {
        db.execute_batch("ALTER TABLE project_read_settings ADD COLUMN covers TEXT NOT NULL DEFAULT '\"any\"';
            UPDATE project_read_settings SET covers=(SELECT json_group_array(provider) FROM (
              SELECT DISTINCT json_extract(s.lead,'$.provider') AS provider FROM discovery_steps s
              JOIN discovery_threads t ON t.id=s.thread WHERE t.project=project_read_settings.project
              AND t.identity=project_read_settings.identity AND s.state='done' AND s.op IN ('discovery_send','design_propose') ORDER BY provider));")?;
    }
    db.execute_batch("CREATE TABLE IF NOT EXISTS project_read_all(id INTEGER PRIMARY KEY CHECK(id=1),allowed INTEGER NOT NULL,revision INTEGER NOT NULL);
        INSERT OR IGNORE INTO project_read_all VALUES(1,0,0);
        UPDATE project_read_receipts SET receipt=json_set(receipt,'$.covers',json(coalesce((SELECT covers FROM project_read_settings s WHERE s.project=project_read_receipts.project AND s.identity=project_read_receipts.identity),'[]')),'$.scope','project','$.all',json('{\"allowed\":false,\"revision\":0}')) WHERE json_type(receipt,'$.covers') IS NULL;")?;
    Ok(())
}
fn view(db: &Connection, project: &str, id: &str) -> Result<Value> {
    let (all_allowed, all_revision): (bool, i64) = db.query_row(
        "SELECT allowed,revision FROM project_read_all WHERE id=1",
        [],
        |r| Ok((r.get(0)?, r.get(1)?)),
    )?;
    let own:Option<(bool,i64,String)>=db.query_row("SELECT allowed,revision,covers FROM project_read_settings WHERE project=?1 AND identity=?2",(project,id),|r|Ok((r.get(0)?,r.get(1)?,r.get(2)?))).optional()?;
    let deny: bool = db.query_row(
        "SELECT EXISTS(SELECT 1 FROM project_read_settings WHERE project=?1 AND allowed=0)",
        [project],
        |r| r.get(0),
    )?;
    let (allowed, revision, covers, scope) = match own {
        Some((allowed, revision, covers)) => (
            allowed,
            revision,
            serde_json::from_str::<Value>(&covers)?,
            "project",
        ),
        None if deny => (false, 0, json!("any"), "project"),
        None if all_allowed => (true, 0, json!("any"), "all"),
        None => (false, 0, json!("any"), "project"),
    };
    Ok(
        json!({"allowed":allowed,"revision":revision,"covers":covers,"scope":scope,"all":{"allowed":all_allowed,"revision":all_revision}}),
    )
}
impl Store {
    pub(crate) fn read_setting(&self, project: &str, id: &str) -> Result<Value> {
        view(&self.0, project, id)
    }
    pub(crate) fn read_granted(&self, project: &str, id: &str, provider: &str) -> Result<bool> {
        let setting = self.read_setting(project, id)?;
        Ok(setting["allowed"] == true
            && (setting["covers"] == "any"
                || setting["covers"]
                    .as_array()
                    .is_some_and(|a| a.iter().any(|p| p == provider))))
    }
    pub(crate) fn project_read(&mut self, p: Setting, id: &str) -> Result<Value> {
        ensure!(
            p.scope
                .as_deref()
                .is_none_or(|s| matches!(s, "project" | "all")),
            "Invalid read scope"
        );
        let current = self.read_setting(&p.project, id)?;
        let Some(allow) = p.allow else {
            ensure!(
                p.key.is_none() && p.revision.is_none() && p.scope.is_none(),
                "Incomplete project read setting"
            );
            return Ok(current);
        };
        let all = p.scope.as_deref() == Some("all");
        let revision = p.revision.context("Expected setting revision")?;
        let key = p.key.as_deref().context("Expected setting key")?;
        check_key(key)?;
        let request_hash = digest(&p)?;
        let key_hash = hash(key.as_bytes());
        let (project, identity) = if all {
            ("", "")
        } else {
            (p.project.as_str(), id)
        };
        let tx = self.0.transaction()?;
        let old:Option<(String,String)>=tx.query_row("SELECT request_hash,receipt FROM project_read_receipts WHERE project=?1 AND identity=?2 AND key_hash=?3",params![project,identity,key_hash],|r|Ok((r.get(0)?,r.get(1)?))).optional()?;
        if let Some((saved, raw)) = old {
            ensure!(
                saved == request_hash,
                "Setting key already used with other input"
            );
            let mut receipt: Value = serde_json::from_str(&raw)?;
            receipt["replayed"] = json!(true);
            return Ok(receipt);
        }
        ensure!(
            (if all {
                &current["all"]["revision"]
            } else {
                &current["revision"]
            })
            .as_i64()
                == Some(revision),
            "Stale project read revision"
        );
        let next = revision
            .checked_add(1)
            .context("Invalid setting revision")?;
        if all {
            tx.execute(
                "UPDATE project_read_all SET allowed=?1,revision=?2 WHERE id=1",
                (allow, next),
            )?;
        } else {
            tx.execute("INSERT INTO project_read_settings(project,identity,allowed,revision,covers) VALUES(?1,?2,?3,?4,'\"any\"') ON CONFLICT(project,identity) DO UPDATE SET allowed=excluded.allowed,revision=excluded.revision,covers=excluded.covers",params![project,identity,allow,next])?;
        }
        let mut receipt = view(&tx, &p.project, id)?;
        receipt["replayed"] = json!(false);
        tx.execute(
            "INSERT INTO project_read_receipts VALUES(?1,?2,?3,?4,?5)",
            params![
                project,
                identity,
                key_hash,
                request_hash,
                receipt.to_string()
            ],
        )?;
        tx.commit()?;
        Ok(receipt)
    }
}
