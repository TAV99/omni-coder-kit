//! Stage each editor submission against the frozen inputs in a disposable repository.
//! Only Core can see the worktree. No provider receives a path or a Git capability.
use super::*;
use crate::worker::isolation::OwnedDir;
use std::{fs, io::Write, path::Path, process::Command, time::Duration};

pub(crate) const FAILURE: &str = "Task workspace verification failed";

#[derive(Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub(super) struct Evidence {
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub(super) isolation_digest: Option<String>,
    base_tree: String,
    result_tree: String,
    reused: bool,
    files: Vec<FileStat>,
}

#[derive(Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
struct FileStat {
    path: String,
    before: String,
    after: String,
    kind: String,
    additions: usize,
    deletions: usize,
}

pub(crate) fn git(root: &Path, args: &[&str], cancel: &AtomicBool) -> Result<String> {
    git_input(root, args, cancel, "")
}

pub(super) fn git_input(
    root: &Path,
    args: &[&str],
    cancel: &AtomicBool,
    input: &str,
) -> Result<String> {
    let mut cmd = Command::new("/usr/bin/git");
    cmd.current_dir(root)
        .env_clear()
        .env("HOME", root)
        .env("PATH", "/usr/bin:/bin")
        .env("GIT_CONFIG_NOSYSTEM", "1")
        .env("GIT_CONFIG_GLOBAL", "/dev/null")
        .env("GIT_ATTR_NOSYSTEM", "1")
        .env("GIT_ALLOW_PROTOCOL", "")
        .env("GIT_NO_LAZY_FETCH", "1")
        .env("GIT_TERMINAL_PROMPT", "0")
        .args([
            "--no-pager",
            "--no-replace-objects",
            "--literal-pathspecs",
            "-c",
            "core.hooksPath=/dev/null",
            "-c",
            "core.fsmonitor=false",
            "-c",
            "gc.auto=0",
            "-c",
            "user.name=Core",
            "-c",
            "user.email=core@localhost",
        ])
        .args(args);
    crate::project_git::disable_hooks(&mut cmd, cancel).map_err(|_| anyhow::anyhow!(FAILURE))?;
    let (status, stdout, _) =
        crate::provider::capture_process(cmd, input, cancel, Duration::from_secs(5))?;
    ensure!(status.success(), FAILURE);
    Ok(String::from_utf8(stdout)?)
}

fn put(root: &Path, path: &str, text: &str) -> Result<()> {
    ensure!(workspace::absent(root, path)?, FAILURE);
    let dest = root.join(path);
    fs::create_dir_all(dest.parent().context(FAILURE)?)?;
    fs::File::create_new(dest)?.write_all(text.as_bytes())?;
    Ok(())
}

fn index(root: &Path, cancel: &AtomicBool) -> Result<String> {
    git(root, &["add", "--force", "--all", "--", "."], cancel)?;
    Ok(git(root, &["write-tree"], cancel)?.trim().to_owned())
}

pub(super) struct Prepared {
    scratch: OwnedDir,
    tree: std::path::PathBuf,
    base_tree: String,
    data: Value,
    paths: HashSet<String>,
}

pub(super) fn prepare(snapshot: &str, task: &Task, cancel: &AtomicBool) -> Result<Prepared> {
    active(cancel)?;
    let data: Value = serde_json::from_str(snapshot)?;
    let scratch = OwnedDir::new(crate::held_scratch("omni-")?)?;
    // macOS may spell TMPDIR through /var. Resolve the private root once
    // so O_NOFOLLOW_ANY still rejects links under the workspace.
    let root = scratch.path()?;
    let seed = root.join("seed");
    let tree = root.join("task");
    fs::create_dir(&seed)?;
    git(&seed, &["init", "--quiet", "--template="], cancel)?;
    let mut paths = HashSet::new();
    for name in &task.writes {
        ensure!(
            paths.insert(name.clone()) && workspace::valid_name(name),
            FAILURE
        );
        if let Some(text) = data["source"].get(name) {
            put(&seed, name, text.as_str().context(FAILURE)?)?;
        } else {
            ensure!(
                data["create_files"]
                    .as_array()
                    .is_some_and(|a| a.iter().any(|p| p == name)),
                FAILURE
            );
        }
    }
    let base_tree = index(&seed, cancel)?;
    // The synthetic parent is unreachable outside this scratch directory.
    let parent = git(
        &seed,
        &["commit-tree", &base_tree, "-m", "Frozen task inputs"],
        cancel,
    )?;
    git(
        &seed,
        &[
            "worktree",
            "add",
            "--quiet",
            "--detach",
            "../task",
            parent.trim(),
        ],
        cancel,
    )?;
    Ok(Prepared {
        scratch,
        tree,
        base_tree,
        data,
        paths,
    })
}

