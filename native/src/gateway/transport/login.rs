//! Public clients use a fresh loopback redirect and S256 PKCE per sign-in.
//! Do not follow redirects or allow a resource to pick a different token host.
use super::remote::{endpoint, request};
use super::*;
use base64::{Engine as _, engine::general_purpose::URL_SAFE_NO_PAD};
use sha2::{Digest, Sha256};
use std::{
    io::{Read, Write},
    net::TcpListener,
    process::Command,
};
use url::Url;

fn token() -> Result<String> {
    let mut bytes = [0; 32];
    std::fs::File::open("/dev/urandom")?.read_exact(&mut bytes)?;
    Ok(URL_SAFE_NO_PAD.encode(bytes))
}
fn fetch(url: &Url, kind: &str, data: Option<&str>) -> Result<Value> {
    let headers = vec![
        "Accept: application/json".to_owned(),
        format!("Content-Type: {kind}"),
    ];
    let (_, body) = request(
        url,
        &headers,
        data,
        &AtomicBool::new(false),
        Duration::from_secs(12),
    )?;
    ensure!(body.len() <= 64 * 1024, "OAuth response too large");
    crate::strict_json::parse(body.as_bytes())
        .map_err(|_| anyhow::anyhow!("Invalid OAuth response"))
}
#[derive(Debug)]
struct OAuthDenied;
impl std::fmt::Display for OAuthDenied {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str("OAuth denied")
    }
}
impl std::error::Error for OAuthDenied {}

fn callback(request: &str, state: &str) -> Result<String> {
    let path = request
        .strip_prefix("GET /callback?")
        .and_then(|s| s.split_once(" HTTP/"))
        .context("Invalid OAuth callback")?
        .0;
    let mut code = None;
    let mut checked = false;
    let mut denied = false;
    for (key, value) in url::form_urlencoded::parse(path.as_bytes()) {
        match key.as_ref() {
            "code" => {
                ensure!(code.is_none() && !value.is_empty(), "Invalid OAuth code");
                code = Some(value.into_owned());
            }
            "state" => {
                ensure!(!checked && value == state, "OAuth state mismatch");
                checked = true;
            }
            "error" => {
                ensure!(!denied, "Invalid OAuth error");
                denied = true;
            }
            _ => (),
        }
    }
    ensure!(checked, "Missing OAuth state");
    if denied {
        return Err(OAuthDenied.into());
    }
    code.context("Missing OAuth code")
}

fn connection(stream: &mut std::net::TcpStream, state: &str, end: Instant) -> Result<String> {
    stream.set_nonblocking(false)?;
    let remaining = || -> Result<Duration> {
        let left = end.saturating_duration_since(Instant::now());
        ensure!(!left.is_zero(), "OAuth connection timeout");
        Ok(left)
    };
    let mut buf = [0; 8192];
    let mut size = 0;
    while !buf[..size].contains(&b'\n') {
        ensure!(size < buf.len(), "Invalid OAuth callback");
        stream.set_read_timeout(Some(remaining()?))?;
        let n = stream.read(&mut buf[size..])?;
        ensure!(n > 0, "Invalid OAuth callback");
        size += n;
    }
    let code = callback(std::str::from_utf8(&buf[..size])?, state)?;
    let mut reply = b"HTTP/1.1 200 OK\r\nConnection: close\r\nContent-Type: text/plain\r\nCache-Control: no-store\r\n\r\nReturn to Omni to check sign-in.".as_slice();
    while !reply.is_empty() {
        stream.set_write_timeout(Some(remaining()?))?;
        let n = stream.write(reply)?;
        ensure!(n > 0, "OAuth response closed");
        reply = &reply[n..];
    }
    Ok(code)
}

fn wait(listener: TcpListener, state: &str) -> Result<String> {
    listener.set_nonblocking(true)?;
    let end = Instant::now() + Duration::from_secs(90);
    while Instant::now() < end {
        match listener.accept() {
            Ok((mut stream, _)) => {
                let connection_end = end.min(Instant::now() + Duration::from_secs(2));
                match connection(&mut stream, state, connection_end) {
                    Ok(code) => return Ok(code),
                    Err(e) if e.is::<OAuthDenied>() => return Err(e),
                    Err(_) => (), // Empty, malformed, unrelated and slow clients spend only their own connection.
                }
            }
            Err(e) if e.kind() == std::io::ErrorKind::WouldBlock => std::thread::sleep(
                Duration::from_millis(20).min(end.saturating_duration_since(Instant::now())),
            ),
            Err(e) => return Err(e.into()),
        }
    }
    bail!("OAuth timeout")
}

