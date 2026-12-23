use super::*;

pub(super) fn summary(value: &Value) -> Value {
    if value.get("request_id").is_none() {
        return value.clone();
    }
    let mut out = json!({"request_id":value["request_id"],"version":value["version"]});
    if let Some(version) = value.get("graph_version") {
        out["graph_version"] = version.clone();
    }
    out
}

impl Store {
    pub fn replan_replay(&self, id: i64, p: &Value, propose: bool) -> Result<Option<Value>> {
        let keys: &[&str] = if propose {
            &["id", "key", "text"]
        } else {
            &["id", "request_id", "version", "decision", "key"]
        };
        ensure!(
            p.as_object()
                .is_some_and(|o| o.len() == keys.len() && keys.iter().all(|k| o.contains_key(*k))),
            "Unexpected replan fields"
        );
        let key = p["key"].as_str().context("Missing key")?;
        ensure!(label(key), "Invalid key");
        crate::context::check_text(key)?;
        let saved: Option<(String, String)> = self
            .0
            .query_row(
                "SELECT kind,message FROM events WHERE run_id=?1 AND agent='Human'
             AND kind IN ('replan_requested','replan_applied','replan_rejected')
             AND json_extract(message,'$.key_digest')=?2",
                (id, workspace::hash(key)),
                |r| Ok((r.get(0)?, r.get(1)?)),
            )
            .optional()?;
        let Some((kind, raw)) = saved else {
            return Ok(None);
        };
        let v: Value = serde_json::from_str(&raw)?;
        ensure!(
            (kind == "replan_requested") == propose
                && keys
                    .iter()
                    .filter(|&&k| k != "id" && k != "key")
                    .all(|&k| p[k] == v[k]),
            "Key already used for a different replan command"
        );
        let mut receipt =
            json!({"id":id,"accepted":true,"request_id":v["request_id"],"replayed":true});
        if !propose {
            receipt["graph_version"] = v["graph_version"].clone();
        }
        Ok(Some(receipt))
    }

    pub fn replan(&self, id: i64, p: &Value) -> Result<Value> {
        ensure!(
            p.as_object().is_some_and(|o| o.len() == 2),
            "Expected id and request_id"
        );
        let rid = p["request_id"].as_str().context("Missing request ID")?;
        let run = self.run(id)?;
        let team: Vec<Agent> = serde_json::from_value(run["team"].clone())?;
        self.replay(id, &team)?;
        let mut stmt=self.0.prepare(
            "SELECT kind,message FROM events WHERE run_id=?1 AND kind IN
             ('replan_requested','replan_proposed','replan_applied','replan_expired','replan_rejected')
             AND json_extract(message,'$.request_id')=?2 ORDER BY seq"
        )?;
        let mut rows = stmt.query((id, rid))?;
        let mut view = json!({"request_id":rid});
        let mut state = None;
        while let Some(row) = rows.next()? {
            let v: Value = serde_json::from_str(&row.get::<_, String>(1)?)?;
            state = Some(match row.get::<_, String>(0)?.as_str() {
                "replan_requested" => {
                    view["version"] = v["version"].clone();
                    "queued"
                }
                "replan_proposed" => {
                    view = v;
                    "pending"
                }
                "replan_applied" => "applied",
                "replan_rejected" => "rejected",
                _ => {
                    view["reason"] = v["reason"].clone();
                    "expired"
                }
            });
        }
        let state = state.context("Unknown structural request")?;
        view["state"] = json!(if matches!(state, "pending" | "queued")
            && !matches!(run["status"].as_str(), Some("running" | "paused"))
        {
            "expired"
        } else {
            state
        });
        view["id"] = json!(id);
        Ok(view)
    }

