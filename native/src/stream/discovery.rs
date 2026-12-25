//! Private, bounded discovery state. Deliberately has no Debug implementation.
use serde_json::{Value, json};
use std::collections::{HashMap, HashSet};
const LIMIT: usize = 128 * 1024;
const VISIBLE: usize = 16 * 1024;

#[derive(Default)]
struct Field {
    all: String,
    visible: usize,
    checked: usize,
    candidates: super::candidates::Candidates,
    hidden: bool,
}
impl Field {
    fn append(&mut self, text: &str) -> bool {
        if self.hidden {
            return true;
        }
        if self.all.len() + text.len() > LIMIT || text.contains('\0') {
            return false;
        }
        if text.is_empty() {
            return true;
        }
        let old = self.checked;
        self.all.push_str(text);
        // Amortize the authoritative screen over small deltas. Nothing new is
        // published until screened; a batch is shorter than the held suffix.
        if self.all.len() - old < 32 {
            return true;
        }
        let text = self.all[old..].to_owned();
        self.checked = self.all.len();
        let mut start = old.saturating_sub(256);
        while !self.all.is_char_boundary(start) {
            start -= 1;
        }
        // Open shapes protect unbounded lookahead. Close/screen each candidate
        // once; screen only released bytes with bounded overlap. This avoids
        // treating an unfinished benign value/type as a completed credential.
        if !self.candidates.push(&self.all, old, &text) {
            return false;
        }
        let safe_end = self.candidates.hold().unwrap_or(self.all.len());
        if start < safe_end {
            // Keep the real left boundary of the bounded window. Otherwise a
            // cut inside `prefixgho_...` could invent a credential-token boundary
            // or make a prose substring look like a properties-line key.
            let context;
            let window = if start == 0 {
                &self.all[..safe_end]
            } else {
                let previous = self.all[..start].chars().next_back().unwrap();
                context = format!("x {previous}{}", &self.all[start..safe_end]);
                &context
            };
            if crate::context::check_text(window).is_err() {
                return false;
            }
        }
        self.publish(false);
        true
    }
    fn publish(&mut self, final_frame: bool) {
        let end = if final_frame {
            self.all.len()
        } else {
            self.all
                .char_indices()
                .rev()
                .nth(63)
                .map_or(0, |(i, _)| i)
                .min(self.candidates.hold().unwrap_or(usize::MAX))
        };
        self.visible = end;
        while !self.all.is_char_boundary(self.visible) {
            self.visible -= 1;
        }
    }
    fn finish(&mut self) -> bool {
        if self.hidden {
            return true;
        }
        if crate::context::check_text(&self.all).is_err() {
            return false;
        }
        self.publish(true);
        true
    }
    fn hide(&mut self) {
        *self = Self {
            hidden: true,
            ..Self::default()
        };
    }
    fn text(&self) -> &str {
        &self.all[..self.visible]
    }
}