pub(crate) fn authorize(server: &Server) -> Result<()> {
    let resource = endpoint(server.url.as_deref().context("OAuth requires HTTPS")?)?;
    let get = |path: &str| fetch(&resource.join(path)?, "application/json", None);
    let protected = get(&format!(
        "/.well-known/oauth-protected-resource{}",
        resource.path()
    ))
    .or_else(|_| get("/.well-known/oauth-protected-resource"))?;
    let target = endpoint(
        protected["resource"]
            .as_str()
            .context("Missing OAuth resource")?,
    )?;
    ensure!(target == resource, "Unexpected OAuth resource");
    let issuer = endpoint(
        protected["authorization_servers"][0]
            .as_str()
            .context("Missing authorization server")?,
    )?;
    let metadata = fetch(
        &issuer.join(&format!(
            "/.well-known/oauth-authorization-server{}",
            issuer.path().trim_end_matches('/')
        ))?,
        "application/json",
        None,
    )?;
    let field = |name: &str| -> Result<Url> {
        let u = endpoint(metadata[name].as_str().context("Missing OAuth metadata")?)?;
        ensure!(u.origin() == issuer.origin(), "Unexpected OAuth origin");
        Ok(u)
    };
    ensure!(
        field("issuer")? == issuer
            && metadata["code_challenge_methods_supported"]
                .as_array()
                .is_some_and(|a| a.iter().any(|v| v == "S256")),
        "Unsupported OAuth server"
    );
    let mut auth = field("authorization_endpoint")?;
    let token_endpoint = field("token_endpoint")?;
    let registration = field("registration_endpoint")?;
    let listener = TcpListener::bind(("127.0.0.1", 0))?;
    let redirect = format!("http://{}/callback", listener.local_addr()?);
    let client=fetch(&registration,"application/json",Some(&json!({"client_name":"Omni Native","redirect_uris":[redirect],"grant_types":["authorization_code"],"response_types":["code"],"token_endpoint_auth_method":"none"}).to_string()))?;
    let id = client["client_id"]
        .as_str()
        .context("OAuth client registration failed")?;
    let state = token()?;
    let verifier = token()?;
    let challenge = URL_SAFE_NO_PAD.encode(Sha256::digest(verifier.as_bytes()));
    auth.query_pairs_mut().extend_pairs([
        ("client_id", id),
        ("redirect_uri", &redirect),
        ("response_type", "code"),
        ("state", &state),
        ("resource", resource.as_str()),
        ("code_challenge_method", "S256"),
        ("code_challenge", &challenge),
    ]);
    let mut open = Command::new("/usr/bin/open");
    open.env_clear().current_dir("/").arg(auth.as_str());
    ensure!(
        crate::provider::capture_process(
            open,
            "",
            &AtomicBool::new(false),
            Duration::from_secs(5)
        )?
        .0
        .success(),
        "Could not open browser"
    );
    let code = wait(listener, &state)?;
    let form = url::form_urlencoded::Serializer::new(String::new())
        .extend_pairs([
            ("grant_type", "authorization_code"),
            ("client_id", id),
            ("redirect_uri", &redirect),
            ("resource", resource.as_str()),
            ("code", &code),
            ("code_verifier", &verifier),
        ])
        .finish();
    let response = fetch(
        &token_endpoint,
        "application/x-www-form-urlencoded",
        Some(&form),
    )?;
    ensure!(
        response["token_type"]
            .as_str()
            .is_some_and(|t| t.eq_ignore_ascii_case("bearer")),
        "Expected OAuth bearer token"
    );
    let key = server
        .headers
        .iter()
        .find(|k| k.eq_ignore_ascii_case("authorization"))
        .map_or("Authorization", String::as_str);
    set_secret(
        server,
        key,
        response["access_token"]
            .as_str()
            .context("Missing OAuth token")?,
    )
}

#[test]
fn callback_binds_unique_state_and_code() {
    for bad in [
        "code=x",
        "code=x&state=other",
        "state=ok&code=a&code=b",
        "state=ok&error=denied",
        "state=ok&state=ok&code=x",
    ] {
        assert!(callback(&format!("GET /callback?{bad} HTTP/1.1"), "ok").is_err());
    }
    assert_eq!(
        callback("GET /callback?state=ok&code=ab%2Bc HTTP/1.1", "ok").unwrap(),
        "ab+c"
    );
}

#[cfg(test)]
mod sec1_tests {
    use super::*;
    use std::net::{Shutdown, TcpStream};

