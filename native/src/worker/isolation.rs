//! Core owns this directory. Providers receive scoped text only, never its path.
//! Git metadata and the verification checkout live outside the editing surface.
use super::*;
use crate::{Agent, graph::Task, workspace::Files};
use std::{
    fs::{self, Permissions},
    io::Write,
    os::unix::fs::{DirBuilderExt, OpenOptionsExt, PermissionsExt},
    path::PathBuf,
};
use tempfile::TempDir;

pub(crate) fn binding(
    run: i64,
    attempt: u64,
    task: &Task,
    executor: &Agent,
    key: &str,
) -> Result<String> {
    ensure!(
        run > 0 && attempt > 0 && key.len() == 64,
        "Missing workspace identity"
    );
    // The checkpoint key also commits to the base, team, task, input and dependencies.
    Ok(hash(serde_json::to_vec(&(
        "isolated-v1",
        run,
        attempt,
        &task.id,
        &task.worker,
        &task.writes,
        &executor.name,
        &executor.provider,
        &executor.model,
        key,
    ))?))
}

// A pathname alone is insufficient after a long wait for a human answer.
// Keep the original directory open so its inode cannot be recycled under us.
pub(crate) struct OwnedDir {
    path: PathBuf,
    pin: fs::File,
    dir: Option<TempDir>,
}

impl OwnedDir {
    pub(crate) fn new(dir: TempDir) -> Result<Self> {
        let path = dir.path().canonicalize()?;
        let pin = fs::File::open(&path)?;
        Ok(Self {
            path,
            pin,
            dir: Some(dir),
        })
    }

    pub(crate) fn path(&self) -> Result<&Path> {
        let opened = self.pin.metadata()?;
        let current = self.path.symlink_metadata()?;
        ensure!(
            current.is_dir() && current.dev() == opened.dev() && current.ino() == opened.ino(),
            "Workspace root changed"
        );
        Ok(&self.path)
    }

    fn cleanup(&mut self) -> Result<()> {
        if let Some(dir) = self.dir.take() {
            if let Err(error) = self.path() {
                let _ = dir.keep();
                return Err(error);
            }
            dir.close()?;
        }
        Ok(())
    }

    pub(crate) fn close(mut self) -> Result<()> {
        self.cleanup()
    }
}

impl Drop for OwnedDir {
    fn drop(&mut self) {
        let _ = self.cleanup();
    }
}

pub(crate) struct Workspace {
    dir: OwnedDir,
    pub(super) base: Snapshot,
    pub(super) targets: HashSet<String>,
}

fn write(root: &Path, name: &str, text: &str) -> Result<()> {
    let path = root.join(name);
    fs::DirBuilder::new()
        .recursive(true)
        .mode(0o700)
        .create(path.parent().context("Missing parent")?)?;
    let mut file = fs::OpenOptions::new()
        .create_new(true)
        .write(true)
        .mode(0o600)
        .open(path)?;
    file.write_all(text.as_bytes())?;
    Ok(())
}

// Reject extra entries before descending. This also bounds the depth and entry count
// of the walk by the approved manifest, even when an unexpected directory is empty.
fn verify(root: &Path, expected: &Files) -> Result<()> {
    let mut pending = vec![PathBuf::new()];
    let mut seen = 0;
    while let Some(relative) = pending.pop() {
        let dir = root.join(&relative);
        let meta = dir.symlink_metadata()?;
        ensure!(
            meta.is_dir() && meta.mode() & 0o7777 == 0o700,
            "Invalid workspace directory"
        );
        for entry in fs::read_dir(dir)? {
            let entry = entry?;
            let path = relative.join(entry.file_name());
            let name = path.to_str().context("Invalid workspace path")?;
            let meta = entry.path().symlink_metadata()?;
            if meta.is_dir() {
                ensure!(
                    expected
                        .keys()
                        .any(|s| Path::new(s).starts_with(&path) && s != name),
                    "Unexpected workspace directory"
                );
                pending.push(path);
            } else {
                let text = expected.get(name).context("Unexpected workspace file")?;
                ensure!(
                    meta.is_file()
                        && meta.mode() & 0o7777 == 0o600
                        && meta.nlink() == 1
                        && meta.len() == text.len() as u64,
                    "Invalid workspace metadata"
                );
                let mut bytes = text.len();
                ensure!(
                    context::read_text(&entry.path(), &mut bytes)? == *text,
                    "Workspace content changed"
                );
                seen += 1;
            }
        }
    }
    ensure!(seen == expected.len(), "Missing workspace file");
    Ok(())
}