// JSON lines are parsed once by serde. Inner JSON strings and keys are decoded
// character by character by this DFA; no growing prefix is parsed again.
#[derive(Default)]
struct Reply {
    other: String,
    keys: HashSet<String>,
    duplicate: bool,
    depth: usize,
    string: bool,
    escape: bool,
    unicode: Option<(u32, u8)>,
    high: Option<u16>,
    key: String,
    is_key: bool,
    key_ready: bool,
    target: bool,
    reading: bool,
    value_key: String,
}
impl Reply {
    fn push(&mut self, text: &str) -> Result<String, ()> {
        let mut out = String::new();
        for c in text.chars() {
            if self.string {
                if let Some((mut n, mut digits)) = self.unicode {
                    n = (n << 4) | c.to_digit(16).ok_or(())?;
                    digits += 1;
                    self.unicode = if digits == 4 { None } else { Some((n, digits)) };
                    if digits == 4 {
                        let n = n as u16;
                        if (0xd800..=0xdbff).contains(&n) {
                            if self.high.replace(n).is_some() {
                                return Err(());
                            }
                        } else {
                            let cp = if let Some(hi) = self.high.take() {
                                if !(0xdc00..=0xdfff).contains(&n) {
                                    return Err(());
                                }
                                0x10000 + ((hi as u32 - 0xd800) << 10) + (n as u32 - 0xdc00)
                            } else {
                                n as u32
                            };
                            self.character(char::from_u32(cp).ok_or(())?, &mut out);
                        }
                    }
                } else if self.escape {
                    self.escape = false;
                    if c == 'u' {
                        self.unicode = Some((0, 0));
                        continue;
                    }
                    let decoded = match c {
                        '"' => '"',
                        '\\' => '\\',
                        '/' => '/',
                        'b' => '\x08',
                        'f' => '\x0c',
                        'n' => '\n',
                        'r' => '\r',
                        't' => '\t',
                        _ => return Err(()),
                    };
                    if self.high.is_some() {
                        return Err(());
                    }
                    self.character(decoded, &mut out);
                } else if c == '\\' {
                    self.escape = true;
                } else if c == '"' {
                    if self.high.is_some() {
                        return Err(());
                    }
                    self.string = false;
                    if !self.target {
                        self.other.push('\n');
                    }
                    if self.is_key {
                        self.key_ready = true;
                        if self.depth == 1 && self.key == "read" {
                            self.reading = true;
                        }
                    }
                    self.target = false;
                } else {
                    if c < ' ' || self.high.is_some() {
                        return Err(());
                    }
                    self.character(c, &mut out);
                }
            } else {
                match c {
                    '{' | '[' => {
                        self.depth += 1;
                        if self.depth == 1 {
                            self.key_ready = false;
                        }
                    }
                    '}' | ']' => {
                        self.depth = self.depth.checked_sub(1).ok_or(())?;
                    }
                    ',' if self.depth == 1 => {
                        self.key_ready = false;
                        self.value_key.clear();
                    }
                    ':' if self.depth == 1 && self.key_ready => {
                        self.value_key = std::mem::take(&mut self.key);
                        if !self.keys.insert(self.value_key.clone()) {
                            self.duplicate = true;
                        }
                        if self.value_key == "read" {
                            self.reading = true;
                        }
                    }
                    '"' => {
                        self.string = true;
                        self.is_key = self.depth == 1 && !self.key_ready;
                        self.target = self.depth == 1 && self.value_key == "reply" && !self.is_key;
                        if self.is_key {
                            self.key.clear();
                        }
                    }
                    _ => {}
                }
            }
        }
        Ok(out)
    }
    fn character(&mut self, c: char, out: &mut String) {
        if self.target {
            out.push(c);
        }
        if !self.target && self.value_key != "note" {
            self.other.push(c);
        }
        if self.is_key && self.key.len() < 128 {
            self.key.push(c);
        }
    }
}
#[derive(Default)]
pub(crate) struct DiscoveryPreview {
    generation: u64,
    revision: u64,
    state: &'static str,
    provider: String,
    chat: bool,
    direct: bool,
    pending: Vec<u8>,
    raw: String,
    blocked: bool,
    epoch: u64,
    reply: Field,
    thinking: Field,
    decoder: Reply,
    steps: HashMap<u64, String>,
}
impl DiscoveryPreview {
    pub(crate) fn begin(&mut self, provider: &str, kind: &str) -> u64 {
        let generation = self.generation + 1;
        let revision = self.revision + 1;
        *self = Self {
            generation,
            revision,
            state: "waiting",
            provider: provider.into(),
            chat: matches!(kind, "chat" | "direct"),
            direct: kind == "direct",
            ..Self::default()
        };
        generation
    }
    pub(crate) fn cancel(&mut self) {
        let epoch = self.epoch + 1;
        let generation = self.generation;
        let revision = self.revision + 1;
        *self = Self {
            generation,
            revision,
            epoch,
            state: "none",
            ..Self::default()
        };
    }
    fn unavailable(&mut self) {
        self.cancel();
        self.state = "unavailable";
    }
    pub(crate) fn push(&mut self, generation: u64, bytes: &[u8]) {
        if generation != self.generation
            || matches!(self.state, "" | "none" | "unavailable" | "complete")
        {
            return;
        }
        // Split new bytes, never repeatedly scan or drain the accumulated prefix.
        for part in bytes.split_inclusive(|b| *b == b'\n') {
            if self.pending.len() + part.len() > 2 * 1024 * 1024 {
                self.unavailable();
                return;
            }
            self.pending.extend_from_slice(part);
            if part.last() == Some(&b'\n') {
                let line = std::mem::take(&mut self.pending);
                match serde_json::from_slice::<Value>(&line) {
                    Ok(v) => self.frame(&v),
                    Err(_) => self.unavailable(),
                }
                if self.state == "unavailable" {
                    return;
                }
            }
        }
    }
    fn text(&mut self, text: &str) {
        if self.raw.len() + text.len() > 2 * 1024 * 1024 {
            self.unavailable();
            return;
        }
        self.raw.push_str(text);
        match self.decoder.push(text) {
            Ok(decoded) if !self.blocked => {
                let end = decoded.floor_char_boundary(LIMIT.saturating_sub(self.reply.all.len()));
                if !self.reply.append(&decoded[..end]) {
                    let line = self
                        .reply
                        .all
                        .lines()
                        .find(|line| crate::context::check_text(line).is_err());
                    let narrow = line.is_some_and(|line| mask_line(line).is_ok());
                    if narrow {
                        self.blocked = true;
                    } else {
                        self.unavailable();
                    }
                }
            }
            Ok(_) => {}
            Err(()) => self.unavailable(),
        }
    }
    fn thought(&mut self, text: &str) {
        if !self.thinking.append(text) {
            self.thinking.hide();
        }
    }
    fn frame(&mut self, v: &Value) {
        let previous_len = self.reply.visible;
        let previous = (v["type"] == "result"
            || v["event"] == "result"
            || (v["type"] == "item.completed" && v["item"]["type"] == "agent_message"))
            .then(|| self.reply.text().to_owned());
        let known = match self.provider.as_str() {
            "claude" => {
                v["type"] == "result"
                    || (v["type"] == "stream_event"
                        && v["event"]["type"] == "content_block_delta"
                        && matches!(
                            v["event"]["delta"]["type"].as_str(),
                            Some("text_delta" | "thinking_delta")
                        ))
            }
            "codex" => {
                v["type"] == "turn.completed"
                    || (v["type"] == "item.completed"
                        && matches!(
                            v["item"]["type"].as_str(),
                            Some("reasoning" | "agent_message")
                        ))
            }
            "agy" => {
                v["event"] == "result"
                    || (v["event"] == "step_update"
                        && v["step_update"]["step_type"] == "agent_response")
            }
            _ => false,
        };
        if !known {
            return;
        }
        let final_frame = match self.provider.as_str() {
            "claude" => {
                if v["type"] == "stream_event" && v["event"]["type"] == "content_block_delta" {
                    let d = &v["event"]["delta"];
                    if d["type"] == "text_delta"
                        && let Some(t) = d["text"].as_str()
                    {
                        self.text(t);
                    }
                    if d["type"] == "thinking_delta"
                        && let Some(t) = d["thinking"].as_str()
                    {
                        self.thought(t);
                    }
                }
                if v["type"] == "result" {
                    // Final result is authoritative (some CLIs omit partial text).
                    if let Some(t) = v["result"].as_str() {
                        self.raw.clear();
                        self.blocked = false;
                        self.reply = Field::default();
                        self.decoder = Reply::default();
                        self.text(t);
                    }
                    true
                } else {
                    false
                }
            }
            "codex" => {
                if v["type"] == "item.completed"
                    && v["item"]["type"] == "agent_message"
                    && let Some(text) = v["item"]["text"].as_str()
                {
                    self.raw.clear();
                    self.reply = Field::default();
                    self.decoder = Reply::default();
                    self.blocked = false;
                    self.text(text);
                }
                if v["type"] == "item.completed"
                    && v["item"]["type"] == "reasoning"
                    && let Some(t) = v["item"]["text"].as_str()
                {
                    if !self.thinking.all.is_empty() {
                        self.thought("\n\n");
                    }
                    self.thought(t);
                }
                v["type"] == "turn.completed"
            }
            "agy" => {
                if v["event"] == "step_update" && v["step_update"]["step_type"] == "agent_response"
                {
                    let s = &v["step_update"];
                    if let (Some(i), Some(t)) = (s["step_index"].as_u64(), s["text_delta"].as_str())
                    {
                        let old = self.steps.entry(i).or_default();
                        let delta = if s["state"] == "DONE" && t.starts_with(old.as_str()) {
                            &t[old.len()..]
                        } else {
                            t
                        };
                        if old.len() + delta.len() > 2 * 1024 * 1024 {
                            self.unavailable();
                            return;
                        }
                        let delta = delta.to_owned();
                        old.push_str(&delta);
                        self.text(&delta);
                    }
                }
                if v["event"] == "result" {
                    if let Some(t) = v["result"]["response"].as_str() {
                        self.raw.clear();
                        self.blocked = false;
                        self.reply = Field::default();
                        self.decoder = Reply::default();
                        self.text(t);
                    }
                    true
                } else {
                    false
                }
            }
            _ => false,
        };
        if self.state == "unavailable" {
            return;
        }
        if final_frame {
            // Screen the decoded reply before truncation; raw JSON may be six
            // times larger. No unscreened suffix can become durable or visible.
            let framed = envelope(&self.raw, self.direct);
            let parsed = crate::strict_json::parse(framed.as_bytes());
            let decoded = parsed
                .as_ref()
                .ok()
                .and_then(|v| v.get("reply").and_then(Value::as_str).map(str::to_owned))
                .or_else(|| partial_reply(framed).ok())
                .or_else(|| {
                    (self.direct && parsed.is_err() && !framed.trim_start().starts_with('{'))
                        .then(|| self.raw.clone())
                });
            if let Some(decoded) = decoded {
                match screen_reply(&decoded) {
                    Ok((mut text, _)) => {
                        text.truncate(text.floor_char_boundary(LIMIT));
                        self.reply = Field {
                            all: text,
                            ..Field::default()
                        };
                        if !self.reply.finish() {
                            self.unavailable();
                            return;
                        }
                    }
                    Err(_) => {
                        self.unavailable();
                        return;
                    }
                }
            } else if self.blocked || !self.reply.finish() {
                self.unavailable();
                return;
            }
            if !self.thinking.finish() {
                self.thinking.hide();
            }
        }
        self.state = if self.decoder.reading {
            "reading"
        } else if final_frame {
            "complete"
        } else if !self.reply.all.is_empty() {
            "answering"
        } else if !self.thinking.all.is_empty() {
            "thinking"
        } else {
            "waiting"
        };
        if self.decoder.reading || !self.chat {
            self.reply.visible = 0;
        }
        if self.reply.visible < previous_len
            || previous.is_some_and(|p| !self.reply.text().starts_with(&p))
        {
            self.epoch += 1;
        }
        self.revision += 1;
    }
    pub(crate) fn view(&self) -> Value {
        json!({"generation":self.generation,"revision":self.revision,"state":if self.state.is_empty(){"none"}else{self.state},"text":&self.reply.text()[..self.reply.text().floor_char_boundary(VISIBLE)],"thinking":&self.thinking.text()[..self.thinking.text().floor_char_boundary(VISIBLE)]})
    }
    pub(crate) fn view_from(
        &self,
        from: usize,
        generation: Option<u64>,
        epoch: Option<u64>,
    ) -> Value {
        let text = self.reply.text();
        let from = if generation == Some(self.generation)
            && epoch == Some(self.epoch)
            && from <= text.len()
            && text.is_char_boundary(from)
        {
            from
        } else {
            0
        };
        let end = text.floor_char_boundary(from.saturating_add(VISIBLE).min(text.len()));
        let mut view = self.view();
        view["text"] = json!(&text[from..end]);
        view["from"] = json!(from);
        view["total"] = json!(text.len());
        view["epoch"] = json!(self.epoch);
        view
    }
}

