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
fn callback(request: &str, state: &str) -> Result<String> {
    let path = request
        .strip_prefix("GET /callback?")
        .and_then(|s| s.split_once(" HTTP/"))
        .context("Invalid OAuth callback")?
        .0;
    let mut code = None;
    let mut checked = false;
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
            "error" => bail!("OAuth denied"),
            _ => (),
        }
    }
    ensure!(checked, "Missing OAuth state");
    code.context("Missing OAuth code")
}
fn wait(listener: TcpListener, state: &str) -> Result<String> {
    listener.set_nonblocking(true)?;
    let end = Instant::now() + Duration::from_secs(90);
    while Instant::now() < end {
        match listener.accept() {
            Ok((mut stream, _)) => {
                stream.set_read_timeout(Some(Duration::from_secs(2)))?;
                stream.set_write_timeout(Some(Duration::from_secs(2)))?;
                let mut buf = [0; 8192];
                let mut end = 0;
                while !buf[..end].contains(&b'\n') {
                    let n = stream.read(&mut buf[end..])?;
                    ensure!(n > 0, "Invalid callback");
                    end += n;
                }
                let code = callback(std::str::from_utf8(&buf[..end])?, state)?;
                stream.write_all(b"HTTP/1.1 200 OK\r\nConnection: close\r\nContent-Type: text/plain\r\nCache-Control: no-store\r\n\r\nReturn to Omni to check sign-in.")?;
                return Ok(code);
            }
            Err(e) if e.kind() == std::io::ErrorKind::WouldBlock => {
                std::thread::sleep(Duration::from_millis(100))
            }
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
