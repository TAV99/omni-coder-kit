//! Read-only projections over the existing journal. Never expose unfiltered event
//! messages to timeline consumers. A checkpoint may contain an entire source file.
use super::*;
use crate::routes::RouteReplay;
use std::collections::HashMap;

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
pub(crate) struct HistoryQuery {
    before: Option<i64>,
    limit: Option<usize>,
    project: Option<String>,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
pub(crate) struct TimelineQuery {
    id: i64,
    #[serde(default)]
    after: i64,
    through: Option<i64>,
    limit: Option<usize>,
}

fn page_size(limit: Option<usize>) -> Result<usize> {
    let n = limit.unwrap_or(50);
    ensure!((1..=50).contains(&n), "Page size must be 1–50");
    Ok(n)
}

impl Store {
    pub fn history(&self, q: HistoryQuery) -> Result<Value> {
        let limit = page_size(q.limit)?;
        let before = q.before.unwrap_or(i64::MAX);
        ensure!(before > 0, "Invalid history cursor");
        if let Some(project) = &q.project {
            ensure!(
                Path::new(project).is_absolute(),
                "Supply an absolute project path"
            );
        }
        // Separate query shapes let SQLite seek project_history when filtered.
        // The project value itself is always bound.
        let filter = if q.project.is_some() {
            "AND project=?2"
        } else {
            ""
        };
        let mut stmt = self.0.prepare_cached(&format!(
            "SELECT id,project,status,phase,started,json_extract(job,'$.rehearsal'),
             substr(json_extract(job,'$.goal'),1,120),parent,finished,
             CASE WHEN json_extract(job,'$.rehearsal') THEN 'rehearse'
                  WHEN json_extract(job,'$.coordinated') THEN 'coordinate'
                  WHEN json_extract(job,'$.test') IS NOT NULL THEN 'develop'
                  ELSE 'live' END,
             (SELECT max(seq) FROM events WHERE run_id=runs.id)
             FROM runs WHERE id<?1 {filter} ORDER BY id DESC LIMIT ?3",
        ))?;
        let rows = stmt.query_map(params![before, q.project, limit as i64], |r| {
            Ok(json!({
                "id":r.get::<_,i64>(0)?,"project":r.get::<_,String>(1)?,
                "status":r.get::<_,String>(2)?,"phase":r.get::<_,String>(3)?,
                "started":r.get::<_,i64>(4)?,"rehearsal":r.get::<_,bool>(5)?,
                "goal":r.get::<_,String>(6)?,"parent":r.get::<_,Option<i64>>(7)?,
                "finished":r.get::<_,Option<i64>>(8)?,"mode":r.get::<_,String>(9)?,
                "through_seq":r.get::<_,Option<i64>>(10)?.unwrap_or(0)
            }))
        })?;
        Ok(Value::Array(rows.collect::<rusqlite::Result<_>>()?))
    }

    pub fn projects(&self, q: HistoryQuery) -> Result<Value> {
        let limit = page_size(q.limit)?;
        let before = q.before.unwrap_or(i64::MAX);
        ensure!(before > 0 && q.project.is_none(), "Invalid project query");
        // Count from the covering project_history index. Probe the partial
        // active_project index only for groups on the requested page.
        let mut stmt = self.0.prepare_cached(
            "WITH summary AS (
                SELECT project,max(id) AS last_id,count(*) AS total
                FROM runs GROUP BY project HAVING max(id)<?1
                ORDER BY last_id DESC LIMIT ?2
            )
            SELECT s.project,s.last_id,s.total,
                (SELECT id FROM runs WHERE project=s.project
                    AND status IN ('running','paused','cancelling')),
                r.status,r.started
            FROM summary s JOIN runs r ON r.id=s.last_id ORDER BY s.last_id DESC",
        )?;
        let rows = stmt.query_map(params![before, limit as i64], |r| {
            Ok(json!({
                "project":r.get::<_,String>(0)?,"last_id":r.get::<_,i64>(1)?,
                "run_count":r.get::<_,i64>(2)?,"active_id":r.get::<_,Option<i64>>(3)?,
                "status":r.get::<_,String>(4)?,"started":r.get::<_,i64>(5)?
            }))
        })?;
        Ok(Value::Array(rows.collect::<rusqlite::Result<_>>()?))
    }

