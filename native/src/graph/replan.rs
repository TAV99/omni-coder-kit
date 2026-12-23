//! Structural changes are independent of worker recovery revisions.
use super::*;
use std::collections::BTreeSet;

#[derive(Clone, Debug, Default)]
pub(super) struct Structure {
    applied: u64,
    retired: BTreeSet<String>,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Candidate {
    reason: String,
    tasks: Vec<Task>,
    replaced: BTreeMap<String, Vec<String>>,
}

fn edges(tasks: &[Task]) -> Vec<Value> {
    tasks
        .iter()
        .flat_map(|t| t.depends_on.iter().map(|dep| json!({"from":dep,"to":t.id})))
        .collect()
}

impl Graph {
    pub(crate) fn graph_version(&self) -> u64 {
        self.structure.applied + 1
    }

    pub(super) fn structural_base(&self, completed: &Files) -> String {
        hash(
            json!((
                &self.tasks,
                &self.base,
                self.graph_version(),
                &self.structure.retired,
                self.routing.revision,
                &self.routing.executors,
                &self.routing.exhausted,
                &self.routing.failures,
                completed,
                self.tasks
                    .iter()
                    .filter(|t| !completed.contains_key(&t.id))
                    .map(|t| &t.id)
                    .collect::<Vec<_>>()
            ))
            .to_string(),
        )
    }

