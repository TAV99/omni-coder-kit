//! Original byte coordinates, exact anchors and one atomic in-memory candidate.
use super::*;
use crate::workspace::Files;

#[derive(Deserialize, Default, PartialEq, Eq)]
#[serde(rename_all = "snake_case")]
pub(super) enum Format {
    #[default]
    Unified,
    Edits,
}

#[derive(Clone, Debug, PartialEq, Eq, Deserialize, serde::Serialize)]
#[serde(deny_unknown_fields)]
pub(crate) struct Edit {
    pub(crate) path: String,
    pub(crate) offset: usize,
    pub(crate) old: String,
    pub(crate) new: String,
}

// The two inputs have already been checked against this same frozen base.
pub(crate) fn combine(path: &str, base: &str, edits: &[Edit]) -> Result<String> {
    let files = BTreeMap::from([(
        path.to_owned(),
        Source {
            text: base.to_owned(),
            digest: hash(base),
            edit: true,
        },
    )]);
    Snapshot {
        files,
        digest: String::new(),
    }
    .apply(edits)?
    .remove(path)
    .context("Missing merged result")
}

impl Snapshot {
    pub(super) fn apply(&self, edits: &[Edit]) -> Result<Files> {
        ensure!(
            (1..=128).contains(&edits.len()),
            "Expected 1–128 replacements"
        );
        let mut grouped = BTreeMap::<String, Vec<&Edit>>::new();
        for edit in edits {
            ensure!(self.source(&edit.path)?.edit, "Read-only grant");
            grouped.entry(edit.path.clone()).or_default().push(edit);
        }
        let mut changes = Files::new();
        let mut total = self.files.values().map(|s| s.text.len()).sum::<usize>();
        for (path, batch) in grouped {
            let base = &self.files[&path].text;
            let mut next = String::with_capacity(base.len());
            let mut cursor = 0;
            for edit in batch {
                ensure!(
                    !edit.old.is_empty() && edit.old != edit.new,
                    "Expected a changed, anchored edit"
                );
                let start = edit.offset;
                let end = start
                    .checked_add(edit.old.len())
                    .context("Invalid edit offset")?;
                ensure!(
                    start >= cursor && base.get(start..end) == Some(&edit.old),
                    "Overlapping, unordered or mismatched edit"
                );
                next.push_str(&base[cursor..start]);
                next.push_str(&edit.new);
                cursor = end;
            }
            next.push_str(&base[cursor..]);
            ensure!(next != *base, "Unchanged file");
            context::check_edit(&next, FILE_BYTES)?;
            total = total - base.len() + next.len();
            changes.insert(path, next);
        }
        ensure!(
            total <= TOTAL_BYTES,
            "Candidate exceeds snapshot byte limit"
        );
        Ok(changes)
    }

    pub(super) fn preview_patch(&self, edits: Vec<Edit>, format: Format) -> Result<Value> {
        let changes = self.apply(&edits)?;
        let mut files = Vec::new();
        let mut diff = String::new();
        for (path, text) in &changes {
            let source = &self.files[path];
            files.push(json!({"path":path,"base_sha256":source.digest,
                              "sha256":hash(text),"bytes":text.len()}));
            if format == Format::Edits {
                continue;
            }
            // Bound the line tables used by the existing unified diff renderer.
            ensure!(
                source.text.lines().count().max(text.lines().count()) <= 131072,
                "Too many lines for a unified preview"
            );
            let delta = crate::integration::unified(path, Some(&source.text), text);
            ensure!(
                !delta.is_empty() && diff.len() + delta.len() <= RESPONSE_BYTES,
                "Empty or oversized patch preview"
            );
            diff.push_str(&delta);
        }
        Ok(match format {
            Format::Unified => json!({"files":files,"diff":diff}),
            Format::Edits => json!({"files":files,"edits":edits}),
        })
    }
}
