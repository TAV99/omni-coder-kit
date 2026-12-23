//! Explicit crash recovery. The interrupted run remains immutable. A new
//! child gets its own gates, events, tests, review and delivery decisions.
use super::*;
use crate::engine::{Resume, SessionPlan, current_digest};

#[derive(Serialize, PartialEq)]
#[serde(rename_all = "snake_case")]
enum State {
    NotInterrupted,
    CancellationRequested,
    Recovered,
    RetryRequired,
    NoCheckpoint,
    InputsChanged,
    Available,
}

#[derive(Serialize)]
pub(crate) struct Status {
    id: i64,
    #[serde(rename = "status")]
    run_status: String,
    phase: String,
    state: State,
    recovered_id: Option<i64>,
    pending_gate: Option<String>,
    checkpoint_tasks: Vec<String>,
    #[serde(skip_serializing_if = "Vec::is_empty")]
    waves: Vec<crate::graph::Wave>,
    interactive: bool,
    manual_recovery: bool,
}

pub(crate) struct Recovery {
    pub status: Status,
    job: Job,
    source: i64,
    resume: Resume,
}

impl Recovery {
    pub(crate) fn rewind(&mut self, home: &Path, point: crate::graph::Wave) -> Result<()> {
        if self.status.state == State::Recovered {
            // recover() still checks the original request key.
            return Ok(());
        }
        ensure!(
            self.status.state == State::Available && self.status.waves.contains(&point),
            "Wave cannot be restored in this session"
        );
        let graph = self
            .resume
            .graph
            .as_mut()
            .context("Missing recovery graph")?;
        graph.rewind(home, self.source, &point)?;
        self.resume.rewind = Some(point);
        Ok(())
    }

    // File reads must run outside the service mutex. Dispatch verifies the
    // digest again on the actual in-memory snapshots used by the workers.
    pub fn preflight(&mut self) {
        if self.status.state == State::NoCheckpoint
            && let Some(plan) = &self.resume.plan
        {
            self.status.state =
                if current_digest(&self.job).is_ok_and(|digest| digest == plan.digest) {
                    State::Available
                } else {
                    State::InputsChanged
                };
        }
    }
}

impl Store {
    // A direct retry after worker dialogue must never restore a plan or
    // answers. Candidates stay private until a matching plan is available.
    pub(super) fn retry_material(
        &self,
        parent: i64,
        status: &str,
        prev: &Job,
        job: &Job,
    ) -> Result<Option<Box<Resume>>> {
        let questioned = self
            .0
            .prepare(
                "SELECT DISTINCT json_extract(message,'$.task_id') FROM events
             WHERE run_id=?1 AND kind='worker_question'",
            )?
            .query_map([parent], |row| row.get::<_, String>(0))?
            .collect::<rusqlite::Result<Vec<_>>>()?;
        if !questioned.is_empty() {
            let eligible = status == "interrupted"
                && prev.worker_questions
                && job.worker_questions
                && prev.interactive_questions == job.interactive_questions
                && prev.manual_recovery == job.manual_recovery
                && prev.structural_replans == job.structural_replans
                && !prev.local_tools
                && !job.local_tools
                && !prev.allow_paid
                && !job.allow_paid;
            if !eligible
                || self
                    .0
                    .prepare(
                        "SELECT 1 FROM events WHERE run_id=?1 AND kind IN
                 ('cancelling','question_opened','plan_change_requested','graph_revised')",
                    )?
                    .exists([parent])?
            {
                return Ok(None);
            }
        }
        Ok(self
            .replay_mode(parent, &job.team, true)?
            .resume()
            .map(|graph| {
                let mut saved = Resume::default();
                if questioned.is_empty() {
                    saved.graph = Some(graph);
                } else {
                    saved.dialogue_retry = Some((graph, questioned));
                }
                Box::new(saved)
            }))
    }