    pub(super) fn replacement(
        &self,
        team: &[Agent],
        completed: &Files,
        raw: &Value,
    ) -> Result<(Option<Self>, Value)> {
        ensure!(
            self.graph_version() < 3,
            "Structural approval limit reached"
        );
        let version = self.graph_version();
        let reason = raw["reason"].as_str().context("Missing replan reason")?;
        crate::steering::instruction(reason, 1500)?;
        let mut preview = json!({
            "kind":"replan", "version":version, "base_graph_version":version,
            "proposed_graph_version":version+1, "base_digest":self.structural_base(completed),
            "reason":reason, "before":self.tasks, "before_edges":edges(&self.tasks),
            "before_executor_overrides":self.routing.executors,
            "retained":completed.keys().collect::<Vec<_>>(), "requires_new_run":true
        });
        if raw["requires_new_run"] == true {
            ensure!(
                raw.as_object().is_some_and(|v| v.len() == 2),
                "Unexpected escalation fields"
            );
            return Ok((None, preview));
        }
        if ["team", "roles", "tools", "test", "suite", "grants"]
            .iter()
            .any(|k| raw.get(k).is_some())
        {
            preview["reason"] = json!("Changes to frozen job settings require a new job.");
            return Ok((None, preview));
        }
        let Candidate {
            tasks,
            replaced,
            reason,
        } = serde_json::from_value(raw.clone())?;
        let old = |id: &str| self.tasks.iter().find(|t| t.id == id);
        for (id, key) in completed {
            let task = old(id).context("Missing completed task")?;
            ensure!(
                tasks.iter().find(|t| &t.id == id) == Some(task) && key.len() == 64,
                "Cannot change completed work"
            );
        }
        if tasks.iter().any(|t| {
            !team.iter().any(|a| {
                a.role == "worker"
                    && a.name == t.worker
                    && t.writes
                        .iter()
                        .all(|p| a.permission == "edit" && workspace::targets(a).any(|x| x == p))
            }) || old(&t.id).is_some_and(|o| o.worker != t.worker)
        }) {
            preview["reason"] = json!(
                "Requested ownership or file access is outside the frozen grants. Submit a new job."
            );
            return Ok((None, preview));
        }
        let mut next = Graph::parse(&json!({"tasks":tasks}).to_string(), team)?;
        next.base = self.base.clone();
        next.schedule = self.schedule.clone();
        next.routing = self.routing.clone();
        next.structure = self.structure.clone();
        next.structure.applied += 1;
        let mut added = BTreeSet::new();
        let mut changed = vec![];
        for t in &next.tasks {
            if let Some(o) = old(&t.id) {
                ensure!(
                    o.writes == t.writes,
                    "Use a new identity to replace a file set"
                );
                if o != t {
                    changed.push(t.id.clone());
                }
            } else {
                ensure!(!self.structure.retired.contains(&t.id), "Retired task ID");
                added.insert(t.id.clone());
            }
        }
        let removed: BTreeSet<_> = self
            .tasks
            .iter()
            .filter(|o| !next.tasks.iter().any(|t| t.id == o.id))
            .map(|t| t.id.clone())
            .collect();
        ensure!(
            removed.iter().eq(replaced.keys()) && (!removed.is_empty() || !changed.is_empty()),
            "Incomplete or empty replacement"
        );
        let mut inherited = Files::new();
        for (id, targets) in &replaced {
            let source = old(id).context("Unknown predecessor")?;
            let mut seen = HashSet::new();
            ensure!(!targets.is_empty(), "Missing successor");
            for target in targets {
                ensure!(
                    added.contains(target) && seen.insert(target),
                    "Invalid replacement mapping"
                );
                let dest = next
                    .tasks
                    .iter()
                    .find(|t| &t.id == target)
                    .context("Missing successor")?;
                ensure!(
                    source.worker == dest.worker
                        && (source.writes.is_empty()
                            || source.writes.iter().any(|p| dest.writes.contains(p))),
                    "Invalid replacement owner or lineage"
                );
                let executor = self.executor(source);
                ensure!(
                    inherited
                        .insert(target.clone(), executor.into())
                        .is_none_or(|e| e == executor),
                    "Conflicting recovery routes"
                );
                if let Some(reason) = self.routing.failures.get(id) {
                    next.routing.failures.insert(target.clone(), reason.clone());
                }
            }
            ensure!(
                source.writes.iter().all(|path| next
                    .tasks
                    .iter()
                    .any(|t| targets.contains(&t.id) && t.writes.contains(path))),
                "Incomplete file lineage"
            );
            next.routing.executors.remove(id);
            next.routing.failures.remove(id);
        }
        ensure!(
            inherited.keys().eq(added.iter()),
            "Unexplained replacement task"
        );
        for t in &next.tasks {
            if let Some(executor) = inherited.get(&t.id)
                && executor != &t.worker
            {
                next.routing
                    .executors
                    .insert(t.id.clone(), executor.clone());
            }
            ensure!(
                completed.contains_key(&t.id)
                    || next
                        .choices(t, team, false)
                        .iter()
                        .any(|a| a == next.executor(t)),
                "Unavailable replacement executor"
            );
        }
        let roots = removed.iter().chain(&changed).cloned().collect::<Vec<_>>();
        let invalid = self.affected(&next, &roots)?;
        ensure!(
            invalid.iter().all(|id| !completed.contains_key(id)),
            "Invalidated completed task"
        );
        next.checkpoints = self
            .checkpoints
            .iter()
            .filter(|(id, _)| !invalid.contains(id))
            .map(|(id, c)| (id.clone(), c.clone()))
            .collect();
        next.structure.retired.extend(removed);
        let remaining = next.remaining(&completed.keys().cloned().collect())?;
        let waves: Vec<Vec<_>> = remaining
            .iter()
            .map(|w| w.iter().map(|t| &t.id).collect())
            .collect();
        preview["reason"] = json!(reason);
        preview["tasks"] = json!(next.tasks);
        preview["after_edges"] = json!(edges(&next.tasks));
        preview["replaced"] = json!(replaced);
        preview["changed"] = json!(changed);
        preview["added"] = json!(added);
        preview["invalidated"] = json!(invalid);
        preview["requires_new_run"] = json!(false);
        preview["remaining_waves"] = json!(waves);
        preview["executor_overrides"] = json!(next.routing.executors);
        Ok((Some(next), preview))
    }
}

impl Graph {
    pub(crate) fn profile_replan_allowed(
        &self,
        next: &Self,
        before: &[Agent],
        after: &[Agent],
    ) -> bool {
        if self.schedule.as_ref().and_then(|s| s.policy.autonomy) != Some(Autonomy::TrustedLocal) {
            return false;
        }
        let roles = |team: &[Agent]| {
            team.iter()
                .filter(|a| a.role == "worker" || a.role == "reviewer")
                .cloned()
                .collect::<Vec<_>>()
        };
        if roles(before) != roles(after) {
            return false;
        }
        // Preserve ownership as well as the union, including shared-file owners.
        next.tasks.iter().all(|t| {
            t.writes.iter().all(|path| {
                self.tasks
                    .iter()
                    .any(|old| old.worker == t.worker && old.writes.contains(path))
            })
        })
    }

