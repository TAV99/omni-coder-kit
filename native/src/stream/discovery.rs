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
                    let narrow = line.is_some_and(|line| mask_line(line, false, &[]).is_ok());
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

// Conservative expression checks, not a source-language parser. Ambiguous
// continuation syntax is refused instead of attempting to redact its value.
fn unfinished_word(word: &str) -> bool {
    matches!(
        word.to_ascii_lowercase().as_str(),
        "or" | "and" | "not" | "await" | "return" | "else" | "if" | "in" | "new"
    )
}
fn keyword(word: &str) -> bool {
    unfinished_word(word)
        || matches!(
            word.to_ascii_lowercase().as_str(),
            "let"
                | "const"
                | "var"
                | "export"
                | "for"
                | "while"
                | "loop"
                | "match"
                | "case"
                | "break"
                | "continue"
                | "fn"
                | "def"
                | "class"
                | "import"
                | "from"
                | "async"
                | "try"
                | "catch"
                | "finally"
                | "throw"
                | "raise"
                | "pass"
                | "do"
                | "then"
                | "end"
                | "fi"
                | "done"
        )
}
fn quoted_end(text: &str) -> Option<usize> {
    let q = text
        .chars()
        .next()
        .filter(|c| matches!(c, '\'' | '"' | '`'))?;
    let mut escape = false;
    for (i, c) in text.char_indices().skip(1) {
        if escape {
            escape = false;
        } else if c == '\\' {
            escape = true;
        } else if c == q {
            return Some(i + c.len_utf8());
        }
    }
    None
}
fn complete_literal(text: &str) -> bool {
    if matches!(text.chars().next(), Some('\'' | '"' | '`')) {
        return quoted_end(text) == Some(text.len());
    }
    !text.is_empty()
        && !keyword(text)
        && (text
            .chars()
            .all(|c| c.is_alphanumeric() || matches!(c, '_' | '$'))
            || text.parse::<f64>().is_ok())
}
// Positive lookahead grammar shared by final validation and live holdback.
// This is deliberately not a source-language parser: unknown forms refuse.
fn stands_alone(masked: &str, following: &[&str], block: bool) -> bool {
    let whitespace = |s: &str| s.len() - s.trim_start_matches([' ', '\t']).len();
    let no_deeper = |next: &str, base: &str| {
        if base.starts_with(next) {
            return true;
        }
        if next.starts_with(base) {
            return false;
        }
        // Divergent mixed-tab prefixes have no trustworthy column ordering.
        !next.contains('\t') && (base.contains('\t') || next.len() <= base.len())
    };
    let prefix = &masked[..whitespace(masked)];
    let masked_body = &masked[prefix.len()..];
    let key_prefix = if let Some(item) = masked_body.strip_prefix("- ") {
        format!("{prefix}  {}", &item[..whitespace(item)])
    } else {
        prefix.to_owned()
    };
    let name =
        |s: &str| !s.is_empty() && s.chars().all(|c| c.is_alphanumeric() || "_.-".contains(c));
    let call_name = |s: &str| {
        s.split('.').all(|part| {
            part.chars()
                .next()
                .is_some_and(|c| c.is_alphabetic() || c == '_')
                && part.chars().all(|c| c.is_alphanumeric() || c == '_')
        })
    };
    let joining_call = |s: &str| {
        matches!(
            s.rsplit('.')
                .next()
                .unwrap_or_default()
                .to_ascii_lowercase()
                .as_str(),
            "concat" | "join" | "format" | "append"
        )
    };
    for raw in following {
        let body = raw.trim();
        if body.is_empty() {
            continue;
        }
        let leading = &raw[..whitespace(raw)];
        if raw[leading.len()..]
            .chars()
            .next()
            .is_some_and(char::is_whitespace)
        {
            return false;
        }
        let fence = raw.trim_start_matches(' ');
        if fence.starts_with('`') && fence.bytes().take_while(|b| *b == b'`').count() >= 3
            || fence.starts_with('~') && fence.bytes().take_while(|b| *b == b'~').count() >= 3
        {
            return true;
        }
        if body.contains([')', ']', '}'])
            && body
                .chars()
                .all(|c| c.is_whitespace() || ")]} ,;".contains(c))
        {
            continue;
        }
        if body.starts_with('#') || body.starts_with("//") {
            // Swift raw strings and PHP attributes are not decisive comments.
            if body.starts_with('#')
                && body
                    .trim_start_matches('#')
                    .starts_with(['\'', '"', '`', '['])
            {
                return false;
            }
            if !block && !no_deeper(leading, &key_prefix) {
                return false;
            }
            continue;
        }
        if block
            && matches!(
                body.strip_suffix(';')
                    .unwrap_or(body)
                    .to_ascii_lowercase()
                    .as_str(),
                "return" | "break" | "continue" | "pass"
            )
        {
            return true;
        }
        // A dash belongs to the indentation of a setting's key, not its value.
        let (setting, setting_prefix) = if let Some(item) = body.strip_prefix("- ") {
            (
                item.trim_start_matches([' ', '\t']),
                format!("{leading}  {}", &item[..whitespace(item)]),
            )
        } else {
            (body, leading.to_owned())
        };
        let mut setting = setting;
        for introducer in ["export ", "set ", "const ", "let ", "var "] {
            if let Some(rest) = setting.strip_prefix(introducer) {
                setting = rest.trim_start_matches([' ', '\t']);
                break;
            }
        }
        let key_end = if setting.starts_with(['\'', '"', '`']) {
            quoted_end(setting).filter(|&end| name(&setting[1..end - 1]))
        } else {
            let end = setting
                .find(|c: char| !c.is_alphanumeric() && !"_.-".contains(c))
                .unwrap_or(setting.len());
            (end > 0).then_some(end)
        };
        if let Some(end) = key_end {
            let sign = setting[end..].trim_start_matches([' ', '\t']);
            if let Some(value) = sign.strip_prefix('=') {
                return (block || no_deeper(&setting_prefix, &key_prefix))
                    && !value.trim().is_empty()
                    && !value.trim_start().starts_with(['=', '>']);
            }
            if let Some(value) = sign.strip_prefix(':') {
                if value.starts_with(':') {
                    return false;
                }
                if let Some(value) = value.strip_prefix('=')
                    && (value.trim().is_empty() || value.trim_start().starts_with(['=', '>']))
                {
                    return false;
                }
                return block || no_deeper(&setting_prefix, &key_prefix);
            }
        }
        // In a YAML list item, child prose/calls can be a folded scalar.
        // Only a new setting may use the extra columns occupied by the dash.
        if !block && !no_deeper(leading, prefix) {
            return false;
        }
        if let Some(open) = body.find('(') {
            let callee = &body[..open];
            if call_name(callee.trim_end()) && joining_call(callee.trim_end()) {
                return false;
            }
            if call_name(callee) {
                return true;
            }
        }
        let mut prose = body;
        if let Some(item) = prose
            .strip_prefix("- ")
            .or_else(|| prose.strip_prefix("* "))
            .or_else(|| prose.strip_prefix("+ "))
        {
            prose = item.trim_start_matches([' ', '\t']);
        } else {
            let digits = prose.bytes().take_while(u8::is_ascii_digit).count();
            if digits > 0
                && let Some(item) = prose[digits..]
                    .strip_prefix(". ")
                    .or_else(|| prose[digits..].strip_prefix(") "))
            {
                prose = item.trim_start_matches([' ', '\t']);
            }
        }
        if !prose.chars().next().is_some_and(char::is_alphabetic) {
            return false;
        }
        let first_end = prose
            .find(|c: char| !c.is_alphanumeric() && c != '_')
            .unwrap_or(prose.len());
        let first = &prose[..first_end];
        let rest = &prose[first_end..];
        // Do not reinterpret spaced member/index or joining-call syntax as prose.
        if rest.trim_start().starts_with(['.', '['])
            || rest
                .chars()
                .next()
                .is_some_and(|c| !c.is_whitespace() && !",;:!?".contains(c))
            || (joining_call(first) && rest.trim_start().starts_with(['(', '!', '\'', '"', '`']))
        {
            return false;
        }
        if matches!(
            first.to_ascii_lowercase().as_str(),
            "or" | "and" | "not" | "in" | "is" | "if" | "else" | "unless" | "concat"
        ) || prose[first_end..].starts_with(['.', '[', '\'', '"', '`'])
        {
            return false;
        }
        // Comments/tagged templates must not manufacture extra prose words.
        if prose.contains("/*")
            || prose.contains("*/")
            || prose.contains(" //")
            || prose.contains(" #")
            || prose.contains('`')
        {
            return false;
        }
        let mut quote = None;
        let mut escape = false;
        let mut previous = None;
        for c in prose.chars() {
            if escape {
                escape = false;
            } else if let Some(q) = quote {
                if c == '\\' {
                    escape = true;
                } else if c == q {
                    quote = None;
                }
            } else if matches!(c, '\'' | '"') {
                // Includes Rust raw prefixes (#) as well as ordinary prefixes.
                if previous.is_some_and(|p: char| p.is_alphanumeric() || "_@$#".contains(p)) {
                    return false;
                }
                quote = Some(c);
            }
            previous = Some(c);
        }
        return quote.is_none()
            && prose
                .split_whitespace()
                .filter(|word| word.chars().any(char::is_alphabetic))
                .count()
                >= 2;
    }
    true
}