    // Validate the recorded base and proposal again while holding the writer
    // transaction. Every new node gets its own stable paging cursor.
    pub fn commit_replan(&self, id: i64, phase: &str, kind: &str, v: &Value) -> Result<()> {
        self.commit_replan_author(id, phase, "Human", kind, v)
    }
    fn commit_replan_author(
        &self,
        id: i64,
        phase: &str,
        actor: &str,
        kind: &str,
        v: &Value,
    ) -> Result<()> {
        let tx = self.0.unchecked_transaction()?;
        let run = self.run(id)?;
        ensure!(
            run["status"] == "running" && run["structural_replans"] == true,
            "Inactive replan"
        );
        let team: Vec<Agent> = serde_json::from_value(run["team"].clone())?;
        let mut graph = self.replay(id, &team)?;
        let message = v.to_string();
        graph.record(&team, phase, actor, kind, &message)?;
        tx.execute(
            "INSERT INTO events(run_id,phase,agent,kind,message) VALUES(?1,?2,?3,?4,?5)",
            (id, phase, actor, kind, message),
        )?;
        if kind == "replan_applied" {
            for node in v["added"].as_array().context("Missing new task list")? {
                let declaration = json!({"id":node,"graph_version":v["graph_version"]});
                tx.execute("INSERT INTO events(run_id,phase,agent,kind,message) VALUES(?1,?2,'Core','task_declared',?3)",(id,phase,declaration.to_string()))?;
            }
        }
        tx.commit()?;
        Ok(())
    }
}

impl Store {
    // Open only the already initialized private journal. In particular, do not
    // run startup recovery while publishing to a live Interaction.
    pub(crate) fn publish_profile(
        home: &Path,
        id: i64,
        gate: &Value,
        budget: &crate::run_budget::Budget,
        ready: bool,
    ) -> Result<Option<Value>> {
        let connection = Connection::open_with_flags(
            home.join("core.sqlite3"),
            rusqlite::OpenFlags::SQLITE_OPEN_READ_WRITE,
        )?;
        connection.busy_timeout(std::time::Duration::from_millis(500))?;
        let db = Self(connection);
        if gate["kind"] == "correction" {
            let decided:bool=db.0.query_row("SELECT EXISTS(SELECT 1 FROM events e JOIN runs r ON r.id=e.run_id WHERE e.run_id=?1 AND r.status='running' AND e.kind='correction_requested' AND json_extract(e.message,'$.version')=?2)",(id,gate["version"].as_i64()),|r|r.get(0))?;
            ensure!(!decided, "Correction version already decided");
        }
        let result = if ready {
            if gate["kind"] == "replan" {
                db.profile_replan(id, gate)?
            } else {
                db.profile_correction(id, gate, budget)?
            }
        } else {
            None
        };
        if result.is_none() && gate["kind"] == "correction" {
            // Profiled corrections were persisted as proposals, not human gates.
            // Publish a human gate only after automatic arbitration declines.
            db.0.execute("INSERT INTO events(run_id,phase,agent,kind,message) SELECT ?1,'check','Core','awaiting_input',?2 WHERE EXISTS(SELECT 1 FROM runs WHERE id=?1 AND status='running')",(id,gate.to_string()))?;
        }
        Ok(result)
    }

    fn profile_ready(&self, id: i64) -> Result<bool> {
        Ok(self.0.query_row("SELECT status='running' AND NOT EXISTS(SELECT 1 FROM events m WHERE m.run_id=runs.id AND m.agent='Human' AND m.kind='lead_message' AND NOT EXISTS(SELECT 1 FROM events d WHERE d.run_id=m.run_id AND d.kind='lead_delivered' AND json_extract(d.message,'$.message_id')=json_extract(m.message,'$.message_id'))) FROM runs WHERE id=?1",[id],|r|r.get(0))?)
    }

    pub(crate) fn profile_replan(&self, id: i64, gate: &Value) -> Result<Option<Value>> {
        if !self.profile_ready(id)? {
            return Ok(None);
        }
        let run = self.run(id)?;
        let team: Vec<Agent> = serde_json::from_value(run["team"].clone())?;
        let replay = self.replay(id, &team)?;
        let Some(choice) = replay.profile_replan_choice(&team, gate) else {
            return Ok(None);
        };
        self.commit_replan_author(
            id,
            run["phase"].as_str().context("Missing phase")?,
            "Core",
            "replan_applied",
            &choice,
        )?;
        Ok(Some(choice))
    }

