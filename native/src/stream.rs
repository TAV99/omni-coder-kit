//! Transient Lead previews. Only final validated answers enter the journal.
use serde_json::{Value, json};
use std::collections::HashSet;
#[derive(Default)]
pub(crate) struct Preview {
    generation: u64,
    revision: u64,
    state: &'static str,
    text: String,
    pending: Vec<u8>,
    raw: String,
    seen: HashSet<String>,
}
impl Preview {
    pub fn begin(&mut self, provider: &str) -> u64 {
        self.generation += 1;
        self.revision += 1;
        self.text.clear();
        self.pending.clear();
        self.raw.clear();
        self.seen.clear();
        self.state = if provider == "claude" {
            "waiting"
        } else {
            "unavailable"
        };
        self.generation
    }
    pub fn push(&mut self, generation: u64, bytes: &[u8]) {
        if generation != self.generation || !matches!(self.state, "waiting" | "live") {
            return;
        }
        self.pending.extend_from_slice(bytes);
        if self.pending.len() > 256 * 1024 {
            self.unavailable();
            return;
        }
        while let Some(end) = self.pending.iter().position(|c| *c == b'\n') {
            let line = self.pending.drain(..=end).collect::<Vec<_>>();
            let Ok(v) = serde_json::from_slice::<Value>(&line) else {
                self.unavailable();
                return;
            };
            if v["type"] != "stream_event" {
                continue;
            }
            let event = &v["event"];
            if event["type"] != "content_block_delta" || event["delta"]["type"] != "text_delta" {
                continue;
            }
            if !self.seen.insert(v.to_string()) {
                self.unavailable();
                return;
            }
            let Some(delta) = event["delta"]["text"].as_str() else {
                self.unavailable();
                return;
            };
            self.raw.push_str(delta);
            if self.raw.len() > 128 * 1024
                || crate::context::check_text(&self.raw).is_err()
                || self.raw.contains('\0')
            {
                self.unavailable();
                return;
            }
            // Hold a suffix longer than the credential markers, including a marker
            // divided across deltas. Decode whole lines so UTF-8 cannot be torn.
            let end = self
                .raw
                .char_indices()
                .rev()
                .nth(64)
                .map(|(i, _)| i)
                .unwrap_or(0)
                .min(16384);
            let mut end = end;
            while !self.raw.is_char_boundary(end) {
                end -= 1;
            }
            let visible = &self.raw[..end];
            if !visible.is_empty() && visible != self.text {
                self.text = visible.into();
                self.state = "live";
                self.revision += 1;
            }
        }
    }
    fn unavailable(&mut self) {
        self.text.clear();
        self.pending.clear();
        self.raw.clear();
        self.seen.clear();
        self.state = "unavailable";
        self.revision += 1;
    }
    pub fn finish(&mut self, success: bool, text: Option<&str>) {
        self.unavailable();
        self.state = if success { "final" } else { "discarded" };
        if let Some(text) = text.filter(|_| success) {
            let mut end = text.len().min(16384);
            while !text.is_char_boundary(end) {
                end -= 1;
            }
            self.text = text[..end].into();
        }
    }
    pub fn view(&self) -> Value {
        json!({"generation":self.generation,"revision":self.revision,"state":if self.state.is_empty(){"waiting"}else{self.state},"text":self.text})
    }
}
#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn p10_stream_secret_suffix_and_utf8() {
        let mut p = Preview::default();
        let g = p.begin("claude");
        let frame = |text: &str| {
            json!({"type":"stream_event","event":{"type":"content_block_delta","delta":{"type":"text_delta","text":text}}}).to_string()+"\n"
        };
        let input = frame(&"Tiếng Việt ".repeat(40));
        for byte in input.as_bytes() {
            p.push(g, &[*byte]);
        }
        assert_eq!(p.view()["state"], "live");
        p.push(g, frame("pass").as_bytes());
        p.push(g, frame("word=private").as_bytes());
        assert_eq!(p.view()["state"], "unavailable");
        assert_eq!(p.view()["text"], "");
        p.finish(false, None);
        assert_eq!(p.view()["state"], "discarded");
    }
    #[test]
    fn p10_stream_frames() {
        let mut stream = Preview::default();
        let generation = stream.begin("claude");
        let event = format!(
            "{{\"type\":\"stream_event\",\"event\":{{\"type\":\"content_block_delta\",\"delta\":{{\"type\":\"text_delta\",\"text\":{:?}}}}}}}\n",
            "Xin chào ".repeat(20)
        );
        let bytes = event.as_bytes();
        stream.push(generation, &bytes[..42]);
        stream.push(generation, &bytes[42..]);
        assert_eq!(stream.view()["state"], "live");
        assert!(
            stream.view()["text"]
                .as_str()
                .unwrap()
                .starts_with("Xin chào")
        );
        stream.push(generation, event.as_bytes());
        assert_eq!(stream.view()["state"], "unavailable");
        let new = stream.begin("codex");
        stream.push(generation, event.as_bytes());
        assert_eq!(stream.view()["generation"], new);
        assert_eq!(stream.view()["state"], "unavailable");
        stream.finish(false, None);
        assert_eq!(stream.view()["state"], "discarded");
    }
}

mod candidates;
mod discovery;
pub(crate) use discovery::{DiscoveryPreview, envelope, partial_reply, screen_reply};
#[cfg(test)]
#[path = "stream/discovery_tests.rs"]
mod discovery_tests;

#[cfg(test)]
#[path = "stream/masking_review_tests.rs"]
mod masking_review_tests;

#[cfg(test)]
#[path = "stream/masking_block_tests.rs"]
mod masking_block_tests;
