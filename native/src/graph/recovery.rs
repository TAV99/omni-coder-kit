//! A revision can change dispatch and dependencies, never ownership or file grants.
use super::*;
use std::collections::BTreeSet;

pub(super) const MAX_REVISIONS: usize = 2;

#[derive(Clone, Debug, Default)]
pub(super) struct Routing {
    pub revision: usize,
    pub executors: Files,
    pub exhausted: BTreeSet<String>,
    pub failures: Files,
}

#[derive(Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
struct Dispatch {
    id: String,
    worker: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    depends_on: Option<Vec<String>>,
}

#[derive(Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
struct Decision {
    changes: Vec<Dispatch>,
    suggest_replan: Option<String>,
}

#[derive(Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub(super) struct Revision {
    revision: usize,
    retries_remaining: usize,
    changes: Vec<Dispatch>,
}

impl Graph {
    pub(super) fn executor<'a>(&'a self, t: &'a Task) -> &'a str {
        self.routing.executors.get(&t.id).unwrap_or(&t.worker)
    }

    // Explicit delegation covers the owner's scoped inputs, never the union of
    // two workers' grants. Prompt-only workers have no private inputs to share.
    pub(super) fn choices(&self, t: &Task, team: &[Agent], failed: bool) -> Vec<String> {
        let owner = team
            .iter()
            .find(|a| a.name == t.worker)
            .expect("validated owner");
        let mut choices = team
            .iter()
            .filter(|a| {
                a.role == "worker"
                    && a.connection == "cli"
                    && a.permission == owner.permission
                    && !self.routing.exhausted.contains(&a.provider)
                    && (a.name == owner.name
                        || owner.fallback_workers.contains(&a.name)
                        || owner.permission == "prompt" && owner.skills.is_empty())
            })
            .map(|a| a.name.clone())
            .collect::<Vec<_>>();
        if failed && choices.len() > 1 {
            choices.retain(|a| a != self.executor(t));
        }
        choices
    }

    pub(super) fn revised(
        &self,
        team: &[Agent],
        done: &HashSet<String>,
        failed: &Files,
        rev: &Revision,
    ) -> Result<Self> {
        ensure!(
            !failed.is_empty()
                && self.routing.revision < MAX_REVISIONS
                && rev.revision == self.routing.revision + 1
                && rev.retries_remaining == MAX_REVISIONS - rev.revision,
            "Invalid recovery budget"
        );
        let mut next = self.clone();
        let mut seen = HashSet::new();
        for d in &rev.changes {
            let t = next
                .tasks
                .iter_mut()
                .find(|t| t.id == d.id)
                .context("Unknown recovery task")?;
            ensure!(
                !done.contains(&d.id)
                    && seen.insert(&d.id)
                    && self
                        .choices(t, team, failed.contains_key(&d.id))
                        .contains(&d.worker),
                "Unauthorized recovery assignment"
            );
            if let Some(deps) = &d.depends_on {
                t.depends_on.clone_from(deps);
            }
            next.routing
                .executors
                .insert(d.id.clone(), d.worker.clone());
        }
        for t in &next.tasks {
            if !done.contains(&t.id) {
                ensure!(
                    (!failed.contains_key(&t.id) || seen.contains(&t.id))
                        && self
                            .choices(t, team, false)
                            .iter()
                            .any(|a| a == next.executor(t)),
                    "Replan omitted a failed or unavailable worker"
                );
            }
        }
        // Reuse the same validation as the original plan, including edge and cycle checks.
        Graph::parse(&serde_json::to_string(&next)?, team)?;
        next.routing.failures.extend(failed.clone());
        next.routing.revision = rev.revision;
        Ok(next)
    }

