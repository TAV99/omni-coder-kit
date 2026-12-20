//! Immutable private Git refs bind wave boundaries to journaled task outputs.
//! Source stays in the existing SQLite artifact store. A ref grants no authority.
use super::*;
use std::{
    fs,
    os::unix::fs::DirBuilderExt,
    path::{Path, PathBuf},
};

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
#[serde(deny_unknown_fields)]
pub(crate) struct Wave {
    pub attempt: usize,
    pub wave: usize,
    pub digest: String,
}

#[derive(Serialize, Deserialize)]
struct Manifest {
    run: i64,
    attempt: usize,
    wave: usize,
    base: String,
    plan: String,
    tasks: Files,
}

fn repo(home: &Path, id: i64, create: bool) -> Result<PathBuf> {
    let root = home.join("waves").join(format!("{id}.git"));
    crate::client::private_dir(home)?;
    for path in [root.parent().unwrap(), root.as_path()] {
        if create && !path.exists() {
            match fs::DirBuilder::new().mode(0o700).create(path) {
                Err(e) if e.kind() != std::io::ErrorKind::AlreadyExists => return Err(e.into()),
                _ => (),
            }
        }
        crate::client::private_dir(path)?;
    }
    Ok(root)
}

impl Wave {
    fn name(&self) -> String {
        format!("refs/omni/attempt-{}/wave-{}", self.attempt, self.wave)
    }

    fn publish(home: &Path, data: Manifest, cancel: &AtomicBool) -> Result<Self> {
        let root = repo(home, data.run, true)?;
        if !root.join("HEAD").exists() {
            worktree::git(&root, &["init", "--quiet", "--bare", "--template="], cancel)?;
        }
        let body = serde_json::to_string(&data)?;
        let item = Self {
            attempt: data.attempt,
            wave: data.wave,
            digest: hash(&body),
        };
        let oid = worktree::git_input(&root, &["hash-object", "-w", "--stdin"], cancel, &body)?;
        // Empty old value means create-only. A collision never rewrites history.
        worktree::git(&root, &["update-ref", &item.name(), oid.trim(), ""], cancel)?;
        Ok(item)
    }

    fn read(&self, home: &Path, id: i64) -> Result<Manifest> {
        let root = repo(home, id, false)?;
        let data = worktree::git(
            &root,
            &["cat-file", "blob", &self.name()],
            &AtomicBool::new(false),
        )?;
        ensure!(hash(&data) == self.digest, "Wave checkpoint changed");
        let manifest: Manifest = serde_json::from_str(&data)?;
        ensure!(
            (manifest.run, manifest.attempt, manifest.wave) == (id, self.attempt, self.wave),
            "Wave identity changed"
        );
        Ok(manifest)
    }
}

impl Graph {
    pub(super) fn capture_wave(
        &self,
        r: &Round<'_>,
        index: usize,
        manager: &WorkspaceManager,
    ) -> Result<()> {
        let Some(ui) = r.interactive else {
            return Ok(());
        };
        let Some(home) = ui.checkpoint_home.as_deref() else {
            return Ok(());
        };
        if !ui.execution_policy.as_ref().is_some_and(Policy::isolated) {
            return Ok(());
        }
        let mut tasks = Files::new();
        for (id, checkpoint) in &manager.checkpoints {
            tasks.insert(id.clone(), hash(serde_json::to_vec(checkpoint)?));
        }
        let manifest = Manifest {
            run: ui.run_id,
            attempt: r.attempt,
            wave: index,
            base: self.base.clone(),
            plan: hash(serde_json::to_vec(&self.tasks)?),
            tasks,
        };
        let wave = Wave::publish(home, manifest, r.cancel)?;
        r.event("Core", "wave_checkpoint", serde_json::to_value(wave)?);
        Ok(())
    }

    // A child may reuse only a dependency-closed subset of the current replay.
    // Never revive invalidated work, mutate the parent, or carry review decisions.
    pub(crate) fn rewind(&mut self, home: &Path, id: i64, point: &Wave) -> Result<()> {
        let data = point.read(home, id)?;
        ensure!(
            data.base == self.base && data.plan == hash(serde_json::to_vec(&self.tasks)?),
            "Checkpoint inputs or plan changed"
        );
        for (key, digest) in &data.tasks {
            let checkpoint = self
                .checkpoints
                .get(key)
                .context("Missing checkpoint task")?;
            ensure!(
                *digest == hash(serde_json::to_vec(checkpoint)?),
                "Checkpoint task changed"
            );
            let task = self
                .tasks
                .iter()
                .find(|t| &t.id == key)
                .context("Task no longer exists")?;
            ensure!(
                task.depends_on
                    .iter()
                    .all(|dep| data.tasks.contains_key(dep)),
                "Incomplete checkpoint dependencies"
            );
        }
        self.checkpoints
            .retain(|key, _| data.tasks.contains_key(key));
        self.routing
            .executors
            .retain(|key, _| data.tasks.contains_key(key));
        Ok(())
    }
}

#[test]
fn refs_are_private_immutable_and_verified_before_rewind() {
    let home = crate::private_scratch().unwrap();
    let cancel = AtomicBool::new(false);
    let make = |wave| Manifest {
        run: 7,
        attempt: 1,
        wave,
        base: "base".into(),
        plan: hash("[]"),
        tasks: Files::new(),
    };
    let point = Wave::publish(home.path(), make(1), &cancel).unwrap();
    assert!(Wave::publish(home.path(), make(1), &cancel).is_err());
    assert_eq!(point.read(home.path(), 7).unwrap().base, "base");
    assert!(point.read(home.path(), 8).is_err());
    let mut graph: Graph = serde_json::from_value(json!({"tasks":[]})).unwrap();
    assert!(graph.rewind(home.path(), 7, &point).is_err());
    graph.bind_base("base".into());
    graph.rewind(home.path(), 7, &point).unwrap();
    let other = Wave::publish(home.path(), make(2), &cancel).unwrap();
    let root = repo(home.path(), 7, false).unwrap();
    worktree::git(
        &root,
        &["update-ref", &point.name(), &other.name()],
        &cancel,
    )
    .unwrap();
    assert!(graph.rewind(home.path(), 7, &point).is_err());
}