    pub(super) fn routes(&self, id: i64, team: &[Agent]) -> Result<RouteReplay> {
        let mut result = RouteReplay::default();
        let mut stmt = self.0.prepare(
            "SELECT agent,kind,message FROM events
            WHERE run_id=?1 AND kind IN ('cli_observation','role_switched','quota_policy_changed','quota_observed','quota_wait_started','quota_retry_claimed','quota_wait_ended') ORDER BY seq",
        )?;
        let mut rows = stmt.query([id])?;
        while let Some(row) = rows.next()? {
            result.record(
                team,
                &row.get::<_, String>(0)?,
                &row.get::<_, String>(1)?,
                &row.get::<_, String>(2)?,
            )?;
        }
        Ok(result)
    }

    pub fn provider_activity(&self, id: i64) -> Result<RouteReplay> {
        let raw: String = self
            .0
            .query_row("SELECT job FROM runs WHERE id=?1", [id], |r| r.get(0))
            .context("Unknown run")?;
        let job: Job = serde_json::from_str(&raw)?;
        self.routes(id, &job.team)
    }

    pub fn timeline(&self, q: TimelineQuery) -> Result<Value> {
        let limit = page_size(q.limit)?;
        let tx = self.0.unchecked_transaction()?;
        let (parent,upper):(Option<i64>,i64)=tx.query_row(
            "SELECT parent,coalesce((SELECT max(seq) FROM events WHERE run_id=runs.id),0) FROM runs WHERE id=?1",
            [q.id],|r|Ok((r.get(0)?,r.get(1)?))).context("Unknown run")?;
        let through = q.through.unwrap_or(upper);
        ensure!(
            0 <= q.after && q.after <= through && through <= upper,
            "Invalid timeline cursor"
        );
        let mut state = Timeline::default();
        let mut items = Vec::new();
        let mut next = q.after;
        let mut more = false;
        {
            // Rebuild counters and previous assignments before the requested page.
            let mut stmt = tx.prepare(
                "SELECT seq,phase,agent,kind,message,at FROM events
                WHERE run_id=?1 AND seq<=?2 ORDER BY seq",
            )?;
            let mut rows = stmt.query((q.id, through))?;
            while let Some(r) = rows.next()? {
                let seq: i64 = r.get(0)?;
                let kind: String = r.get(3)?;
                let agent: String = r.get(2)?;
                let Some(data) = state.fold(&kind, &agent, &r.get::<_, String>(4)?)? else {
                    continue;
                };
                if seq <= q.after {
                    continue;
                }
                if items.len() == limit {
                    more = true;
                    break;
                }
                items.push(
                    json!({"seq":seq,"phase":r.get::<_,String>(1)?,"agent":agent,
                    "kind":kind,"at":r.get::<_,i64>(5)?,"data":data,
                    "plan_version":state.plan,"revision":state.revision,"attempt":state.attempt}),
                );
                next = seq;
            }
        }
        tx.commit()?;
        Ok(
            json!({"id":q.id,"parent":parent,"items":items,"has_more":more,
            "through_seq":through,"next_after":if more{next}else{through}}),
        )
    }
}

#[derive(Default)]
struct Timeline {
    structural: Option<Value>,
    plan: Option<u64>,
    revision: u64,
    attempt: u64,
    executors: HashMap<String, String>,
    owners: HashMap<String, String>,
    dependencies: HashMap<String, Vec<String>>,
    starts: HashMap<String, u64>,
}

fn fields(value: &Value, keys: &[&str]) -> Value {
    let mut data = json!({});
    for key in keys {
        if let Some(v) = value.get(key) {
            data[key] = v.clone()
        }
    }
    data
}

