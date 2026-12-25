//! Append-only references. A thread cursor spans independent event and discovery counters.
//! Content stays in the original journals, including private questions and source material.
use super::*;

pub(super) fn migrate(db: &Connection) -> Result<()> {
    let ready: bool = db.query_row(
        "SELECT EXISTS(SELECT 1 FROM sqlite_master WHERE type='table' AND name='thread_feed')",
        [],
        |r| r.get(0),
    )?;
    if ready {
        return Ok(());
    }
    db.execute_batch("
        CREATE TABLE thread_runs(run INTEGER PRIMARY KEY REFERENCES runs(id),thread INTEGER NOT NULL REFERENCES discovery_threads(id));
        CREATE INDEX thread_runs_thread ON thread_runs(thread,run);
        CREATE TABLE thread_feed(cursor INTEGER PRIMARY KEY,thread INTEGER NOT NULL REFERENCES discovery_threads(id),
            version INTEGER,event INTEGER UNIQUE REFERENCES events(seq),state TEXT,at INTEGER NOT NULL);
        CREATE INDEX thread_cursor ON thread_feed(thread,cursor);
        WITH RECURSIVE linked(run,thread) AS (
            SELECT run_id,thread FROM discovery_steps WHERE run_id IS NOT NULL
            UNION SELECT r.id,l.thread FROM runs r JOIN linked l ON r.parent=l.run
        ) INSERT INTO thread_runs SELECT * FROM linked;
        INSERT INTO thread_feed(thread,version,event,state,at)
            SELECT thread,version,NULL,state,created FROM discovery_steps
            UNION ALL SELECT l.thread,NULL,e.seq,NULL,e.at FROM events e JOIN thread_runs l ON e.run_id=l.run
            ORDER BY 5,3,2;
        CREATE TRIGGER thread_step_insert AFTER INSERT ON discovery_steps BEGIN
            INSERT INTO thread_feed(thread,version,state,at) VALUES(NEW.thread,NEW.version,NEW.state,NEW.created);
            INSERT INTO thread_runs(run,thread) SELECT NEW.run_id,NEW.thread WHERE NEW.run_id IS NOT NULL;
            INSERT INTO thread_feed(thread,event,at)
                SELECT NEW.thread,seq,at FROM events WHERE run_id=NEW.run_id ORDER BY seq;
        END;
        CREATE TRIGGER thread_step_finish AFTER UPDATE OF state ON discovery_steps WHEN OLD.state<>NEW.state BEGIN
            INSERT INTO thread_feed(thread,version,state,at) VALUES(NEW.thread,NEW.version,NEW.state,unixepoch());
        END;
        CREATE TRIGGER thread_run_child AFTER INSERT ON runs WHEN NEW.parent IS NOT NULL BEGIN
            INSERT INTO thread_runs(run,thread) SELECT NEW.id,thread FROM thread_runs WHERE run=NEW.parent;
        END;
        CREATE TRIGGER thread_event AFTER INSERT ON events BEGIN
            INSERT INTO thread_feed(thread,event,at) SELECT thread,NEW.seq,NEW.at FROM thread_runs WHERE run=NEW.run_id;
        END;")?;
    Ok(())
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
pub(crate) struct Page {
    thread: i64,
    #[serde(default)]
    after: i64,
    through: Option<i64>,
    limit: Option<usize>,
}

fn title(s: &str) -> Result<()> {
    text(s)?;
    ensure!(
        s.len() <= 200 && !s.chars().any(char::is_control),
        "Invalid thread title"
    );
    Ok(())
}

impl Store {
    pub(crate) fn thread_timeline(&self, q: Page) -> Result<Value> {
        self.discovery_thread(q.thread)?;
        let limit = q.limit.unwrap_or(50);
        let upper: i64 = self.0.query_row(
            "SELECT coalesce(max(cursor),0) FROM thread_feed WHERE thread=?1",
            [q.thread],
            |r| r.get(0),
        )?;
        let through = q.through.unwrap_or(upper);
        ensure!(
            (1..=100).contains(&limit) && 0 <= q.after && q.after <= through && through <= upper,
            "Invalid thread cursor"
        );
        let mut stmt = self.0.prepare(
            "SELECT f.cursor,f.at,f.version,f.state,f.event,coalesce(e.run_id,d.run_id),
          coalesce(e.kind,d.op),e.phase,e.agent,
          CASE WHEN e.kind IN ('worker_question','worker_escalated','worker_lead_answer','worker_peer_checked','worker_answer',
                           'pause_task','resume_task','stop_turn','cancel_task','recovery_selected')
               THEN json_extract(e.message,'$.task_id')
               WHEN e.kind IN ('turn_started','turn_finished','task_started','task_completed','task_failed','task_reused','task_blocked')
               THEN json_extract(e.message,'$.id') END,
          CASE WHEN e.kind IN ('worker_question','worker_escalated','worker_lead_answer','worker_peer_checked','worker_answer',
                           'pause_task','resume_task','stop_turn','cancel_task','turn_started','turn_finished')
               THEN json_extract(e.message,'$.turn_id') END
          FROM thread_feed f LEFT JOIN events e ON f.event=e.seq
          LEFT JOIN discovery_steps d ON d.thread=f.thread AND d.version=f.version
          WHERE f.thread=?1 AND f.cursor>?2 AND f.cursor<=?3 ORDER BY f.cursor LIMIT ?4",
        )?;
        let mut items=stmt.query_map(params![q.thread,q.after,through,limit as i64+1],|r|{
            Ok(json!({"cursor":r.get::<_,i64>(0)?,"at":r.get::<_,i64>(1)?,
              "version":r.get::<_,Option<i64>>(2)?,"state":r.get::<_,Option<String>>(3)?,
              "seq":r.get::<_,Option<i64>>(4)?,"run_id":r.get::<_,Option<i64>>(5)?,
              "kind":r.get::<_,String>(6)?,"phase":r.get::<_,Option<String>>(7)?,"agent":r.get::<_,Option<String>>(8)?,
              "task_id":r.get::<_,Option<String>>(9)?,"turn_id":r.get::<_,Option<i64>>(10)?}))
        })?.collect::<rusqlite::Result<Vec<_>>>()?;
        let more = items.len() > limit;
        items.truncate(limit);
        let next = if more {
            items[limit - 1]["cursor"].as_i64().unwrap()
        } else {
            through
        };
        Ok(
            json!({"thread":q.thread,"items":items,"through":through,"has_more":more,"next_after":next}),
        )
    }

    // Supply bounded facts, never raw output, source files, private replies or review text.
    pub(super) fn linked_runs(&self, id: i64) -> Result<Vec<Value>> {
        let mut stmt=self.0.prepare("SELECT r.id,r.status,r.parent,substr(json_extract(job,'$.goal'),1,512),
           (SELECT kind FROM events WHERE run_id=r.id AND kind IN ('tests_passed','tests_failed') ORDER BY seq DESC LIMIT 1),
           (SELECT kind FROM events WHERE run_id=r.id AND kind IN ('review_approved','review_rejected') ORDER BY seq DESC LIMIT 1)
            FROM thread_runs t JOIN runs r ON t.run=r.id WHERE t.thread=?1 ORDER BY t.run DESC LIMIT 8")?;
        let mut runs=stmt.query_map([id],|r|Ok(json!({"id":r.get::<_,i64>(0)?,"status":r.get::<_,String>(1)?,
            "parent":r.get::<_,Option<i64>>(2)?,"goal_excerpt":r.get::<_,String>(3)?,
            "last_test_event":r.get::<_,Option<String>>(4)?,"last_review_event":r.get::<_,Option<String>>(5)?})))?
            .collect::<rusqlite::Result<Vec<_>>>()?;
        for run in &mut runs {
            let id = run["id"].as_i64().unwrap();
            let accepted:Option<bool>=self.0.query_row("SELECT kind='candidate_accepted' FROM events WHERE run_id=?1 AND kind IN ('candidate_accepted','candidate_rejected') ORDER BY seq DESC LIMIT 1",[id],|r|r.get(0)).optional()?;
            run["accepted"] = json!(accepted);
            let files = super::super::reviewed_output(&self.0, id)
                .ok()
                .filter(|(_, proof, _)| proof.is_some())
                .map(|(_, _, files)| files.into_keys().collect::<Vec<_>>());
            run["files_total"] = json!(files.as_ref().map(Vec::len));
            run["files"] = json!(files.map(|mut f| {
                f.truncate(20);
                f
            }));
        }
        Ok(runs)
    }

    pub(super) fn library(
        &mut self,
        t: &mut Thread,
        step: &Step,
        action: Action,
    ) -> Result<ResultStep> {
        let mut output = Value::Null;
        let mut receipt = step.receipt();
        let tx = self.0.transaction()?;
        match action {
            Action::ThreadArchive { archived } => {
                ensure!(
                    t.snapshot.archived != archived,
                    "Thread already in requested state"
                );
                if archived {
                    let busy:bool=tx.query_row("SELECT EXISTS(SELECT 1 FROM thread_runs t JOIN runs r ON t.run=r.id WHERE thread=?1 AND status IN ('running','paused','cancelling'))",[t.id],|r|r.get(0))?;
                    ensure!(!busy, "Finish active runs first");
                }
                t.snapshot.archived = archived;
            }
            Action::ThreadRename { title: name } => {
                title(&name)?;
                t.snapshot.title = Some(name);
            }
            Action::ThreadFork {
                at_version,
                title: name,
            } => {
                title(&name)?;
                ensure!(
                    at_version > 0 && at_version <= t.version,
                    "Invalid fork point"
                );
                // The fork carries discussion only. A question cannot be bypassed by branching.
                let raw:String=tx.query_row("SELECT output FROM discovery_steps WHERE thread=?1 AND version<=?2 AND op='discovery_send' AND state='done' ORDER BY version DESC LIMIT 1",(t.id,at_version),|r|r.get(0)).context("No discussion to fork")?;
                let questions = serde_json::from_str::<Value>(&raw)?["questions"].take();
                let copied = conversation::exchanges(&tx, t, at_version)?;
                ensure!(!copied.is_empty(), "No bounded history to fork");
                let inherited_note = conversation::fork_note(&tx, t.id, at_version)?;
                let seed = Vec::new();
                let child = Snapshot {
                    origin: Some(json!({"thread":t.id,"version":at_version})),
                    seed,
                    has_chat: true,
                    title: Some(name),
                    questions: (!questions.is_null()).then_some(questions),
                    ..Default::default()
                };
                tx.execute("INSERT INTO discovery_threads(project,identity,provider,model,effort,open_key,snapshot)
                    VALUES(?1,?2,?3,?4,?5,?6,?7)",params![t.project,t.identity,t.provider,t.model,t.effort,
                    format!("fork-{}-{}",t.id,step.version),serde_json::to_string(&child)?])?;
                let child = tx.last_insert_rowid();
                // Child mutations keep their established zero-based revision.
                // Negative addresses identify immutable, child-owned copies.
                for (i, item) in copied.iter().enumerate() {
                    tx.execute("INSERT INTO discovery_copied(thread,version,input,output) VALUES(?1,?2,?3,?4)",params![child,i as i64-copied.len() as i64,item["input"].to_string(),item["lead"].to_string()])?;
                }
                if let Some(note) = inherited_note {
                    conversation::save_note(
                        &tx,
                        child,
                        0,
                        0,
                        note["text"].as_str(),
                        note["edited"] == true,
                    )?;
                }
                output = json!({"child":child});
                receipt["child"] = output["child"].clone();
            }
            _ => anyhow::bail!("Invalid library action"),
        }
        step.record(&tx, &t.snapshot, "done", &output, None)?;
        tx.commit()?;
        Ok(ResultStep::Receipt(receipt))
    }
}