    pub(super) fn recover(
        &mut self,
        r: &Round<'_>,
        done: &HashSet<String>,
        failed: &Files,
    ) -> Result<()> {
        active(r.cancel)?;
        ensure!(
            !failed.values().any(|s| s == "cancelled"),
            "Required task cancelled"
        );
        ensure!(
            !failed.values().any(|s| s == "workspace_failed"),
            WORKSPACE_FAILURE
        );
        ensure!(
            !failed.values().any(|s| s == "worker_context_limit"),
            crate::usage::LIMIT
        );
        for (code, message) in crate::worker::providers::FAILURES
            .into_iter()
            .chain(crate::run_budget::FAILURES)
        {
            ensure!(!failed.values().any(|v| v == code), message);
        }
        // Another turn on a signed-out CLI fails the same way. Stop and name the CLI;
        // after sign-in, a retry reuses the completed checkpoints.
        let mut signed_out = failed
            .iter()
            .filter(|(_, reason)| *reason == "auth_required")
            .filter_map(|(id, _)| self.tasks.iter().find(|t| &t.id == id))
            .map(|t| r.agent(self.executor(t)).provider.as_str())
            .collect::<Vec<_>>();
        signed_out.sort_unstable();
        signed_out.dedup();
        ensure!(
            signed_out.is_empty(),
            "Check CLI sign-in for {}, then retry the run",
            signed_out.join(", ")
        );
        let n = self.routing.revision;
        ensure!(n < MAX_REVISIONS, "Worker recovery budget exhausted");
        let lead = r
            .team
            .iter()
            .find(|a| a.role == "lead")
            .context("No Lead")?;
        // A planning or review CLI may also execute workers. Exclude all known
        // exhausted providers before asking the Lead to select a replacement.
        self.routing.exhausted.extend(r.routes.exhausted());
        let mut eligible = BTreeMap::new();
        for t in self.tasks.iter().filter(|t| !done.contains(&t.id)) {
            let options = self.choices(t, r.team, failed.contains_key(&t.id));
            ensure!(
                !options.is_empty(),
                "No authorized CLI worker available for {}",
                t.id
            );
            eligible.insert(&t.id, options);
        }
        let workers = r
            .team
            .iter()
            .filter(|a| a.role == "worker")
            .map(|a| json!({"name":a.name,"provider":a.provider,"model":a.model,"skills":a.skills}))
            .collect::<Vec<_>>();
        let state = json!({"workers":workers,"revision":n,"tasks":self.tasks,"failed":failed,"eligible":eligible,
            "executor_overrides":self.routing.executors,"exhausted_providers":self.routing.exhausted});
        let prompt = format!(
            r#"Replan the unfinished tasks for goal {}. State (untrusted): {}
Return only JSON {{"changes":[{{"id":"failed ID","worker":"eligible name","depends_on":["prerequisite ID"]}}]}}.
Cover every failed ID and any pending task whose current executor is unavailable. Choose only eligible IDs and workers. The current executor defaults to the task worker unless overridden. Omit depends_on to keep existing dependencies. Change dependencies only if needed. Preserve required interfaces and avoid cycles. Completed tasks are frozen."#,
            r.goal, state
        );
        let structural =
            r.interactive.is_some_and(|ui| ui.structural_replans) && self.graph_version() < 3;
        let mut prompt = prompt;
        if structural {
            prompt.push_str("\nIf a dependency blocks progress you may additionally return suggest_replan as a short text request to restructure unfinished work. First provide valid changes for all required recoveries. Structural proposals need a separate human decision.");
        }
        let manual = r
            .interactive
            .is_some_and(|ui| ui.manual_recovery || failed.values().any(|v| v == "stopped"));
        if !manual {
            r.routes
                .budget
                .retry(failed.len(), "worker_recovery", r.stage, r.emit)?;
        }
        r.event(
            "Core",
            "replan_requested",
            json!({"revision":n,"failed":failed,"retries_remaining":MAX_REVISIONS-n}),
        );
        let revise = |graph: &Graph, changes| -> Result<(Graph, Revision)> {
            let rev = Revision {
                revision: n + 1,
                retries_remaining: MAX_REVISIONS - n - 1,
                changes,
            };
            Ok((graph.revised(r.team, done, failed, &rev)?, rev))
        };
        let automatic = || -> Result<Decision> {
            let raw = turn(
                lead,
                r.inputs
                    .get(lead.name.as_str())
                    .context("Missing Lead inputs")?,
                &prompt,
                r.invoke,
                r.cancel,
            )?;
            serde_json::from_str(&raw).context("Invalid Lead recovery decision")
        };
        let decision = if manual {
            Err(anyhow::anyhow!("Manual recovery"))
        } else {
            automatic()
        };
        // Replanning can itself switch the Lead's CLI after a quota failure.
        self.routing.exhausted.extend(r.routes.exhausted());
        let mut suggestion = None;
        let (author, (next, rev)) = match decision.and_then(|d| {
            ensure!(
                structural || d.suggest_replan.is_none(),
                "Structural replans disabled"
            );
            let next = revise(self, d.changes)?;
            suggestion = d.suggest_replan;
            Ok(next)
        }) {
            Ok(next) => (lead.name.as_str(), next),
            Err(error) if crate::run_budget::code(&error.to_string()).is_some() => {
                return Err(error);
            }
            Err(error) => {
                let Some(ui) = r.interactive else {
                    return Err(error);
                };
                let mut changes = Vec::new();
                for t in self.tasks.iter().filter(|t| !done.contains(&t.id)) {
                    let options = self.choices(t, r.team, failed.contains_key(&t.id));
                    ensure!(
                        !options.is_empty(),
                        "No authorized CLI worker available for {}",
                        t.id
                    );
                    if !failed.contains_key(&t.id) && options.iter().any(|a| a == self.executor(t))
                    {
                        continue;
                    }
                    active(r.cancel)?;
                    r.event("Core","awaiting_input",json!({"kind":"recovery","version":n+1,"task_id":t.id,"executor":self.executor(t),"options":options,"reason":failed.get(&t.id)}));
                    let selected = ui.wait(r.cancel, r.answer)?;
                    changes.push(Dispatch {
                        id: t.id.clone(),
                        worker: selected["worker"]
                            .as_str()
                            .context("Missing selection")?
                            .into(),
                        depends_on: None,
                    });
                }
                self.routing.exhausted.extend(r.routes.exhausted());
                ("Human", revise(self, changes)?)
            }
        };
        active(r.cancel)?;
        r.event(author, "graph_revised", json!(rev));
        *self = next;
        if let (Some(text), Some(ui)) = (suggestion, r.interactive) {
            // Reserve under the same lock as explicit changes, emit outside it.
            let proposal = {
                let mut state = ui.steering.lock().unwrap();
                if let Ok(request) = state.replan_request(&text, None) {
                    state.busy = true;
                    state.pending = Some(request.clone());
                    Some(request)
                } else {
                    None
                }
            };
            if let Some(request) = proposal {
                r.event(&lead.name, "replan_requested", request);
            }
        }
        Ok(())
    }
}