impl Workspace {
    pub(crate) fn prepare(snapshot: &str, task: &Task, digest: String) -> Result<Self> {
        let input: Value = serde_json::from_str(snapshot)?;
        let source: Files = serde_json::from_value(input["source"].clone())?;
        let creates: Vec<String> = serde_json::from_value(input["create_files"].clone())?;
        let targets: HashSet<_> = task.writes.iter().cloned().collect();
        ensure!(
            targets.len() == task.writes.len()
                && (1..=12).contains(&targets.len())
                && targets.iter().all(|name| valid_name(name))
                && source.len() + creates.len() == targets.len()
                && targets
                    .iter()
                    .all(|name| source.contains_key(name) || creates.contains(name)),
            "Task grant mismatch"
        );
        let dir = tempfile::Builder::new()
            .prefix("omni-worker-")
            .permissions(Permissions::from_mode(0o700))
            .tempdir()?;
        let dir = OwnedDir::new(dir)?;
        let root = dir.path()?;
        for (name, text) in &source {
            write(root, name, text)?;
        }
        verify(root, &source)?;
        let files = source
            .into_iter()
            .map(|(path, text)| {
                (
                    path,
                    Source {
                        digest: hash(&text),
                        text,
                        edit: true,
                    },
                )
            })
            .collect();
        Ok(Self {
            dir,
            base: Snapshot { files, digest },
            targets,
        })
    }

    pub(crate) fn normalize(&self, raw: &str) -> Result<String> {
        #[derive(Deserialize)]
        #[serde(deny_unknown_fields)]
        struct Proposal {
            summary: String,
            edits: Vec<patch::Edit>,
        }
        let value = strict_json::parse(raw.as_bytes())?;
        if value.get("edits").is_none() {
            return Ok(raw.to_owned());
        }
        let proposal: Proposal = serde_json::from_value(value)?;
        let changes = self.base.apply(&proposal.edits)?;
        let files: Vec<_> = changes
            .into_iter()
            .map(|(path, content)| json!({"path":path,"content":content}))
            .collect();
        Ok(json!({"summary":proposal.summary,"files":files}).to_string())
    }

    pub(crate) fn verify_anchors(&self, anchors: &[patch::Edit], output: &Files) -> Result<()> {
        if self.base.files.is_empty() {
            ensure!(anchors.is_empty(), "Unexpected creation anchor");
            return Ok(());
        }
        let actual = self.base.apply(anchors)?;
        ensure!(
            actual.len() == self.base.files.len()
                && actual.iter().all(|(p, t)| output.get(p) == Some(t)),
            "Worker patch differs from submission"
        );
        Ok(())
    }

    pub(crate) fn import(self, output: &Files) -> Result<String> {
        ensure!(
            output.len() == self.targets.len() && output.keys().all(|k| self.targets.contains(k)),
            "Incomplete isolated candidate"
        );
        let original = self
            .base
            .files
            .iter()
            .map(|(name, f)| (name.clone(), f.text.clone()))
            .collect();
        let root = self.dir.path()?;
        verify(root, &original)?;
        for (name, text) in output {
            context::check_edit(text, FILE_BYTES)?;
            if self.base.files.contains_key(name) {
                fs::remove_file(root.join(name))?;
            }
            write(root, name, text)?;
        }
        verify(self.dir.path()?, output)?;
        self.dir.close()?;
        Ok(self.base.digest)
    }
}