impl Prepared {
    pub(super) fn finish(
        self,
        output: &TaskOutput,
        reused: bool,
        cancel: &AtomicBool,
    ) -> Result<Evidence> {
        active(cancel)?;
        let Self {
            scratch,
            tree,
            base_tree,
            data,
            mut paths,
        } = self;
        scratch.path()?;
        let mut files = vec![];
        for change in &output.files {
            let path = &change.path;
            ensure!(paths.remove(path), FAILURE);
            let before = if let Some(old) = data["source"].get(path) {
                let original = workspace::verified_source(&tree, path)?;
                ensure!(old == &original, FAILURE);
                fs::remove_file(tree.join(path))?;
                hash(original)
            } else {
                workspace::ABSENT.into()
            };
            put(&tree, path, &change.content)?;
            let after = hash(&change.content);
            let kind = if before == workspace::ABSENT {
                "created"
            } else if before == after {
                "unchanged"
            } else {
                "modified"
            };
            files.push(FileStat {
                path: path.clone(),
                before,
                after,
                kind: kind.into(),
                additions: 0,
                deletions: 0,
            });
        }
        ensure!(paths.is_empty(), FAILURE);
        let result_tree = index(&tree, cancel)?;
        // Verify what Git actually recorded, including files with zero changed lines.
        for file in &files {
            let blob = format!("{result_tree}:{}", file.path);
            ensure!(
                hash(workspace::verified_source(&tree, &file.path)?) == file.after
                    && git(
                        &tree,
                        &["hash-object", "--no-filters", "--", &file.path],
                        cancel
                    )? == git(&tree, &["rev-parse", "--verify", &blob], cancel)?,
                FAILURE
            );
        }
        let stats = git(
            &tree,
            &[
                "diff",
                "--cached",
                "--numstat",
                "-z",
                "--no-ext-diff",
                "--no-textconv",
                "--no-renames",
                "HEAD",
                "--",
            ],
            cancel,
        )?;
        let mut changed = files
            .iter_mut()
            .filter(|f| f.kind != "unchanged")
            .map(|f| (f.path.clone(), f))
            .collect::<BTreeMap<_, _>>();
        for record in stats.split_terminator('\0') {
            let mut fields = record.splitn(3, '\t');
            let added = fields.next().context(FAILURE)?.parse()?;
            let removed = fields.next().context(FAILURE)?.parse()?;
            let file = changed
                .remove(fields.next().context(FAILURE)?)
                .context(FAILURE)?;
            file.additions = added;
            file.deletions = removed;
        }
        ensure!(changed.is_empty(), FAILURE);
        scratch.close()?;
        Ok(Evidence {
            isolation_digest: None,
            base_tree,
            result_tree,
            reused,
            files,
        })
    }
}

impl Evidence {
    pub(super) fn digest(&self, checkpoint: &Checkpoint) -> Result<String> {
        Ok(hash(serde_json::to_vec(&(&checkpoint.key, self))?))
    }
}

pub(super) fn verify(
    value: &Value,
    checkpoint: &Checkpoint,
    reused: bool,
    expected: Option<String>,
) -> Result<()> {
    let evidence: Evidence = serde_json::from_value(value["workspace"].clone())?;
    ensure!(
        evidence.digest(checkpoint)? == value["workspace_digest"]
            && evidence.isolation_digest == expected
            && evidence.reused == reused
            && evidence.files.len() == checkpoint.output.files.len()
            && evidence
                .files
                .iter()
                .zip(&checkpoint.output.files)
                .all(|(stat, change)| {
                    stat.path == change.path && stat.after == hash(&change.content)
                }),
        FAILURE
    );
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    fn stage(
        snapshot: &str,
        task: &Task,
        output: &TaskOutput,
        reused: bool,
        cancel: &AtomicBool,
    ) -> Result<Evidence> {
        prepare(snapshot, task, cancel)?.finish(output, reused, cancel)
    }

    fn task(writes: &[&str]) -> Task {
        Task {
            id: "t".into(),
            task: "edit".into(),
            worker: "Editor".into(),
            depends_on: vec![],
            writes: writes.iter().map(|s| s.to_string()).collect(),
        }
    }

    #[test]
    fn worktree_default_preserves_serialized_policies() -> Result<()> {
        let old = json!({"max_parallel":4,"provider_limits":{},"order":"critical_path","worker_context":"full"});
        for data in [json!({}), json!({"workspace":"snapshot"})] {
            let policy: Policy = serde_json::from_value(data)?;
            assert_eq!(json!(policy), old);
            assert!(!policy.worktrees());
        }
        assert!(serde_json::from_value::<Policy>(json!({"workspace":"checkout"})).is_err());
        Ok(())
    }

    #[test]
    fn worktree_checks_new_and_unchanged_files_and_rejects_extra_outputs() -> Result<()> {
        let cancel = AtomicBool::new(false);
        let t = task(&["x.js", "lib/new.js"]);
        let snapshot=json!({"source":{"x.js":"unchanged","private.js":"outside"},"create_files":["lib/new.js","extra.js"]}).to_string();
        let mut out=TaskOutput::parse(&json!({"summary":"ok","files":[
            {"path":"x.js","content":"unchanged"},{"path":"lib/new.js","content":"first\nsecond\n"}]}).to_string(),&t,false)?;
        let proof = stage(&snapshot, &t, &out, false, &cancel)?;
        assert_eq!(proof.files.len(), 2);
        assert_eq!(proof.files[0].kind, "unchanged");
        assert_eq!(proof.files[0].additions, 0);
        assert_eq!(proof.files[1].kind, "created");
        assert_eq!(proof.files[1].before, workspace::ABSENT);
        assert_eq!(proof.files[1].additions, 2);
        out.files[0].path = "private.js".into();
        assert!(stage(&snapshot, &t, &out, false, &cancel).is_err());
        assert!(stage(&snapshot, &task(&["../x.js"]), &out, false, &cancel).is_err());
        assert!(stage(&snapshot, &task(&[".git/config"]), &out, false, &cancel).is_err());
        assert!(stage(&snapshot, &task(&["missing.js"]), &out, false, &cancel).is_err());
        assert!(stage(&snapshot, &t, &out, false, &AtomicBool::new(true)).is_err());
        Ok(())
    }
}