    fn profile_correction(
        &self,
        id: i64,
        gate: &Value,
        budget: &crate::run_budget::Budget,
    ) -> Result<Option<Value>> {
        if !self.profile_ready(id)? {
            return Ok(None);
        }
        let run = self.run(id)?;
        let team: Vec<Agent> = serde_json::from_value(run["team"].clone())?;
        let mut replay = self.replay(id, &team)?;
        let Some(choice) = replay.profile_correction_choice() else {
            return Ok(None);
        };
        if choice["version"] != gate["version"] {
            return Ok(None);
        }
        if let Some(limits) = run["execution_policy"].get("run_budget") {
            let report = self.execution_report(id)?;
            if report["run_budget"]["remaining_auto_retries"] == 0 || limits.is_null() {
                return Ok(None);
            }
        }
        let tx = self.0.unchecked_transaction()?;
        let events = std::sync::Mutex::new(Vec::new());
        budget.retry(1, "profile_correction", "check", &|p, a, k, m| {
            events
                .lock()
                .unwrap()
                .push((p.to_owned(), a.to_owned(), k.to_owned(), m.to_owned()))
        })?;
        for (phase, actor, kind, message) in events.into_inner().unwrap() {
            replay.record(&team, &phase, &actor, &kind, &message)?;
            tx.execute(
                "INSERT INTO events(run_id,phase,agent,kind,message) VALUES(?1,?2,?3,?4,?5)",
                (id, phase, actor, kind, message),
            )?;
        }
        replay.record(
            &team,
            "check",
            "Core",
            "correction_requested",
            &choice.to_string(),
        )?;
        tx.execute("INSERT INTO events(run_id,phase,agent,kind,message) VALUES(?1,'check','Core','correction_requested',?2)",(id,choice.to_string()))?;
        tx.commit()?;
        Ok(Some(choice))
    }
}

#[cfg(test)]
pub(crate) mod autonomy_tests {
    use super::*;