// Only an exact single fence around one complete object is structural JSON.
pub(crate) fn envelope(raw: &str, direct: bool) -> &str {
    if !direct {
        return raw;
    }
    let trimmed = raw.trim();
    let inner = trimmed
        .strip_prefix("```json\n")
        .or_else(|| trimmed.strip_prefix("```\n"))
        .and_then(|s| s.strip_suffix("\n```"));
    if let Some(inner) = inner
        && serde_json::from_str::<Value>(inner).is_ok_and(|v| v.is_object())
    {
        return inner;
    }
    raw
}

// The same decoder serves live text and retained incomplete chat envelopes.
pub(crate) fn partial_reply(raw: &str) -> anyhow::Result<String> {
    anyhow::ensure!(
        raw.trim_start().starts_with('{') && crate::strict_json::recoverable(raw.as_bytes()),
        "Invalid chat envelope"
    );
    let mut decoder = Reply::default();
    let mut text = String::new();
    let mut damaged = false;
    let mut started = false;
    let mut closed = false;
    for c in raw.chars() {
        anyhow::ensure!(!closed || c.is_whitespace(), "Invalid chat envelope");
        let mut bytes = [0; 4];
        match decoder.push(c.encode_utf8(&mut bytes)) {
            Ok(piece) if !damaged => text.push_str(&piece),
            Ok(_) => {}
            Err(()) => {
                // Only an invalid character inside the reply string can be
                // recovered. Continue structural scanning, but keep no text
                // after that character and never reinterpret another envelope.
                anyhow::ensure!(decoder.target, "Invalid chat envelope");
                damaged = true;
                decoder.escape = false;
                decoder.unicode = None;
                decoder.high = None;
                if c == '"' {
                    decoder
                        .push("\"")
                        .map_err(|_| anyhow::anyhow!("Invalid chat envelope"))?;
                }
            }
        }
        started |= decoder.depth > 0;
        closed |= started && decoder.depth == 0;
    }
    anyhow::ensure!(
        !decoder.duplicate
            && !decoder.reading
            && (decoder.depth > 0 || damaged)
            && (!damaged || decoder.keys.iter().all(|k| k == "reply"))
            && (!decoder.is_key
                || decoder.key.is_empty()
                || ("questions".starts_with(&decoder.key) || "note".starts_with(&decoder.key)))
            && decoder
                .keys
                .iter()
                .all(|k| matches!(k.as_str(), "reply" | "questions" | "note"))
            && !text.trim().is_empty(),
        "Invalid chat envelope"
    );
    crate::context::check_text(&decoder.other)
        .map_err(|_| anyhow::anyhow!("credential_refused"))?;
    Ok(text)
}

