//! A recovery reuses material, never evidence or human authorization.
use super::*;
use crate::store::Job;

#[derive(Deserialize, Serialize)]
#[serde(deny_unknown_fields)]
pub(crate) struct SessionPlan {
    pub digest: String,
    pub tasks: Vec<graph::Task>,
}

#[derive(Default)]
pub(crate) struct Resume {
    pub rewind: Option<graph::Wave>,
    pub graph: Option<Box<graph::Graph>>,
    pub dialogue_retry: Option<(Box<graph::Graph>, Vec<String>)>,
    pub plan: Option<SessionPlan>,
    pub proposals: HashMap<String, String>,
}

pub(super) struct Prepared<'a> {
    pub inputs: HashMap<&'a str, String>,
    pub manifest: crate::extensions::Manifest,
    pub workspace: Option<workspace::Workspace>,
    pub digest: String,
}

// Use the same reads during preflight and dispatch. Stable team order matters
// because the per-agent inputs are stored in a randomly seeded HashMap.
pub(super) fn prepare<'a>(
    project: &Path,
    goal: &str,
    team: &'a [Agent],
    test: Option<&str>,
    cancelled: &AtomicBool,
    notes: &[crate::memory::Selection],
    artifacts: bool,
) -> Result<Prepared<'a>> {
    let mut budget = artifacts.then_some(crate::worker::TOTAL_BYTES);
    let mut inputs = HashMap::new();
    for agent in team {
        active(cancelled)?;
        context::check_text(&agent.instructions)?;
        let data = workspace::inputs_for(project, agent, budget.as_mut())
            .map_err(|e| anyhow::anyhow!("{} context: {e}", agent.name))?;
        inputs.insert(agent.name.as_str(), data);
    }
    let manifest = crate::extensions::verify_inputs(team, &inputs)?;
    let workspace = test
        .map(|path| workspace::Workspace::snapshot(project, &inputs, path))
        .transpose()?;
    let base = workspace
        .as_ref()
        .map(workspace::Workspace::base_digest)
        .transpose()?;
    let hashes: Vec<_> = team
        .iter()
        .map(|a| workspace::hash(&inputs[a.name.as_str()]))
        .collect();
    let digest = workspace::hash(serde_json::to_vec(&(
        "session-v1",
        project,
        goal,
        team,
        hashes,
        base,
    ))?);
    let digest = bind_notes(digest, notes)?;
    Ok(Prepared {
        inputs,
        manifest,
        workspace,
        digest,
    })
}

pub(super) fn bind_notes(base: String, notes: &[crate::memory::Selection]) -> Result<String> {
    if notes.is_empty() {
        return Ok(base);
    }
    Ok(workspace::hash(serde_json::to_vec(&(
        "lead-notes-v1",
        base,
        notes,
    ))?))
}

pub(crate) fn current_digest(job: &Job) -> Result<String> {
    ensure!(job.project.canonicalize()? == job.project, "Project moved");
    Ok(prepare(
        &job.project,
        &job.goal,
        &job.team,
        job.test.as_deref(),
        &AtomicBool::new(false),
        &job.lead_notes,
        crate::worker::artifacts::enabled(job),
    )?
    .digest)
}

pub(super) fn assignments(saved: &SessionPlan, team: &[Agent]) -> Result<Vec<Assignment>> {
    let assignments: Vec<_> = saved
        .tasks
        .iter()
        .map(|t| json!({"worker":t.worker,"task":t.task}))
        .collect();
    plan(&json!({"assignments":assignments}).to_string(), team)
}