impl Timeline {
    fn fold(&mut self, kind: &str, agent: &str, message: &str) -> Result<Option<Value>> {
        let parse = || serde_json::from_str::<Value>(message);
        let data = match kind {
            "tool_requested" | "tool_decided" | "tool_started" | "tool_finished" => {
                crate::tools::summary(&parse()?)
            }
            "quota_policy_changed"
            | "quota_observed"
            | "quota_wait_started"
            | "quota_retry_claimed"
            | "quota_wait_ended" => fields(
                &parse()?,
                &[
                    "max_wait_seconds",
                    "wait_id",
                    "task_id",
                    "role",
                    "provider",
                    "observed_at",
                    "reset_at",
                    "state",
                    "remaining_retries",
                ],
            ),
            "steer_requested" | "steer_proposed" | "steer_decided" | "steer_applied"
            | "steer_expired" => fields(
                &parse()?,
                &[
                    "request_id",
                    "version",
                    "task_id",
                    "base_revision",
                    "decision",
                    "reason",
                ],
            ),
            "task_declared" => fields(&parse()?, &["id"]),
            "turn_started" => fields(&parse()?, &["id", "turn_id", "provider", "model"]),
            "question_opened" | "question_answered" => {
                fields(&parse()?, &["question_id", "version"])
            }
            "session_recovered" => fields(&parse()?, &["parent", "source"]),
            "proposal_reused" | "started" | "plan_restored" | "review_approved"
            | "review_rejected" | "needs_fix" | "tests_failed" | "build_failed"
            | "build_passed" | "paused" | "resumed" | "cancelling" | "failed" | "cancelled"
            | "interrupted" | "awaiting_human" | "integrated" | "candidate_accepted"
            | "candidate_rejected" | "worker_failed" => {
                json!({})
            }
            "github_observed" | "github_refresh_failed" => fields(
                &parse()?,
                &[
                    "kind",
                    "state",
                    "review",
                    "ci",
                    "base_changed",
                    "prerelease",
                    "reason",
                ],
            ),
            "github_pending" | "github_verified" => fields(
                &parse()?,
                &["kind", "repo", "reference", "commit", "state", "url"],
            ),
            "git_prepared" | "git_committed" => {
                fields(&parse()?, &["head", "commit", "branch", "digest"])
            }
            "awaiting_input" => {
                let v = parse()?;
                if v["kind"] == "plan" {
                    self.plan = v["version"].as_u64();
                }
                fields(
                    &v,
                    &[
                        "kind", "version", "task_id", "executor", "reason", "options",
                    ],
                )
            }
            "plan_approved"
            | "plan_change_requested"
            | "recovery_selected"
            | "correction_requested"
            | "pause_task"
            | "resume_task"
            | "stop_turn"
            | "cancel_task" => fields(
                &parse()?,
                &[
                    "version",
                    "task_id",
                    "worker",
                    "turn_id",
                    "finding_ids",
                    "task_ids",
                    "decided_by",
                    "profile",
                    "round",
                ],
            ),
            "worker_question"
            | "worker_lead_answer"
            | "worker_peer_checked"
            | "worker_escalated"
            | "worker_answer" => fields(
                &parse()?,
                &["task_id", "turn_id", "request_id", "peer", "confirmed"],
            ),
            "task_graph" => {
                let graph: crate::graph::Graph = serde_json::from_str(message)?;
                for t in graph.tasks {
                    self.executors.insert(t.id.clone(), t.worker.clone());
                    self.owners.insert(t.id.clone(), t.worker);
                    self.dependencies.insert(t.id, t.depends_on);
                }
                json!({"task_count":self.owners.len()})
            }
            "workspace_opened" => {
                let v = parse()?;
                self.attempt = v["attempt"].as_u64().context("Missing attempt")?;
                if let Some(saved) = v["restored"].as_object() {
                    for (id, meta) in saved {
                        if let Some(worker) = meta["executor"].as_str() {
                            self.executors.insert(id.clone(), worker.to_owned());
                        }
                    }
                }
                fields(&v, &["attempt"])
            }
            "task_started" | "task_completed" | "task_failed" | "task_blocked" | "task_reused" => {
                let v = parse()?;
                let id = v["id"].as_str().context("Missing task ID")?;
                let count = self.starts.entry(id.into()).or_default();
                if kind == "task_started" {
                    *count += 1;
                }
                let mut data = fields(&v, &["id", "wave", "reason"]);
                data["owner"] = json!(self.owners.get(id));
                data["executor"] = json!(self.executors.get(id).map_or(agent, String::as_str));
                data["task_attempt"] = json!(*count);
                data
            }
            "graph_revised" => {
                let v = parse()?;
                self.revision = v["revision"].as_u64().context("Missing revision")?;
                let mut changes = vec![];
                for c in v["changes"].as_array().context("Missing dispatches")? {
                    let id = c["id"].as_str().context("Missing task")?;
                    let worker = c["worker"].as_str().context("Missing executor")?;
                    let previous = self.executors.insert(id.into(), worker.into());
                    let deps = self
                        .dependencies
                        .get_mut(id)
                        .context("Unknown changed task")?;
                    let old = deps.clone();
                    if let Some(updated) = c.get("depends_on") {
                        *deps = serde_json::from_value(updated.clone())?;
                    }
                    changes.push(json!({"id":id,"from_worker":previous,"worker":worker,
                        "from_depends_on":old,"depends_on":deps}));
                }
                json!({"changes":changes,"retries_remaining":v["retries_remaining"]})
            }
            "correction_plan" => fields(&parse()?, &["redo"]),
            "replan_requested" => fields(
                &parse()?,
                &["request_id", "version", "failed", "retries_remaining"],
            ),
            "replan_proposed" => {
                let v = parse()?;
                let mut data = fields(
                    &v,
                    &[
                        "request_id",
                        "version",
                        "base_graph_version",
                        "proposed_graph_version",
                        "added",
                        "changed",
                        "invalidated",
                        "retained",
                    ],
                );
                data["task_count"] = json!(v["tasks"].as_array().map_or(0, Vec::len));
                self.structural = Some(v);
                data
            }
            "replan_applied" => {
                let v = parse()?;
                let preview = self.structural.take().context("Missing proposal")?;
                ensure!(
                    preview["proposal_digest"] == v["proposal_digest"],
                    "Changed structural proposal"
                );
                self.owners.clear();
                self.executors.clear();
                self.dependencies.clear();
                let tasks: Vec<crate::graph::Task> =
                    serde_json::from_value(preview["tasks"].clone())?;
                for t in tasks {
                    self.executors.insert(
                        t.id.clone(),
                        preview["executor_overrides"][&t.id]
                            .as_str()
                            .unwrap_or(&t.worker)
                            .to_owned(),
                    );
                    self.owners.insert(t.id.clone(), t.worker);
                    self.dependencies.insert(t.id, t.depends_on);
                }
                fields(
                    &v,
                    &[
                        "request_id",
                        "version",
                        "graph_version",
                        "replaced",
                        "added",
                        "decided_by",
                        "profile",
                    ],
                )
            }
            "replan_expired" | "replan_rejected" => {
                self.structural = None;
                fields(&parse()?, &["request_id", "version", "graph_version"])
            }
            "cli_observation" | "role_switched" => fields(
                &parse()?,
                &[
                    "role",
                    "from_provider",
                    "provider",
                    "model",
                    "index",
                    "reason",
                    "remaining",
                    "outcome",
                    "skipped",
                    "elapsed_ms",
                    "exit",
                ],
            ),
            "turn_finished" => fields(
                &parse()?,
                &[
                    "id",
                    "provider",
                    "model",
                    "skills",
                    "input_files",
                    "elapsed_ms",
                ],
            ),
            "file_overlap" | "conflict_detected" | "file_merged" => {
                fields(&parse()?, &["path", "first", "second", "method"])
            }
            "workspace_merged" => fields(&parse()?, &["digest", "files"]),
            "tests_passed" => fields(&parse()?, &["test", "digest"]),
            _ => return Ok(None),
        };
        Ok(Some(data))
    }
}
