//! Lexical candidates only. Verify every optional index hint against granted text.
use super::*;

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
pub(super) struct Query {
    snapshot: String,
    query: String,
    limit: Option<usize>,
    cursor: Option<Cursor>,
    hint: Option<Hint>,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Cursor {
    path: String,
    offset: usize,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Hint {
    source_file: String,
    source_location: String,
}

#[derive(PartialEq, Eq)]
pub(super) enum Kind {
    Search,
    Symbol,
    References,
}

fn word(c: char) -> bool {
    c.is_alphanumeric() || c == '_' || c == '$'
}

impl Kind {
    fn accepts(&self, before: &str, after: &str) -> bool {
        if *self == Self::Search {
            return true;
        }
        if before.ends_with(word) || after.starts_with(word) {
            return false;
        }
        *self == Self::References
            || matches!(
                before.split_whitespace().next_back(),
                Some(
                    "fn" | "func"
                        | "function"
                        | "def"
                        | "class"
                        | "enum"
                        | "struct"
                        | "interface"
                        | "trait"
                        | "type"
                        | "mod"
                        | "const"
                        | "let"
                        | "var"
                        | "protocol"
                )
            )
    }
}

impl Snapshot {
    pub(super) fn navigate(&self, kind: Kind, q: Query) -> Result<Value> {
        self.verify(&q.snapshot)?;
        let limit = q.limit.unwrap_or(32);
        ensure!((1..=64).contains(&limit), "Expected 1–64 matches");
        let needle = q.query.as_str();
        ensure!(
            (1..=256).contains(&needle.len()) && !needle.chars().any(char::is_control),
            "Invalid search text"
        );
        ensure!(
            kind == Kind::Search || needle.chars().all(word),
            "Expected one identifier"
        );
        if let Some(cursor) = &q.cursor {
            ensure!(
                self.source(&cursor.path)?
                    .text
                    .is_char_boundary(cursor.offset),
                "Invalid search cursor"
            );
        }
        let hint = if let Some(h) = &q.hint {
            ensure!(
                kind == Kind::Symbol && q.cursor.is_none(),
                "Expected initial symbol lookup"
            );
            self.source(&h.source_file)?;
            let line = h
                .source_location
                .strip_prefix('L')
                .and_then(|s| s.parse::<usize>().ok())
                .context("Invalid Graphify location")?;
            Some((&h.source_file, line))
        } else {
            None
        };

        let mut hits = Vec::new();
        for (path, source) in &self.files {
            if hint.is_some_and(|(file, _)| file != path)
                || q.cursor.as_ref().is_some_and(|c| path < &c.path)
            {
                continue;
            }
            let start = q
                .cursor
                .as_ref()
                .filter(|c| &c.path == path)
                .map_or(0, |c| c.offset);
            let mut line_start = 0;
            for (idx, line) in source.text.split_inclusive('\n').enumerate() {
                let line_no = idx + 1;
                let base = line_start;
                line_start += line.len();
                if line_start <= start || hint.is_some_and(|(_, n)| n != line_no) {
                    continue;
                }
                for (i, _) in line.match_indices(needle) {
                    let offset = base + i;
                    if offset < start || !kind.accepts(&line[..i], &line[i + needle.len()..]) {
                        continue;
                    }
                    if hits.len() == limit {
                        return Ok(json!({"matches":hits,"next":{"path":path,"offset":offset}}));
                    }
                    hits.push(json!({"path":path,"line":line_no,"offset":offset}));
                    if hint.is_some() {
                        return Ok(json!({"matches":hits,"next":null}));
                    }
                }
            }
        }
        ensure!(hint.is_none(), "Stale or unrecognized Graphify declaration");
        Ok(json!({"matches":hits,"next":null}))
    }
}