    pub(crate) fn replan() -> (tempfile::TempDir, Store, i64, Value) {
        let (dir, mut db, id) = crate::store::autonomy_tests::fixture("trusted_local");
        let run = db.run(id).unwrap();
        let team: Vec<Agent> = serde_json::from_value(run["team"].clone()).unwrap();
        let tasks = json!({"tasks":[{"id":"a","worker":"Backend","task":"first","writes":["a.js"],"depends_on":[]},
            {"id":"b","worker":"Frontend","task":"second","writes":["b.js"],"depends_on":[]}]});
        let mut g = crate::graph::Graph::parse(&tasks.to_string(), &team).unwrap();
        let policy = serde_json::from_value(run["execution_policy"].clone()).unwrap();
        g.bind_policy(&team, Some(&policy)).unwrap();
        db.0.execute(
            "UPDATE runs SET job=json_set(job,'$.structural_replans',json('true')) WHERE id=?1",
            [id],
        )
        .unwrap();
        db.update(id, "plan", "Lead", "task_graph", &tasks.to_string())
            .unwrap();
        db.update(
            id,
            "cook",
            "Core",
            "workspace_opened",
            &json!({"attempt":1}).to_string(),
        )
        .unwrap();
        let request = json!({"request_id":"r1","version":1,"text":"Split"});
        db.update(id, "cook", "Lead", "replan_requested", &request.to_string())
            .unwrap();
        let mut raw = tasks.clone();
        raw["tasks"][1]["id"] = json!("b2");
        raw["reason"] = json!("Same scope");
        raw["replaced"] = json!({"b":["b2"]});
        let (_, gate) = g
            .proposal(&team, &Default::default(), &request, &raw)
            .unwrap();
        db.update(id, "cook", "Lead", "replan_proposed", &gate.to_string())
            .unwrap();
        (dir, db, id, gate)
    }
    fn count(db: &Store, id: i64) -> i64 {
        db.0.query_row(
            "SELECT count(*) FROM events WHERE run_id=?1 AND kind='replan_applied'",
            [id],
            |r| r.get(0),
        )
        .unwrap()
    }
    #[test]
    fn autonomy_04_core_replan_rejects_changed_roles_paths_and_profile() {
        let (_dir, db, id, gate) = replan();
        let valid = db.profile_replan(id, &gate).unwrap().unwrap();
        for (field, value) in [
            ("reviewer", json!("Other")),
            ("worker", json!("Other")),
            ("writes", json!(["outside.js"])),
        ] {
            let mut forged = valid.clone();
            forged[field] = value;
            db.0.execute(
                "UPDATE events SET message=?1 WHERE run_id=?2 AND kind='replan_applied'",
                (forged.to_string(), id),
            )
            .unwrap();
            assert!(
                db.graph(id).is_err(),
                "accepted a Core replan changing {field}"
            );
        }
        db.0.execute(
            "UPDATE events SET message=?1 WHERE run_id=?2 AND kind='replan_applied'",
            (valid.to_string(), id),
        )
        .unwrap();
        for profile in ["balanced", "strict"] {
            db.0.execute(
                "UPDATE runs SET job=json_set(job,'$.execution_policy.autonomy',?1) WHERE id=?2",
                (profile, id),
            )
            .unwrap();
            assert!(
                db.graph(id).is_err(),
                "Core replan accepted under {profile}"
            );
        }
    }
    #[test]
    fn autonomy_05_core_wins_and_human_never_replays_core() {
        let (_dir, db, id, gate) = replan();
        let core = db.profile_replan(id, &gate).unwrap().unwrap();
        assert_eq!(count(&db, id), 1);
        assert_eq!(db.graph(id).unwrap()["graph_version"], 2);
        let human =
            json!({"id":id,"request_id":"r1","version":1,"decision":"accept","key":"human"});
        assert!(db.replan_replay(id, &human, false).unwrap().is_none());
        assert!(
            db.commit_replan(id, "cook", "replan_applied", &human)
                .is_err()
        );
        assert!(db.profile_replan(id, &gate).unwrap().is_none());
        assert_eq!(count(&db, id), 1);
        assert!(core.get("key_digest").is_none());
        let declarations: i64 =
            db.0.query_row(
                "SELECT count(*) FROM events WHERE run_id=?1 AND kind='task_declared'",
                [id],
                |r| r.get(0),
            )
            .unwrap();
        assert_eq!(declarations, 1);
    }
    #[test]
    fn autonomy_05_human_wins_and_core_does_not_decide_again() {
        let (_dir, db, id, gate) = replan();
        let mut human = crate::interaction::replan_choice(&gate, "accept");
        human["key_digest"] = json!(workspace::hash("human"));
        db.commit_replan(id, "cook", "replan_applied", &human)
            .unwrap();
        assert!(db.profile_replan(id, &gate).unwrap().is_none());
        assert_eq!(count(&db, id), 1);
        assert_eq!(db.graph(id).unwrap()["graph_version"], 2);
    }
    #[test]
    fn autonomy_05_failed_commit_rolls_back_decision_and_declarations() {
        let (_dir, db, id, gate) = replan();
        db.0.execute_batch("CREATE TRIGGER deny_declaration BEFORE INSERT ON events WHEN NEW.kind='task_declared' BEGIN SELECT RAISE(ABORT,'injected'); END;").unwrap();
        assert!(db.profile_replan(id, &gate).is_err());
        assert_eq!(count(&db, id), 0);
        assert_eq!(db.graph(id).unwrap()["graph_version"], 1);
        db.0.execute_batch("DROP TRIGGER deny_declaration").unwrap();
        assert!(db.profile_replan(id, &gate).unwrap().is_some());
        assert_eq!(count(&db, id), 1);
    }
}