    fn recovered_child(&self, parent: i64) -> Result<Option<(i64, String)>> {
        Ok(self.0.query_row(
            "SELECT id,key FROM runs WHERE parent=?1 AND EXISTS (
                SELECT 1 FROM events WHERE run_id=runs.id AND kind='session_recovered' AND agent='Core')",
            [parent], |r|Ok((r.get(0)?,r.get(1)?))).optional()?)
    }

    // Follow the persisted recovery links only within the same plan and
    // first round. A change request or correction invalidates older inputs.
    fn prior_source(&self, id: i64) -> Result<Option<i64>> {
        let source: Option<i64> = self.0.query_row(
            "SELECT json_extract(message,'$.source') FROM events
             WHERE run_id=?1 AND agent='Core' AND kind='session_recovered'
               AND NOT EXISTS (SELECT 1 FROM events WHERE run_id=?1
                   AND kind IN ('plan_change_requested','build_failed','tests_failed','needs_fix'))",
            [id], |row|row.get(0)).optional()?;
        ensure!(
            source.is_none_or(|prior| prior > 0 && prior < id),
            "Invalid session ancestry"
        );
        Ok(source)
    }

    pub fn recovery(&self, id: i64) -> Result<Recovery> {
        let (raw, status, phase): (String, String, String) = self
            .0
            .query_row("SELECT job,status,phase FROM runs WHERE id=?1", [id], |r| {
                Ok((r.get(0)?, r.get(1)?, r.get(2)?))
            })
            .context("Unknown run")?;
        let job: Job = serde_json::from_str(&raw)?;
        let mut result = Recovery {
            status: Status {
                id,
                run_status: status,
                phase,
                state: State::NotInterrupted,
                pending_gate: None,
                recovered_id: None,
                checkpoint_tasks: vec![],
                waves: vec![],
                interactive: job.interactive,
                manual_recovery: job.manual_recovery,
            },
            job,
            source: id,
            resume: Resume::default(),
        };
        if result.status.run_status != "interrupted" {
            return Ok(result);
        }
        if let Some((child, _)) = self.recovered_child(id)? {
            result.status.state = State::Recovered;
            result.status.recovered_id = Some(child);
            return Ok(result);
        }
        if self
            .0
            .prepare("SELECT 1 FROM events WHERE run_id=?1 AND kind='cancelling'")?
            .exists([id])?
        {
            result.status.state = State::CancellationRequested;
            return Ok(result);
        }
        if self
            .0
            .prepare("SELECT 1 FROM events WHERE run_id=?1 AND kind IN ('steer_requested','tool_requested','worker_question')")?
            .exists([id])?
        {
            result.status.state = State::RetryRequired;
            return Ok(result);
        }
        if result.job.allow_paid
            || result.job.share_handoff
            || result.job.team.iter().any(|a| a.connection != "cli")
        {
            result.status.state = State::RetryRequired;
            return Ok(result);
        }

        if super::memory::resolve(&self.0, &result.job.project, &result.job.lead_notes).is_err() {
            result.status.state = State::InputsChanged;
            return Ok(result);
        }
        let mut stmt = self.0.prepare(
            "SELECT kind,message FROM events WHERE run_id=?1 AND kind IN (
            'question_opened','session_recovered','session_plan','awaiting_input','plan_change_requested','plan_approved',
            'replan_proposed','replan_expired','replan_applied','replan_rejected',
            'recovery_selected','correction_requested','workspace_opened','proposal','review_rejected')
            ORDER BY seq")?;
        let mut rows = stmt.query([id])?;
        let mut pending_rewind = false;
        while let Some(row) = rows.next()? {
            let kind: String = row.get(0)?;
            let text: String = row.get(1)?;
            match kind.as_str() {
                // Another stop during startup or reapproval must not detach
                // the previous task outputs. Flatten the reference on launch.
                "session_recovered" => {
                    pending_rewind = serde_json::from_str::<Value>(&text)?["wave"].is_object();
                    result.source = serde_json::from_str::<Value>(&text)?["source"]
                        .as_i64()
                        .context("Missing session source")?;
                    ensure!(
                        result.source > 0 && result.source < id,
                        "Invalid session source"
                    );
                }
                "session_plan" => {
                    result.resume.plan = Some(serde_json::from_str::<SessionPlan>(&text)?)
                }
                "awaiting_input" | "replan_proposed" => {
                    result.status.pending_gate = serde_json::from_str::<Value>(&text)?["kind"]
                        .as_str()
                        .map(str::to_owned)
                }
                "plan_change_requested" | "question_opened" => {
                    result.source = id;
                    result.resume.plan = None;
                    result.status.pending_gate = if kind == "question_opened" {
                        Some("clarification".into())
                    } else {
                        None
                    };
                }
                "review_rejected" => {
                    result.status.state = State::RetryRequired;
                    return Ok(result);
                }
                "workspace_opened" | "proposal" => {
                    result.source = id;
                    pending_rewind = false;
                }
                _ => result.status.pending_gate = None,
            }
        }
        if pending_rewind {
            result.status.state = State::RetryRequired;
            return Ok(result);
        }
        if result.resume.plan.is_none() && result.source != id {
            let saved: String = self.0.query_row(
                "SELECT message FROM events WHERE run_id=?1 AND kind='session_plan'
                 ORDER BY seq DESC LIMIT 1",
                [result.source],
                |row| row.get(0),
            )?;
            result.resume.plan = Some(serde_json::from_str(&saved)?);
        }
        result.status.state = State::NoCheckpoint;
        if result.resume.plan.is_some() {
            self.restore_outputs(&mut result)?;
        }
        Ok(result)
    }

    fn restore_outputs(&self, result: &mut Recovery) -> Result<()> {
        let mut ids = vec![];
        let mut cursor = result.source;
        if result.job.coordinated {
            let mut graph = self.replay_mode(cursor, &result.job.team, true)?;
            while graph.missing_restores()
                && let Some(prior) = self.prior_source(cursor)?
            {
                graph.fill_restores(self.replay_mode(prior, &result.job.team, true)?)?;
                cursor = prior;
            }
            if let Some(effective) = graph.replacement_graph()
                && let Some(plan) = &mut result.resume.plan
            {
                plan.tasks.clone_from(&effective.tasks);
            }
            result.resume.graph = graph.recover();
            if let Some(graph) = &result.resume.graph {
                ids = graph.checkpoint_tasks();
                let mut waves=self.0.prepare("SELECT message FROM events WHERE run_id=?1 AND kind='wave_checkpoint'
                    AND agent='Core' AND seq > coalesce((SELECT max(seq) FROM events WHERE run_id=?1
                    AND kind IN ('workspace_opened','replan_applied','graph_revised')),0) ORDER BY seq")?;
                for text in waves.query_map([result.source], |r| r.get::<_, String>(0))? {
                    result.status.waves.push(serde_json::from_str(&text?)?);
                }
            }
        } else {
            // Independent workers have no dependency handoffs. Use only
            // proposals in the latest round and never mix in an older fix.
            let mut stmt = self.0.prepare(
                "SELECT agent,message FROM events WHERE run_id=?1
                AND kind='proposal' AND seq>coalesce((SELECT max(seq) FROM events WHERE run_id=?1
                AND kind IN ('build_failed','tests_failed','needs_fix')),0) ORDER BY seq",
            )?;
            let workers = result
                .job
                .team
                .iter()
                .filter(|a| a.role == "worker")
                .count();
            loop {
                let mut rows = stmt.query([cursor])?;
                while let Some(row) = rows.next()? {
                    result
                        .resume
                        .proposals
                        .entry(row.get(0)?)
                        .or_insert(row.get(1)?);
                }
                if result.resume.proposals.len() == workers {
                    break;
                }
                let Some(prior) = self.prior_source(cursor)? else {
                    break;
                };
                cursor = prior;
            }
            ids.extend(result.resume.proposals.keys().cloned());
            ids.sort();
        }
        result.status.checkpoint_tasks = ids;
        Ok(())
    }

    pub fn recover(&mut self, recovery: Recovery, key: String, capacity: bool) -> Result<Started> {
        let id = recovery.status.id;
        // Recheck after releasing the service lock for the input preflight.
        if let Some((child, old_key)) = self.recovered_child(id)? {
            ensure!(key == old_key, "Session already recovered as run {child}");
            return Ok(Started::Existing(child));
        }
        ensure!(
            recovery.status.state == State::Available,
            "Cannot recover this session ({})",
            json!(recovery.status.state)
        );
        let mut job = recovery.job;
        if let Some(policy) = &mut job.execution_policy {
            policy.autonomy = None;
        }
        job.parent = Some(id);
        job.key = key;
        self.start_with_session(
            job,
            capacity,
            Some((recovery.source, Box::new(recovery.resume))),
            None,
            super::Editing::Preserve,
        )
    }
}
