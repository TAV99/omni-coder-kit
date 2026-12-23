//! A decision is authoritative only against the same validated boundary as its preview.
use super::*;

impl Replay {
    pub(crate) fn for_job(run_id: i64, enabled: bool, policy: Option<Policy>) -> Self {
        Self {
            run_id,
            structural: enabled,
            policy,
            ..Self::default()
        }
    }

    pub(crate) fn profile_replan_choice(&self, team: &[Agent], gate: &Value) -> Option<Value> {
        let (expected, next) = self.preview.as_ref()?;
        let current = self.plan.as_ref()?;
        if expected != gate || !current.profile_replan_allowed(next.as_ref()?, team, team) {
            return None;
        }
        let mut choice = crate::interaction::replan_choice(gate, "accept");
        choice["decided_by"] = json!("profile");
        choice["profile"] = json!(Autonomy::TrustedLocal);
        Some(choice)
    }
    pub(crate) fn replacement_graph(&self) -> Option<&Graph> {
        self.plan.as_ref().filter(|g| g.graph_version() > 1)
    }

    pub(super) fn structural_event(
        &mut self,
        team: &[Agent],
        phase: &str,
        actor: &str,
        kind: &str,
        value: Value,
    ) -> Result<()> {
        // Original provider-recovery requests do not carry structural request IDs.
        if kind == "replan_requested" && value.get("request_id").is_none() {
            ensure!(
                actor == "Core" && value.get("failed").is_some(),
                "Invalid recovery request"
            );
            return Ok(());
        }
        let g = self.plan.as_mut().context("No approved graph")?;
        ensure!(
            self.structural
                && self.attempt > 0
                && phase == if self.attempt == 1 { "cook" } else { "fix" }
                && self.merged.is_none()
                && self.steer_request.is_none()
                && g.graph_version() < 3
                && value["version"] == g.graph_version(),
            "Invalid structural change"
        );
        let lead = team.iter().any(|a| a.role == "lead" && a.name == actor);
        if kind == "replan_requested" {
            let id = value["request_id"].as_str().context("Missing replan ID")?;
            crate::steering::instruction(
                value["text"].as_str().context("Missing instruction")?,
                2048,
            )?;
            ensure!(
                self.change.is_none()
                    && self.requests.insert(id.to_owned())
                    && (actor == "Human" && value["key_digest"].is_string()
                        || lead && value.get("key_digest").is_none()),
                "Unexpected request"
            );
            self.change = Some(value);
            return Ok(());
        }
        let request = self.change.as_ref().context("Missing structural request")?;
        ensure!(
            value["request_id"] == request["request_id"],
            "Mismatched structural request"
        );
        if kind == "replan_expired" {
            ensure!(actor == "Core", "Invalid expiration");
            self.change = None;
            self.preview = None;
            return Ok(());
        }
        ensure!(
            self.state
                .values()
                .all(|s| matches!(s.as_str(), "completed" | "queued"))
                && self.state.values().any(|s| s == "queued")
                && self.quota_probes.is_empty()
                && self.quota_waits.is_empty(),
            "Not a safe boundary"
        );
        let mut completed = Files::new();
        for (id, state) in &self.state {
            if state == "completed" {
                completed.insert(
                    id.clone(),
                    g.checkpoints
                        .get(id)
                        .context("Missing completed checkpoint")?
                        .key
                        .clone(),
                );
            }
        }
        if kind == "replan_proposed" {
            ensure!(
                lead && self.preview.is_none(),
                "Invalid proposal author or timing"
            );
            g.routing.exhausted.extend(self.quota.iter().cloned());
            let raw = if value["requires_new_run"] == true {
                json!({"requires_new_run":true,"reason":value["reason"]})
            } else {
                json!({"tasks":value["tasks"],"reason":value["reason"],"replaced":value["replaced"]})
            };
            let (next, expected) = g.proposal(team, &completed, request, &raw)?;
            ensure!(expected == value, "Invalid structural preview");
            self.preview = Some((expected, next));
            return Ok(());
        }
        let (gate, next) = self
            .preview
            .as_ref()
            .context("Missing structural preview")?;
        if actor == "Core" {
            let mut expected = crate::interaction::replan_choice(gate, "accept");
            expected["decided_by"] = json!("profile");
            expected["profile"] = json!(Autonomy::TrustedLocal);
            ensure!(
                value == expected,
                "Unexpected Core replan fields or privileges"
            );
        }
        ensure!(
            ((actor == "Human"
                && value["key_digest"].is_string()
                && value.get("decided_by").is_none())
                || (actor == "Core"
                    && kind == "replan_applied"
                    && value.get("key_digest").is_none()
                    && value["decided_by"] == "profile"
                    && value["profile"] == "trusted_local"
                    && next
                        .as_ref()
                        .is_some_and(|next| g.profile_replan_allowed(next, team, team))))
                && value["proposal_digest"] == gate["proposal_digest"]
                && value["base_digest"] == gate["base_digest"]
                && gate["base_digest"] == g.structural_base(&completed),
            "Stale or unauthorized structural decision"
        );
        match kind {
            "replan_rejected" => ensure!(
                value["decision"] == "reject" && value["graph_version"] == g.graph_version(),
                "Invalid rejection"
            ),
            "replan_applied" => {
                let next = next.as_ref().context("Separate run required")?;
                ensure!(
                    value["decision"] == "accept"
                        && value["replaced"] == gate["replaced"]
                        && value["added"] == gate["added"]
                        && value["graph_version"] == next.graph_version(),
                    "Invalid graph transition"
                );
                let done = completed.keys().cloned().collect::<HashSet<_>>();
                self.state.retain(|id, _| done.contains(id));
                self.waves.retain(|id, _| done.contains(id));
                let invalid: HashSet<String> = serde_json::from_value(gate["invalidated"].clone())?;
                self.previous.retain(|id, _| !invalid.contains(id));
                self.restored.retain(|id, _| !invalid.contains(id));
                for (offset, wave) in next.remaining(&done)?.iter().enumerate() {
                    for task in wave {
                        self.state.insert(task.id.clone(), "queued".into());
                        self.waves
                            .insert(task.id.clone(), self.last_wave + offset + 1);
                    }
                }
                *g = next.clone();
            }
            _ => bail!("Unknown structural event"),
        }
        self.change = None;
        self.preview = None;
        Ok(())
    }
}