    // The receiver bounds the test even though the current production wait has a 90s cap.
    // A final, valid callback releases a corrected waiter; no browser/token endpoint is used.
    fn sequence(first: Option<&str>, fragmented: bool) -> Result<String> {
        let listener = TcpListener::bind(("127.0.0.1", 0)).unwrap();
        let addr = listener.local_addr().unwrap();
        let (tx, rx) = std::sync::mpsc::channel();
        let worker = std::thread::spawn(move || {
            let _ = tx.send(wait(listener, "sec1-state"));
        });
        struct Waiter(Option<std::thread::JoinHandle<()>>);
        impl Drop for Waiter {
            fn drop(&mut self) {
                if let Some(worker) = self.0.take() {
                    let _ = worker.join();
                }
            }
        }
        // The existing production deadline bounds joining even on assertion unwinding.
        let mut worker = Waiter(Some(worker));
        let send = |text: &str| {
            if let Ok(mut socket) = TcpStream::connect_timeout(&addr, Duration::from_secs(1)) {
                socket
                    .set_write_timeout(Some(Duration::from_secs(1)))
                    .unwrap();
                let _ = socket.write_all(text.as_bytes());
                let _ = socket.shutdown(Shutdown::Write);
            }
        };
        if let Some(first) = first {
            if first == "silent" {
                let socket = TcpStream::connect_timeout(&addr, Duration::from_secs(1)).unwrap();
                std::thread::sleep(Duration::from_millis(2300));
                drop(socket);
            } else {
                send(first);
            }
            std::thread::sleep(Duration::from_millis(150));
        }
        let good = "GET /callback?state=sec1-state&code=fixture-code HTTP/1.1\r\n\r\n";
        if fragmented {
            if let Ok(mut socket) = TcpStream::connect_timeout(&addr, Duration::from_secs(1)) {
                socket
                    .set_write_timeout(Some(Duration::from_secs(1)))
                    .unwrap();
                let _ = socket.write_all(b"GET /callback?");
                std::thread::sleep(Duration::from_millis(250));
                let _ = socket.write_all(b"state=sec1-state&code=fixture-code HTTP/1.1\r\n\r\n");
            }
        } else {
            send(good);
        }
        let out = rx
            .recv_timeout(Duration::from_secs(4))
            .expect("OAuth fixture exceeded 4 seconds");
        worker.0.take().unwrap().join().unwrap();
        out
    }
    pub(super) fn sequence_for_silent() -> Result<String> {
        sequence(Some("silent"), false)
    }
    #[test]
    fn sec1_correct_oauth_callback_control() {
        assert_eq!(sequence(None, false).unwrap(), "fixture-code");
    }
    #[test]
    fn sec1_oauth_empty_connection_then_correct_callback() {
        assert_eq!(sequence(Some(""), false).unwrap(), "fixture-code");
    }
    #[test]
    fn sec1_oauth_wrong_state_then_correct_callback() {
        assert_eq!(
            sequence(
                Some("GET /callback?state=wrong&code=x HTTP/1.1\r\n\r\n"),
                false
            )
            .unwrap(),
            "fixture-code"
        );
    }
    #[test]
    fn sec1_oauth_fragmented_correct_callback() {
        assert_eq!(sequence(None, true).unwrap(), "fixture-code");
    }
    #[test]
    fn sec1_oauth_matching_denial_control() {
        assert!(
            sequence(
                Some("GET /callback?state=sec1-state&error=denied HTTP/1.1\r\n\r\n"),
                false
            )
            .unwrap_err()
            .to_string()
            .contains("OAuth denied")
        );
    }
}

#[test]
fn sec1_oauth_silent_connection_then_correct_callback() {
    // Bounded by the existing 2-second per-connection read timeout.
    assert_eq!(sec1_tests::sequence_for_silent().unwrap(), "fixture-code");
}

#[test]
fn sec1_oauth_error_requires_matching_state_in_any_order() {
    for query in ["error=denied", "error=denied&state=wrong"] {
        let error = callback(&format!("GET /callback?{query} HTTP/1.1"), "ok").unwrap_err();
        assert!(!error.is::<OAuthDenied>());
    }
    let error = callback("GET /callback?error=denied&state=ok HTTP/1.1", "ok").unwrap_err();
    assert!(error.is::<OAuthDenied>());
}

#[test]
fn sec1_oauth_slow_drip_has_one_connection_deadline() {
    let listener = TcpListener::bind(("127.0.0.1", 0)).unwrap();
    let addr = listener.local_addr().unwrap();
    let sender = std::thread::spawn(move || {
        let mut socket =
            std::net::TcpStream::connect_timeout(&addr, Duration::from_secs(1)).unwrap();
        socket
            .set_write_timeout(Some(Duration::from_secs(1)))
            .unwrap();
        for _ in 0..12 {
            if socket.write_all(b"x").is_err() {
                break;
            }
            std::thread::sleep(Duration::from_millis(250));
        }
    });
    listener.set_nonblocking(true).unwrap();
    let accept_end = Instant::now() + Duration::from_secs(2);
    let mut stream = loop {
        match listener.accept() {
            Ok((stream, _)) => break stream,
            Err(e) if e.kind() == std::io::ErrorKind::WouldBlock => {
                assert!(
                    Instant::now() < accept_end,
                    "slow-drip sender did not connect"
                );
                std::thread::sleep(Duration::from_millis(5));
            }
            Err(error) => panic!("{error}"),
        }
    };
    let start = Instant::now();
    let outcome = connection(&mut stream, "ok", start + Duration::from_secs(2));
    let elapsed = start.elapsed();
    drop(stream);
    sender.join().unwrap();
    assert!(outcome.is_err());
    assert!(
        elapsed < Duration::from_millis(2800),
        "slow drip extended the deadline: {elapsed:?}"
    );
}
