//! Read-only inspection of a specific submission, before any shared-file reconciliation.
use super::*;

impl Store {
    fn workspace_job(&self, id: i64) -> Result<Job> {
        let raw: String = self
            .0
            .query_row("SELECT job FROM runs WHERE id=?1", [id], |row| row.get(0))?;
        let job: Job = serde_json::from_str(&raw)?;
        ensure!(job.coordinated, "This run does not use a task graph");
        self.replay(id, &job.team)?;
        Ok(job)
    }

    pub fn task_workspaces(&self, id: i64) -> Result<Value> {
        let job = self.workspace_job(id)?;
        let enabled = job
            .execution_policy
            .as_ref()
            .is_some_and(crate::graph::Policy::worktrees);
        let mut items = vec![];
        if enabled {
            let mut stmt = self.0.prepare("SELECT seq,phase,agent,message FROM events WHERE run_id=?1 AND kind='task_completed' ORDER BY seq")?;
            let mut rows = stmt.query([id])?;
            while let Some(row) = rows.next()? {
                let event: Value = serde_json::from_str(&row.get::<_, String>(3)?)?;
                if let Some(proof) = event.get("workspace") {
                    let mut item = proof.clone();
                    item["seq"] = json!(row.get::<_, i64>(0)?);
                    item["phase"] = json!(row.get::<_, String>(1)?);
                    item["executor"] = json!(row.get::<_, String>(2)?);
                    item["task_id"] = event["id"].clone();
                    items.push(item);
                }
            }
        }
        Ok(json!({"id":id,"enabled":enabled,"items":items}))
    }

    pub fn task_diff(&self, id: i64, seq: i64, path: &str) -> Result<Value> {
        let job = self.workspace_job(id)?;
        ensure!(
            seq > 0
                && job
                    .execution_policy
                    .as_ref()
                    .is_some_and(crate::graph::Policy::worktrees),
            "Missing task workspace"
        );
        let raw: String = self.0.query_row(
            "SELECT message FROM events WHERE run_id=?1 AND seq=?2 AND kind='task_completed'",
            params![id, seq],
            |row| row.get(0),
        )?;
        let raw = if artifacts::enabled(&job) {
            artifacts::load(&self.0, seq, &raw, false)?
        } else {
            raw
        };
        let event: Value = serde_json::from_str(&raw)?;
        let stat = event["workspace"]["files"]
            .as_array()
            .and_then(|files| files.iter().find(|f| f["path"] == path))
            .context("Path outside task workspace")?;
        let text = event["checkpoint"]["output"]["files"]
            .as_array()
            .and_then(|files| files.iter().find(|f| f["path"] == path))
            .and_then(|f| f["content"].as_str())
            .context("Missing task output")?;
        ensure!(job.project.canonicalize()? == job.project, "Project moved");
        let old = if stat["before"] == workspace::ABSENT {
            ensure!(workspace::absent(&job.project, path)?, "Task base changed");
            None
        } else {
            let base = workspace::verified_source(&job.project, path)?;
            ensure!(
                stat["before"] == workspace::hash(&base),
                "Task base changed"
            );
            Some(base)
        };
        Ok(json!({"id":id,"seq":seq,"task_id":event["id"],"path":path,
                   "diff":crate::integration::unified(path,old.as_ref(),text)}))
    }
}
