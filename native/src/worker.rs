//! Offline, single-request worker operations. Only the caller supplies grants.
use crate::{
    context, strict_json,
    workspace::{hash, valid_name},
};
use anyhow::{Context, Result, ensure};
use serde::Deserialize;
use serde_json::{Value, json};
use std::{
    collections::{BTreeMap, HashSet},
    io::Read,
    os::unix::fs::MetadataExt,
    path::Path,
};

pub(crate) mod artifacts;
pub(crate) mod budget;
pub(crate) mod isolation;
mod navigation;
pub(crate) mod patch;
pub(crate) mod providers;
use navigation::{Kind, Query};

pub(crate) const FILE_BYTES: usize = 4 * 1024 * 1024;
pub(crate) const TOTAL_BYTES: usize = 16 * 1024 * 1024;
const REQUEST_BYTES: usize = 64 * 1024;
const RESPONSE_BYTES: usize = 128 * 1024;

struct Source {
    text: String,
    digest: String,
    edit: bool,
}

struct Snapshot {
    files: BTreeMap<String, Source>,
    digest: String,
}

#[derive(Deserialize)]
#[serde(tag = "op", rename_all = "snake_case", deny_unknown_fields)]
enum Request {
    List {},
    Patch {
        snapshot: String,
        edits: Vec<patch::Edit>,
        #[serde(default)]
        format: patch::Format,
    },
    Search(Query),
    Symbol(Query),
    References(Query),
    Read {
        snapshot: String,
        path: String,
        offset: usize,
        bytes: usize,
    },
}

impl Snapshot {
    fn open(project: &Path, grants: &[String]) -> Result<Self> {
        let (pairs, tail) = grants.as_chunks::<2>();
        ensure!(
            (1..=32).contains(&pairs.len()) && tail.is_empty(),
            "Expected 1–32 exact --read or --edit paths"
        );
        let root = project.canonicalize()?;
        let meta = root.metadata()?;
        ensure!(meta.is_dir(), "Expected a project directory");
        let mut files = BTreeMap::new();
        let mut names = HashSet::new();
        let mut remaining = TOTAL_BYTES;
        let mut editors = 0;
        for [permission, name] in pairs {
            let path = Path::new(name);
            let edit = match permission.as_str() {
                "--read" => false,
                "--edit" => true,
                _ => anyhow::bail!("Expected --read or --edit"),
            };
            editors += usize::from(edit);
            ensure!(editors <= 12, "Too many editable files");
            ensure!(
                valid_name(name)
                    && context::source_file(path)
                    && names.insert(name.to_ascii_lowercase()),
                "Invalid or duplicate source path"
            );
            let checked = context::checked_path(&root, path)?;
            let mut limit = FILE_BYTES.min(remaining);
            ensure!(
                checked.symlink_metadata()?.len() <= limit as u64,
                "Source exceeds file or snapshot byte limit"
            );
            let text = context::read_text(&checked, &mut limit)?;
            remaining -= text.len();
            files.insert(
                name.clone(),
                Source {
                    digest: hash(&text),
                    text,
                    edit,
                },
            );
        }
        let manifest: Vec<_> = files
            .iter()
            .map(|(path, f)| (path, f.edit, &f.digest))
            .collect();
        let digest = hash(serde_json::to_vec(&(
            "worker-v1",
            root,
            meta.dev(),
            meta.ino(),
            manifest,
        ))?);
        Ok(Self { files, digest })
    }

    fn source(&self, path: &str) -> Result<&Source> {
        self.files.get(path).context("Path outside grant")
    }

    fn verify(&self, snapshot: &str) -> Result<()> {
        ensure!(snapshot == self.digest, "Stale worker snapshot");
        Ok(())
    }

    fn read(&self, path: &str, offset: usize, bytes: usize) -> Result<Value> {
        ensure!((1..=16384).contains(&bytes), "Expected 1–16384 bytes");
        let source = self.source(path)?;
        let text = &source.text;
        ensure!(text.is_char_boundary(offset), "Invalid UTF-8 start offset");
        let end = text.floor_char_boundary((offset + bytes).min(text.len()));
        ensure!(
            end > offset || end == text.len(),
            "Page too small for UTF-8 character"
        );
        Ok(json!({"path":path,"sha256":source.digest,"offset":offset,
            "text":&text[offset..end],"next":(end<text.len()).then_some(end)}))
    }

    fn execute(&self, request: Request) -> Result<Value> {
        let mut reply = match request {
            Request::List {} => {
                let files: Vec<_> = self
                    .files
                    .iter()
                    .map(|(path, f)| {
                        json!({
                            "path":path,"edit":f.edit,"bytes":f.text.len(),"sha256":f.digest
                        })
                    })
                    .collect();
                json!({"files":files})
            }
            Request::Patch {
                snapshot,
                edits,
                format,
            } => {
                self.verify(&snapshot)?;
                self.preview_patch(edits, format)?
            }
            Request::Search(q) => self.navigate(Kind::Search, q)?,
            Request::Symbol(q) => self.navigate(Kind::Symbol, q)?,
            Request::References(q) => self.navigate(Kind::References, q)?,
            Request::Read {
                snapshot,
                path,
                offset,
                bytes,
            } => {
                self.verify(&snapshot)?;
                self.read(&path, offset, bytes)?
            }
        };
        reply["snapshot"] = json!(self.digest);
        Ok(reply)
    }
}

/// Execute a local preview without service state, network calls or project writes.
pub fn worker_preview(project: &Path, grants: &[String], input: impl Read) -> Result<String> {
    let mut bytes = Vec::new();
    input
        .take(REQUEST_BYTES as u64 + 1)
        .read_to_end(&mut bytes)?;
    ensure!(bytes.len() <= REQUEST_BYTES, "Worker request too large");
    let request = serde_json::from_value(strict_json::parse(&bytes)?)
        .map_err(|_| anyhow::anyhow!("Invalid worker request"))?;
    let response = Snapshot::open(project, grants)?
        .execute(request)?
        .to_string();
    ensure!(
        response.len() <= RESPONSE_BYTES,
        "Worker response too large"
    );
    Ok(response)
}
