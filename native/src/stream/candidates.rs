//! Open credential shapes, not permanent keyword pins. No provider text in Debug.
#[derive(Clone, Copy)]
enum Shape {
    KeyQuotes(bool),
    KeyBlanks(bool),
    ValueBlanks(bool),
    Quoted(char),
    AssignmentToken,
    AssignmentTail,
    PasswordLineBlanks,
    PasswordLineValue,
    PasswordLineToken,
    PasswordLineTail,
    Token,
    BearerBlanks,
    BearerToken,
    HeaderBlanks,
    HeaderToken,
    UrlSlash,
    UrlSecondSlash,
    Authority,
    Jwt(u8),
}
struct Candidate {
    start: usize,
    shape: Shape,
}
#[derive(Default)]
enum Line {
    #[default]
    Leading,
    Dash,
    AfterBullet,
    Key {
        start: usize,
        suffix: String,
    },
    Done,
}
#[derive(Default)]
pub(super) struct Candidates {
    open: Vec<Candidate>,
    tail: String,
    line: Line,
    scheme: Option<usize>,
    jwt_start: Option<usize>,
    jwt_prefix: String,
    jwt_rejected: bool,
}
const KEYS: &[&str] = &[
    "secret_key",
    "client_secret",
    "clientsecret",
    "secretkey",
    "accesstoken",
    "authtoken",
    "privatekey",
    "apikey",
    "api_key",
    "api-key",
    "access_token",
    "auth_token",
    "private_key",
];
fn word(c: char) -> bool {
    c.is_ascii_alphanumeric() || c == '_'
}
fn key_char(c: char) -> bool {
    c.is_ascii_alphanumeric() || "_.-".contains(c)
}
fn jwt_char(c: char) -> bool {
    c.is_ascii_alphanumeric() || "-_.".contains(c)
}
fn data_char(c: char) -> bool {
    c.is_ascii_alphanumeric() || "_+/=~-".contains(c)
}
fn blank(c: char) -> bool {
    matches!(c, ' ' | '\t')
}
fn line_forbidden(c: char) -> bool {
    c.is_whitespace() || "<>()[]{}&|,;".contains(c)
}
impl Candidate {
    // false closes the shape. Screen the complete candidate once before releasing
    // it, including the disqualifying character (e.g. a dotted source expression).
    fn advance(&mut self, c: char, all: &str, end: usize) -> bool {
        use Shape::*;
        self.shape = match self.shape {
            KeyQuotes(password) if matches!(c, '"' | '\'') => KeyQuotes(password),
            KeyQuotes(password)
                if if password {
                    c.is_whitespace()
                } else {
                    blank(c)
                } =>
            {
                KeyBlanks(password)
            }
            KeyBlanks(password)
                if if password {
                    c.is_whitespace()
                } else {
                    blank(c)
                } =>
            {
                KeyBlanks(password)
            }
            KeyQuotes(password) | KeyBlanks(password) if c == ':' || (!password && c == '=') => {
                ValueBlanks(password)
            }
            ValueBlanks(password)
                if if password {
                    c.is_whitespace()
                } else {
                    blank(c)
                } =>
            {
                ValueBlanks(password)
            }
            ValueBlanks(_) if matches!(c, '\'' | '"' | '`') => Quoted(c),
            ValueBlanks(false) if data_char(c) => AssignmentToken,
            Quoted(q) if c != q && c != '\n' => Quoted(q),
            AssignmentToken if data_char(c) => AssignmentToken,
            AssignmentToken | AssignmentTail if blank(c) => AssignmentTail,
            PasswordLineBlanks if c.is_whitespace() && c != '\n' => PasswordLineBlanks,
            PasswordLineBlanks if c == ':' => PasswordLineValue,
            PasswordLineValue if c.is_whitespace() && c != '\n' => PasswordLineValue,
            PasswordLineValue if c.is_ascii_alphanumeric() => PasswordLineToken,
            PasswordLineToken if !line_forbidden(c) => PasswordLineToken,
            PasswordLineToken | PasswordLineTail if c.is_whitespace() && c != '\n' => {
                PasswordLineTail
            }
            Token if c.is_ascii_alphanumeric() || "_-".contains(c) => Token,
            BearerBlanks if c.is_whitespace() => BearerBlanks,
            BearerBlanks | BearerToken if c.is_ascii_alphanumeric() || "-_.~+/=".contains(c) => {
                BearerToken
            }
            HeaderBlanks if blank(c) => HeaderBlanks,
            HeaderBlanks | HeaderToken if !c.is_whitespace() && !"\"'`,()[]{}".contains(c) => {
                HeaderToken
            }
            UrlSlash if c == '/' => UrlSecondSlash,
            UrlSecondSlash if c == '/' => Authority,
            Authority if !c.is_whitespace() && !"/?#\"'<>".contains(c) => Authority,
            Jwt(stage) if jwt_char(c) => {
                if c == '.' {
                    use base64::{Engine as _, engine::general_purpose::URL_SAFE_NO_PAD};
                    let token = &all[self.start..end - 1];
                    let part = token.rsplit('.').next().unwrap_or_default();
                    let valid = URL_SAFE_NO_PAD
                        .decode(part)
                        .ok()
                        .and_then(|b| serde_json::from_slice::<serde_json::Value>(&b).ok());
                    if stage == 0 && valid.as_ref().is_some_and(|v| v["alg"].is_string()) {
                        Jwt(1)
                    } else if stage == 1 && valid.as_ref().is_some_and(|v| v.is_object()) {
                        Jwt(2)
                    } else {
                        return false;
                    }
                } else {
                    Jwt(stage)
                }
            }
            _ => return false,
        };
        true
    }
}
impl Candidates {
    fn add(&mut self, start: usize, shape: Shape) {
        // Prefixes can overlap arbitrarily inside the same open token. They
        // share its delimiter and one closure screen covers every prefix;
        // retain the earliest rather than growing a list per occurrence.
        if matches!(shape, Shape::Token)
            && self.open.iter().any(|c| matches!(c.shape, Shape::Token))
        {
            return;
        }
        self.open.push(Candidate { start, shape });
    }
    pub(super) fn hold(&self) -> Option<usize> {
        let line = match self.line {
            Line::Key { start, .. } => Some(start),
            _ => None,
        };
        self.open
            .iter()
            .filter(|c| !matches!(c.shape, Shape::UrlSlash | Shape::UrlSecondSlash))
            .map(|c| c.start)
            .chain(line)
            .min()
    }
    pub(super) fn push(&mut self, all: &str, offset: usize, text: &str) -> bool {
        for (n, c) in text.char_indices() {
            let pos = offset + n;
            let end = pos + c.len_utf8();
            let mut i = 0;
            while i < self.open.len() {
                if self.open[i].advance(c, all, end) {
                    i += 1;
                } else {
                    let closed = self.open.swap_remove(i);
                    let candidate = &all[closed.start..end];
                    let line_form = matches!(
                        closed.shape,
                        Shape::PasswordLineBlanks
                            | Shape::PasswordLineValue
                            | Shape::PasswordLineToken
                            | Shape::PasswordLineTail
                    );
                    // Only the line tracker may invoke password_line at line
                    // start. Substring checks must preserve a non-line context:
                    // `the password: String` is not a properties assignment.
                    let contextual;
                    let candidate = if line_form {
                        candidate
                    } else {
                        contextual = format!("x {candidate}");
                        &contextual
                    };
                    if crate::context::check_text(candidate).is_err() {
                        return false;
                    }
                }
            }
            // A password properties key can have an arbitrarily long prefix.
            // Keep only its suffix/state while holding its initial word. Normal
            // first words release at their delimiter; no growing-prefix scans.
            let line = std::mem::take(&mut self.line);
            self.line = match line {
                Line::Leading if c == '-' => Line::Dash,
                Line::Leading if c.is_whitespace() => Line::Leading,
                Line::Leading if key_char(c) => Line::Key {
                    start: pos,
                    suffix: c.to_ascii_lowercase().to_string(),
                },
                Line::Dash if c == ' ' => Line::AfterBullet,
                Line::AfterBullet if key_char(c) => Line::Key {
                    start: pos,
                    suffix: c.to_ascii_lowercase().to_string(),
                },
                Line::Dash if key_char(c) => Line::Key {
                    start: pos - 1,
                    suffix: format!("-{}", c.to_ascii_lowercase()),
                },
                Line::Key { start, mut suffix } if key_char(c) => {
                    suffix.push(c.to_ascii_lowercase());
                    if suffix.len() > 8 {
                        suffix.remove(0);
                    }
                    Line::Key { start, suffix }
                }
                Line::Key { start, suffix } => {
                    if crate::context::check_text(&all[start..end]).is_err() {
                        return false;
                    }
                    if suffix.ends_with("password") || suffix.ends_with("passwd") {
                        if c == ':' {
                            self.add(start, Shape::PasswordLineValue);
                        } else if c.is_whitespace() && c != '\n' {
                            self.add(start, Shape::PasswordLineBlanks);
                        }
                    }
                    Line::Done
                }
                _ => Line::Done,
            };
            if c == '\n' {
                self.line = Line::Leading;
            }

            // ASCII marker recognition uses a bounded rolling suffix. The 64
            // held characters cover every marker before a candidate is opened.
            if c.is_ascii() {
                self.tail.push(c.to_ascii_lowercase());
                if self.tail.len() > 64 {
                    self.tail.remove(0);
                }
            } else {
                self.tail.clear();
            }
            for key in KEYS {
                if self.tail.ends_with(key) {
                    self.add(end - key.len(), Shape::KeyQuotes(false));
                }
            }
            if self.tail.ends_with("password") {
                self.add(end - 8, Shape::KeyQuotes(true));
            }
            for prefix in [
                "sk_live_", "rk_live_", "xoxp-", "glpat-", "gho_", "ghu_", "ghs_", "ghr_", "npm_",
            ] {
                if all[..end].ends_with(prefix) {
                    let start = end - prefix.len();
                    if start == 0 || !all[..start].ends_with(word) {
                        self.add(start, Shape::Token);
                    }
                }
            }
            if self.tail.ends_with("bearer ") {
                let start = end - 7;
                if start == 0 || !all[..start].ends_with(word) {
                    self.add(start, Shape::BearerBlanks);
                }
            }
            if self.tail.ends_with("authorization: bearer ") {
                self.add(end - 22, Shape::HeaderBlanks);
            }

            // A plain ':' never holds prose. Scheme syntax is speculative for
            // only the two following characters, then authority ends close it.
            if c == ':' {
                if let Some(start) = self.scheme {
                    self.add(start, Shape::UrlSlash);
                }
                self.scheme = None;
            } else if c.is_ascii_alphanumeric() || "+-.".contains(c) {
                if self.scheme.is_none() && c.is_ascii_alphabetic() {
                    self.scheme = Some(pos);
                }
            } else {
                self.scheme = None;
            }

            if jwt_char(c) {
                if self.jwt_start.is_none() {
                    self.jwt_start = Some(pos);
                    self.jwt_rejected = false;
                    self.jwt_prefix.clear();
                }
                if !self.jwt_rejected && self.jwt_prefix.len() < 4 {
                    self.jwt_prefix.push(c);
                    if self.jwt_prefix.len() == 4 {
                        use base64::{Engine as _, engine::general_purpose::URL_SAFE_NO_PAD};
                        if URL_SAFE_NO_PAD
                            .decode(&self.jwt_prefix)
                            .ok()
                            .is_some_and(|b| {
                                b.first()
                                    .is_some_and(|c| c.is_ascii_whitespace() || *c == b'{')
                            })
                        {
                            self.add(self.jwt_start.unwrap(), Shape::Jwt(0));
                        }
                        self.jwt_rejected = true;
                    }
                }
            } else {
                self.jwt_start = None;
            }
        }
        true
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn k3a_overlapping_prefix_candidates_have_bounded_state() {
        let input = ["gh", "o_-"].concat().repeat(1000);
        let mut state = Candidates::default();
        for (i, c) in input.char_indices() {
            assert!(state.push(&input, i, &c.to_string()));
            assert!(state.open.len() < 8);
        }
        assert!(state.push(&format!("{input} "), input.len(), " "));
        assert!(state.hold().is_none());
    }
}
