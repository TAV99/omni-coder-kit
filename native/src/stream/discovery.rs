//! Private, bounded discovery state. Deliberately has no Debug implementation.
use serde_json::{Value, json};
use std::collections::HashMap;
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
        self.visible = end.min(VISIBLE);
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
                    if self.is_key {
                        self.key_ready = true;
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
    pending: Vec<u8>,
    raw: Field,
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
            chat: kind == "chat",
            ..Self::default()
        };
        generation
    }
    pub(crate) fn cancel(&mut self) {
        let generation = self.generation;
        let revision = self.revision + 1;
        *self = Self {
            generation,
            revision,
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
            if self.pending.len() + part.len() > 256 * 1024 {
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
        if !self.raw.append(text) {
            self.unavailable();
            return;
        }
        match self.decoder.push(text) {
            Ok(decoded) => {
                if !self.reply.append(&decoded) {
                    self.unavailable();
                }
            }
            Err(()) => self.unavailable(),
        }
    }
    fn thought(&mut self, text: &str) {
        if !self.thinking.append(text) {
            self.thinking.hide();
        }
    }
    fn frame(&mut self, v: &Value) {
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
                    || (v["type"] == "item.completed" && v["item"]["type"] == "reasoning")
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
                        self.raw = Field::default();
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
                        if old.len() + delta.len() > LIMIT {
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
                        self.raw = Field::default();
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
            if !self.raw.finish() || !self.reply.finish() {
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
        self.revision += 1;
    }
    pub(crate) fn view(&self) -> Value {
        json!({"generation":self.generation,"revision":self.revision,"state":if self.state.is_empty(){"none"}else{self.state},"text":self.reply.text(),"thinking":self.thinking.text()})
    }
}