// One authority for both retained replies and streaming candidate decisions.
// An unfinished line can only be held back; only a complete line may be masked.
fn mask_line(line: &str, complete: bool, next: &[&str]) -> anyhow::Result<bool> {
    use crate::context::check_text;
    if check_text(line).is_ok() {
        return Ok(false);
    }
    let lower = line.to_ascii_lowercase();
    let mut spans = Vec::new();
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
                spans.push((i, i + key.len()));
                operators.push(line.len() - tail.len());
            }
        }
    }
    anyhow::ensure!(!spans.is_empty(), "credential_refused");
    spans.sort_unstable();
    spans.dedup();
    let mut neutral = String::new();
    let mut end = 0;
    for (a, b) in spans {
        if a >= end {
            neutral.push_str(&line[end..a]);
            neutral.push_str("omni_removed");
            end = b;
        }
    }
    neutral.push_str(&line[end..]);
    check_text(&neutral).map_err(|_| anyhow::anyhow!("credential_refused"))?;
    if !complete {
        return Ok(true);
    }
    let line = line.trim_end();
    anyhow::ensure!(!line.contains("<<"), "credential_refused");
    let mut comments = line;
    while let Some((_, rest)) = comments.split_once("/*") {
        let Some((body, tail)) = rest.split_once("*/") else {
            anyhow::bail!("credential_refused")
        };
        anyhow::ensure!(!body.contains("/*"), "credential_refused");
        comments = tail;
    }
    let block = line.ends_with('{') && line[..line.len() - 1].trim_end().ends_with(')');
    anyhow::ensure!(
        block
            || !line.ends_with([
                '\\', '+', '-', '*', '/', '%', '=', '|', '&', '^', '~', '?', ':', '.', '<', '>',
                '(', '[', '{'
            ]),
        "credential_refused"
    );
    if line
        .chars()
        .next_back()
        .is_some_and(|c| c.is_alphanumeric() || c == '_')
    {
        let word = line
            .rsplit(|c: char| !c.is_alphanumeric() && c != '_')
            .next()
            .unwrap_or_default();
        anyhow::ensure!(!unfinished_word(word), "credential_refused");
    }
    for op in operators {
        let value = line.get(op + 1..).unwrap_or_default().trim();
        anyhow::ensure!(
            value
                .chars()
                .any(|c| !c.is_whitespace() && !"\"'`([{".contains(c)),
            "credential_refused"
        );
        anyhow::ensure!(
            !value.contains("/*")
                && !value.char_indices().any(|(i, c)| c.is_whitespace()
                    && (value[i + c.len_utf8()..].starts_with("//")
                        || value[i + c.len_utf8()..].starts_with('#'))),
            "credential_refused"
        );
        if let Some(value) = value.strip_suffix(',') {
            anyhow::ensure!(complete_literal(value.trim()), "credential_refused");
        }
    }
    anyhow::ensure!(stands_alone(line, next, block), "credential_refused");
    let mut quote = None;
    let mut escape = false;
    for c in line.chars() {
        if escape {
            escape = false;
            continue;
        }
        if c == '\\' {
            escape = true;
            continue;
        }
        if let Some(q) = quote {
            if c == q {
                quote = None;
            }
        } else if matches!(c, '\'' | '"' | '`') {
            quote = Some(c);
        }
    }
    anyhow::ensure!(
        quote.is_none()
            && line.matches("\"\"\"").count().is_multiple_of(2)
            && line.matches("\'\'\'").count().is_multiple_of(2),
        "credential_refused"
    );
    Ok(true)
}

pub(crate) fn screen_reply(text: &str) -> anyhow::Result<(String, usize)> {
    use crate::context::check_text;
    if check_text(text).is_ok() {
        return Ok((text.to_owned(), 0));
    }
    let source: Vec<_> = text.split('\n').collect();
    let mut masked = 0;
    let mut lines = Vec::new();
    for (i, line) in source.iter().copied().enumerate() {
        if mask_line(line, true, &source[i + 1..])? {
            masked += 1;
            lines.push("[Omni: line hidden, possible credential]".to_owned());
        } else {
            lines.push(line.to_owned());
        }
    }
    let result = lines.join("\n");
    check_text(&result).map_err(|_| anyhow::anyhow!("credential_refused"))?;
    Ok((result, masked))
}
