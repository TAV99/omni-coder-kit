//! Streamable HTTP with a bounded JSON or SSE response per request.
use super::*;
use std::process::Command;
use url::Url;

pub(super) fn endpoint(raw: &str) -> Result<Url> {
    let u = Url::parse(raw)?;
    ensure!(
        u.scheme() == "https"
            && u.username().is_empty()
            && u.password().is_none()
            && u.fragment().is_none()
            && u.host_str().is_some()
            && u.query().is_none(),
        "Unsafe HTTPS endpoint"
    );
    Ok(u)
}
fn line(config: &mut String, key: &str, value: &str) -> Result<()> {
    ensure!(
        !value.chars().any(char::is_control),
        "Invalid HTTP configuration"
    );
    config.push_str(&format!(
        "{key} = \"{}\"\n",
        value.replace('\\', "\\\\").replace('"', "\\\"")
    ));
    Ok(())
}
pub(super) fn request(
    url: &Url,
    headers: &[String],
    body: Option<&str>,
    cancel: &AtomicBool,
    timeout: Duration,
) -> Result<(String, String)> {
    request_checked(url, headers, body, cancel, timeout, &|| Ok(()))
}
fn request_checked(
    url: &Url,
    headers: &[String],
    body: Option<&str>,
    cancel: &AtomicBool,
    timeout: Duration,
    check: &dyn Fn() -> Result<()>,
) -> Result<(String, String)> {
    ensure!(!timeout.is_zero(), "MCP timed out");
    let mut cmd = Command::new("/usr/bin/curl");
    cmd.env_clear().current_dir("/").args([
        "-q",
        "--globoff",
        "--proto",
        "=https",
        "--silent",
        "--fail",
        "--include",
        "--max-filesize",
        "2097152",
        "--connect-timeout",
        "6",
        "--config",
        "-",
    ]);
    let mut cfg = String::new();
    line(&mut cfg, "url", url.as_str())?;
    for header in headers {
        line(&mut cfg, "header", header)?;
    }
    if let Some(text) = body {
        ensure!(!text.starts_with('@'), "Unsafe request");
        line(&mut cfg, "data-binary", text)?;
    }
    check()?;
    let (status, out, _) = crate::provider::capture_process(cmd, &cfg, cancel, timeout)?;
    ensure!(status.success(), "HTTPS request failed");
    let text = String::from_utf8(out)
        .ok()
        .context("Invalid HTTPS response")?;
    let (head, body) = text.split_once("\r\n\r\n").context("Missing headers")?;
    ensure!(
        matches!(
            head.split_ascii_whitespace().nth(1),
            Some("200" | "201" | "202" | "204")
        ),
        "HTTPS request refused"
    );
    Ok((head.to_owned(), body.to_owned()))
}
fn header<'a>(head: &'a str, name: &str) -> Option<&'a str> {
    head.lines()
        .filter_map(|l| l.split_once(':'))
        .find(|(k, _)| k.eq_ignore_ascii_case(name))
        .map(|(_, v)| v.trim())
}
fn decode(head: &str, body: &str, id: &Value) -> Result<Value> {
    let mime = header(head, "content-type")
        .unwrap_or_default()
        .split(';')
        .next()
        .unwrap_or_default()
        .trim();
    if mime.eq_ignore_ascii_case("application/json") {
        return crate::strict_json::parse(body.as_bytes())
            .map_err(|_| anyhow::anyhow!("Invalid MCP JSON"));
    }
    ensure!(
        mime.eq_ignore_ascii_case("text/event-stream"),
        "Invalid response type"
    );
    for event in body.replace("\r\n", "\n").split("\n\n") {
        let data = event
            .lines()
            .filter_map(|line| line.strip_prefix("data:"))
            .collect::<Vec<_>>()
            .join("\n");
        if data.is_empty() {
            continue;
        }
        let msg = crate::strict_json::parse(data.as_bytes())
            .map_err(|_| anyhow::anyhow!("Invalid MCP event"))?;
        if msg.get("id") == Some(id) {
            return Ok(msg);
        }
    }
    bail!("Missing MCP response")
}

pub(super) struct Http<'a> {
    url: Url,
    headers: Vec<String>,
    pub(super) version: Option<String>,
    cancel: &'a AtomicBool,
    deadline: Instant,
}
impl<'a> Http<'a> {
    pub(super) fn new(
        s: &Server,
        cancel: &'a AtomicBool,
        deadline: Instant,
        sensitive: &mut Vec<String>,
    ) -> Result<Self> {
        let url = endpoint(s.url.as_deref().context("No MCP URL")?)?;
        let mut headers = vec![
            "Content-Type: application/json".into(),
            "Accept: application/json, text/event-stream".into(),
        ];
        let auth = s
            .headers
            .iter()
            .find(|k| k.eq_ignore_ascii_case("authorization"));
        for key in s
            .headers
            .iter()
            .map(String::as_str)
            .chain(auth.is_none().then_some("Authorization"))
        {
            let bearer = key.eq_ignore_ascii_case("authorization");
            let Some(value) = secret(s, key)? else {
                ensure!(bearer && auth.is_none(), "Missing MCP credential");
                continue;
            };
            headers.push(format!(
                "{}: {}{}",
                key,
                if bearer { "Bearer " } else { "" },
                value
            ));
            sensitive.push(value);
        }
        Ok(Self {
            url,
            headers,
            version: None,
            cancel,
            deadline,
        })
    }
    pub(super) fn exchange(
        &mut self,
        msg: &Value,
        check: &dyn Fn() -> Result<()>,
    ) -> Result<Value> {
        let mut headers = self.headers.clone();
        if let Some(v) = &self.version {
            headers.push(format!("MCP-Protocol-Version: {v}"));
        }
        let (head, body) = request_checked(
            &self.url,
            &headers,
            Some(&msg.to_string()),
            self.cancel,
            self.deadline.saturating_duration_since(Instant::now()),
            check,
        )?;
        if self.version.is_none()
            && let Some(token) = header(&head, "mcp-session-id")
        {
            ensure!(
                !token.is_empty()
                    && token.len() <= 1024
                    && token.bytes().all(|b| b.is_ascii_graphic()),
                "Invalid MCP session"
            );
            self.headers.push(format!("Mcp-Session-Id: {token}"));
        }
        if msg.get("id").is_none() {
            return Ok(Value::Null);
        }
        decode(&head, &body, &msg["id"])
    }
}

#[test]
fn sse_selects_response_and_rejects_config_injection() {
    let event = "data: {\"method\":\"notifications/message\"}\r\n\r\ndata: {\"id\":2,\"result\":{}}\r\n\r\n";
    assert_eq!(
        decode(
            "Content-Type: text/event-stream; charset=utf-8",
            event,
            &json!(2)
        )
        .unwrap()["id"],
        2
    );
    assert!(decode("Content-Type: text/event-stream", event, &json!(4)).is_err());
    assert!(line(&mut String::new(), "header", "X: a\noutput = file").is_err());
    for raw in [
        "http://example.org",
        "https://key@example.org",
        "https://example.org/?token=x",
    ] {
        assert!(endpoint(raw).is_err());
    }
}
