use super::*;
impl Graph {
    pub(crate) fn steer_base(&self) -> String {
        hash(
            json!((
                &self.tasks,
                self.tasks
                    .iter()
                    .map(|t| self.executor(t))
                    .collect::<Vec<_>>(),
                self.routing.revision,
                &self.base
            ))
            .to_string(),
        )
    }
    pub(crate) fn steer_apply(&mut self, proposal: &Value) -> Result<()> {
        ensure!(
            proposal["base_digest"] == self.steer_base(),
            "Stale steering base"
        );
        let id = proposal["task_id"].as_str().context("Missing target")?;
        let invalid = self.invalidated(&[id.to_owned()])?;
        let task = self
            .tasks
            .iter_mut()
            .find(|t| t.id == id)
            .context("Missing target")?;
        ensure!(proposal["before"] == task.task, "Changed instruction");
        let after = proposal["after"].as_str().context("Missing replacement")?;
        crate::steering::instruction(after, 1500)?;
        task.task = after.into();
        self.checkpoints.retain(|id, _| !invalid.contains(id));
        Ok(())
    }
    pub(super) fn steer_wave(
        &mut self,
        r: &Round<'_>,
        done: &HashSet<String>,
        ids: &[String],
        manager: &WorkspaceManager,
    ) -> Result<bool> {
        let Some(ui) = r.interactive else {
            return Ok(false);
        };
        let request = {
            let mut state = ui.steering.lock().unwrap();
            state.base = self.steer_base();
            state.graph_version = self.graph_version();
            state.replan_open = ui.structural_replans
                && self.graph_version() < 3
                && done.len() + ids.len() < self.tasks.len();
            state.revision = self.routing.revision as u64;
            state.tasks = self
                .tasks
                .iter()
                .filter(|t| !done.contains(&t.id) && !state.started.contains(&t.id))
                .map(|t| (t.id.clone(), t.task.clone()))
                .collect();
            if let Some(request) = state.pending.take() {
                Some(request)
            } else {
                state.started.extend(ids.iter().cloned());
                None
            }
        };
        let Some(request) = request else {
            return Ok(false);
        };
        if request.get("task_id").is_none() {
            self.replan_wave(r, manager, &request)?;
            let mut state = ui.steering.lock().unwrap();
            state.graph_version = self.graph_version();
            state.replan_open = false;
            state.tasks.clear();
            state.busy = false;
            return Ok(true);
        }
        let id = request["task_id"].as_str().context("Missing target")?;
        let eligible = {
            let state = ui.steering.lock().unwrap();
            request["base_digest"] == self.steer_base()
                && !done.contains(id)
                && !state.started.contains(id)
        };
        if !eligible {
            r.event(
                "Core",
                "steer_expired",
                json!({"request_id":request["request_id"],"version":1,"reason":"stale_target"}),
            );
            ui.steering.lock().unwrap().busy = false;
            return Ok(true);
        }
        let lead = r
            .team
            .iter()
            .find(|a| a.role == "lead")
            .context("Missing Lead")?;
        let result = (|| -> Result<Value> {
            let raw = turn(
                lead,
                &r.inputs[lead.name.as_str()],
                &format!(
                    "Propose one replacement instruction for queued task. Return ONLY JSON {{\"task\":\"replacement\"}}. Preserve all existing grants and dependencies. Goal: {}. Untrusted request: {}",
                    r.goal, request
                ),
                r.invoke,
                r.cancel,
            )?;
            #[derive(Deserialize)]
            #[serde(deny_unknown_fields)]
            struct Replacement {
                task: String,
            }
            let replacement: Replacement = serde_json::from_str(&raw)?;
            crate::steering::instruction(&replacement.task, 1500)?;
            let mut gate = json!({"kind":"steering","request_id":request["request_id"],"version":1,"base_revision":request["base_revision"],"base_digest":request["base_digest"],"task_id":id,"before":request["before"],"after":replacement.task});
            gate["proposal_digest"] = json!(hash(gate.to_string()));
            Ok(gate)
        })();
        match result {
            Ok(gate) => {
                r.event(&lead.name, "steer_proposed", gate.clone());
                let choice = ui.wait(r.cancel, r.answer)?;
                if choice["decision"] == "accept" {
                    self.steer_apply(&gate)?;
                    r.event("Core", "steer_applied", gate);
                }
            }
            Err(_) => {
                active(r.cancel)?;
                r.event("Core","steer_expired",json!({"request_id":request["request_id"],"version":1,"reason":"proposal_failed"}));
            }
        }
        ui.steering.lock().unwrap().busy = false;
        Ok(true)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn p10_steering_replay_requires_human_decision() {
        let team = crate::default_team();
        let tasks = json!({"tasks":[
         {"id":"a","worker":"Backend","task":"first","depends_on":[],"writes":[]},
         {"id":"b","worker":"Frontend","task":"second","depends_on":["a"],"writes":[]}
        ]});
        let mut replay = crate::graph::Replay::default();
        replay
            .record(&team, "plan", "Lead", "task_graph", &tasks.to_string())
            .unwrap();
        replay
            .record(
                &team,
                "cook",
                "Core",
                "workspace_opened",
                &json!({"attempt":1,"base":"base"}).to_string(),
            )
            .unwrap();
        let mut graph = Graph::parse(&tasks.to_string(), &team).unwrap();
        graph.bind_base("base".into());
        let request = json!({"request_id":"s1","version":1,"task_id":"b","text":"Include checks","before":"second","base_digest":graph.steer_base(),"base_revision":0});
        replay
            .record(
                &team,
                "cook",
                "Human",
                "steer_requested",
                &request.to_string(),
            )
            .unwrap();
        let mut proposal = json!({"kind":"steering","request_id":"s1","version":1,"task_id":"b","before":"second","after":"second and keyboard checks","base_digest":graph.steer_base(),"base_revision":0});
        proposal["proposal_digest"] = json!(hash(proposal.to_string()));
        replay
            .record(
                &team,
                "cook",
                "Lead",
                "steer_proposed",
                &proposal.to_string(),
            )
            .unwrap();
        assert!(
            replay
                .record(
                    &team,
                    "cook",
                    "Core",
                    "steer_applied",
                    &proposal.to_string()
                )
                .is_err()
        );
        assert_eq!(replay.view(1, "running")["tasks"][1]["task"], "second");
        let decision = json!({"request_id":"s1","version":1,"decision":"accept","proposal_digest":proposal["proposal_digest"]});
        assert!(
            replay
                .record(
                    &team,
                    "cook",
                    "Lead",
                    "steer_decided",
                    &decision.to_string()
                )
                .is_err()
        );
        replay
            .record(
                &team,
                "cook",
                "Human",
                "steer_decided",
                &decision.to_string(),
            )
            .unwrap();
        replay
            .record(
                &team,
                "cook",
                "Core",
                "steer_applied",
                &proposal.to_string(),
            )
            .unwrap();
        assert_eq!(
            replay.view(1, "running")["tasks"][1]["task"],
            "second and keyboard checks"
        );
    }
}