// One authority for both retained replies and streaming candidate decisions.
// Return value offsets for the narrow single-line assignment test.
fn mask_line(line: &str) -> anyhow::Result<Vec<usize>> {
    use crate::context::check_text;
    if check_text(line).is_ok() {
        return Ok(Vec::new());
    }
    let lower = line.to_ascii_lowercase();
    let mut removed = vec![false; line.len()];
    let mut operators = Vec::new();
    for key in [
        "aws_secret_access_key",
        "access_token",
        "client_secret",
        "secret_key",
        "secretkey",
        "clientsecret",
        "accesstoken",
        "authtoken",
        "privatekey",
        "apikey",
        "api_key",
        "api-key",
        "auth_token",
        "private_key",
        "password",
        "passwd",
    ] {
        for (i, _) in lower.match_indices(key) {
            let rest = &line[i + key.len()..];
            let tail = rest
                .trim_start_matches(['\'', '"', '`'])
                .trim_start_matches([' ', '\t']);
            if tail.starts_with(['=', ':']) {
                removed[i..i + key.len()].fill(true);
                operators.push(line.len() - tail.len());
            }
        }
    }
    anyhow::ensure!(!operators.is_empty(), "credential_refused");
    let mut neutral = String::with_capacity(line.len());
    let mut removing = false;
    for (i, c) in line.char_indices() {
        if removed[i] {
            if !removing {
                neutral.push_str("omni_removed");
            }
            removing = true;
        } else {
            neutral.push(c);
            removing = false;
        }
    }
    check_text(&neutral).map_err(|_| anyhow::anyhow!("credential_refused"))?;
    Ok(operators.into_iter().map(|op| op + 1).collect())
}

