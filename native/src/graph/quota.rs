use super::*;
impl Graph {
    pub(super) fn retry_quota(
        &mut self,
        r: &Round<'_>,
        done: &mut HashSet<String>,
        failed: &mut Files,
        manager: &mut WorkspaceManager,
        wave: usize,
    ) -> Result<()> {
        if r.interactive.is_some_and(|ui| ui.manual_recovery) {
            return Ok(());
        }
        for id in failed.keys().cloned().collect::<Vec<_>>() {
            let task = self
                .tasks
                .iter()
                .find(|t| t.id == id)
                .context("Missing task")?
                .clone();
            if failed[&id] != "quota" || !self.choices(&task, r.team, true).is_empty() {
                continue;
            }
            let executor = r.agent(self.executor(&task));
            let Some(ticket) = r.routes.quota.claim(
                &executor.provider,
                "worker",
                Some(&id),
                r.stage,
                r.emit,
                r.cancel,
            )?
            else {
                continue;
            };
            active(r.cancel)?;
            self.routing.exhausted.remove(&executor.provider);
            r.routes.clear_exhausted(&executor.provider);
            r.event(&executor.name, "task_started", json!({"id":id,"wave":wave}));
            let result = self.submit(r, &task, manager).and_then(|output| {
                let mut staged = manager.clone();
                staged.merge(&task, executor, output, r)?;
                *manager = staged;
                Ok(())
            });
            active(r.cancel)?;
            let success = result.is_ok();
            if success {
                done.insert(id.clone());
                failed.remove(&id);
            } else {
                self.routing.exhausted.insert(executor.provider.clone());
                r.routes.mark_exhausted(&executor.provider);
                let reason = if result
                    .as_ref()
                    .err()
                    .is_some_and(|e| crate::provider::quota_error(&e.to_string()))
                {
                    "quota"
                } else {
                    "worker_error"
                };
                r.event(
                    &executor.name,
                    "task_failed",
                    json!({"id":id,"reason":reason}),
                );
                failed.insert(id, reason.into());
            }
            r.routes.quota.finish(ticket, success, r.stage, r.emit);
        }
        Ok(())
    }
}