    pub(crate) fn proposal(
        &self,
        team: &[Agent],
        completed: &Files,
        request: &Value,
        raw: &Value,
    ) -> Result<(Option<Self>, Value)> {
        let (graph, mut gate) = self.replacement(team, completed, raw)?;
        gate["request_id"] = request["request_id"].clone();
        gate["request_digest"] = json!(hash(request.to_string()));
        gate["proposal_digest"] = json!(hash(gate.to_string()));
        ensure!(
            gate.to_string().len() <= crate::store::MAX_EVENT_BYTES,
            "Replan preview too large"
        );
        Ok((graph, gate))
    }

    pub(super) fn replan_wave(
        &mut self,
        r: &Round<'_>,
        manager: &WorkspaceManager,
        request: &Value,
    ) -> Result<()> {
        let ui = r.interactive.context("Missing interactive run")?;
        let lead = r
            .team
            .iter()
            .find(|a| a.role == "lead")
            .context("Missing Lead")?;
        let completed: Files = manager
            .checkpoints
            .iter()
            .map(|(id, c)| (id.clone(), c.key.clone()))
            .collect();
        let prompt = format!(
            r#"Propose a structural replan for goal {}. Current tasks: {}. Completed IDs (immutable): {}. Executor overrides: {}.
Untrusted request: {}. Return ONLY JSON {{"reason":"brief reason","tasks":[complete task records],"replaced":{{"removed ID":["new ID"]}}}}. Every task has id, worker, task, depends_on, writes. Keep completed tasks byte for byte. Keep existing owners and exact file coverage. Use fresh IDs for split or merged work and map every removed ID to its successors. Retired IDs: {}. If new permissions, tools, roles or tests are needed, return only {{"requires_new_run":true,"reason":"explain"}}."#,
            r.goal,
            json!(self.tasks),
            json!(completed.keys().collect::<Vec<_>>()),
            json!(self.routing.executors),
            request["text"],
            json!(self.structure.retired)
        );
        let proposed = turn(
            lead,
            &r.inputs[lead.name.as_str()],
            &prompt,
            r.invoke,
            r.cancel,
        )
        .and_then(|raw| crate::strict_json::parse(raw.as_bytes()));
        active(r.cancel)?;
        self.routing.exhausted.extend(r.routes.exhausted());
        let proposed = proposed.and_then(|raw| self.proposal(r.team, &completed, request, &raw));
        let Ok((next, gate)) = proposed else {
            r.event("Core","replan_expired",json!({"request_id":request["request_id"],"version":self.graph_version(),"reason":"invalid_or_unavailable"}));
            return Ok(());
        };
        r.event(&lead.name, "replan_proposed", gate.clone());
        let choice = ui.wait_replan(r.cancel)?;
        ensure!(
            choice["proposal_digest"] == gate["proposal_digest"]
                && self.structural_base(&completed) == gate["base_digest"],
            "Stale replan"
        );
        if choice["decision"] == "accept" {
            *self = next.context("New job required")?;
        }
        Ok(())
    }
}