// A fence opener cannot contain another backtick after its initial run.
fn fence(line: &str) -> Option<(u8, usize, &str)> {
    let line = line.trim_start();
    let c = *line.as_bytes().first()?;
    if !matches!(c, b'`' | b'~') {
        return None;
    }
    let n = line.bytes().take_while(|b| *b == c).count();
    (n >= 3).then_some((c, n, &line[n..]))
}

pub(crate) fn screen_reply(text: &str) -> anyhow::Result<(String, usize)> {
    use crate::context::check_text;
    if check_text(text).is_ok() {
        return Ok((text.to_owned(), 0));
    }
    let source: Vec<_> = text.split('\n').collect();
    let mut blocks = Vec::new();
    let mut start = 0;
    let mut brackets = Vec::new();
    let mut open = None;
    for (i, line) in source.iter().enumerate() {
        if let Some((kind, length)) = open {
            if fence(line)
                .is_some_and(|(c, n, tail)| c == kind && n >= length && tail.trim().is_empty())
            {
                if brackets.is_empty() {
                    blocks.push(start..i + 1);
                    start = i + 1;
                }
                open = None;
            }
        } else if let Some((c, n, tail)) = fence(line)
            && (c != b'`' || !tail.contains('`'))
        {
            if start < i && brackets.is_empty() {
                blocks.push(start..i);
                start = i;
            }
            open = Some((c, n));
        } else if line.trim().is_empty() && brackets.is_empty() {
            if start < i {
                blocks.push(start..i);
            }
            // Blank separators are retained verbatim, outside hidden blocks.
            blocks.push(i..i + 1);
            start = i + 1;
        } else {
            for c in line.chars() {
                match c {
                    '(' | '[' | '{' => brackets.push(c),
                    ')' | ']' | '}' => {
                        let expected = match c {
                            ')' => '(',
                            ']' => '[',
                            _ => '{',
                        };
                        if brackets.last() == Some(&expected) {
                            brackets.pop();
                        }
                    }
                    _ => {}
                }
            }
        }
    }
    if start < source.len() {
        blocks.push(start..source.len());
    }

    let mut hidden = vec![false; blocks.len()];
    let mut values = HashSet::new();
    for (i, block) in blocks.iter().enumerate() {
        // Screen every line, even those in a block already marked hidden.
        for line in &source[block.clone()] {
            if line.is_empty() {
                continue;
            }
            let offsets = mask_line(line)?;
            hidden[i] |= !offsets.is_empty();
            for &offset in &offsets {
                let value = line[offset..].trim();
                let whole = value.strip_suffix([';', ',']).unwrap_or(value).trim_end();
                let mut quoted = None;
                if let Some(q @ ('\'' | '"' | '`')) = value.chars().next() {
                    let mut escape = false;
                    for (end, c) in value.char_indices().skip(1) {
                        if escape {
                            escape = false;
                        } else if c == '\\' {
                            escape = true;
                        } else if c == q {
                            quoted = Some(&value[1..end]);
                            break;
                        }
                    }
                }
                for part in std::iter::once(whole).chain(quoted).chain(
                    value.split(|c: char| c.is_whitespace() || "\'\"`,;()[]{}<>=:".contains(c)),
                ) {
                    if part.chars().take(6).count() == 6 {
                        values.insert(part);
                        anyhow::ensure!(values.len() <= 64, "credential_refused");
                    }
                }
            }
        }
    }
    let mut result = String::with_capacity(text.len());
    let mut masked = 0;
    let mut previous_hidden = false;
    let mut blank = false;
    for (i, block) in blocks.iter().enumerate() {
        let first = source[block.start].as_ptr() as usize - text.as_ptr() as usize;
        let last = block.end - 1;
        let end = source[last].as_ptr() as usize - text.as_ptr() as usize + source[last].len();
        let body = &text[first..end];
        let separator = body.trim().is_empty();
        let fenced =
            fence(source[block.start]).is_some_and(|(c, _, tail)| c != b'`' || !tail.contains('`'));
        let indented = source[block.start].starts_with(char::is_whitespace);
        let hide = hidden[i]
            || values.iter().any(|value| body.contains(value))
            || (!fenced && previous_hidden && blank && indented && !separator);
        if separator {
            blank = true;
        } else {
            // Fences neither start nor continue an indented-block chain.
            previous_hidden = hide && !fenced;
            blank = false;
        }
        if i > 0 {
            result.push('\n');
        }
        if hide {
            masked += 1;
            result.push_str("[Omni: block hidden, possible credential]");
        } else {
            result.push_str(body);
        }
    }
    check_text(&result).map_err(|_| anyhow::anyhow!("credential_refused"))?;
    Ok((result, masked))
}
