use super::runner::Channel;
use anyhow::{Context, Result, ensure};
use serde_json::{Value, json};

pub(super) fn exchange(
    io: &mut Channel,
    operation: &str,
    arguments: &Value,
    inputs: &Value,
) -> Result<String> {
    io.send(&json!({"operation":operation,"arguments":arguments,"inputs":inputs}))?;
    io.close();
    let reply = io.receive()?;
    ensure!(
        reply.as_object().is_some_and(|o| o.len() == 1),
        "Invalid plugin result"
    );
    Ok(reply["text"]
        .as_str()
        .context("Invalid plugin text")?
        .to_owned())
}

#[cfg(all(test, target_os = "macos"))]
pub(super) fn fixture() -> &'static [u8] {
    use std::{process::Command, sync::OnceLock};
    static BINARY: OnceLock<Vec<u8>> = OnceLock::new();
    BINARY.get_or_init(|| {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("tool");
        assert!(
            Command::new("/usr/bin/cc")
                .args(["-Wall", "-Werror", "tests/fixtures/tool.c", "-o"])
                .arg(&path)
                .status()
                .unwrap()
                .success()
        );
        std::fs::read(path).unwrap()
    })
}

#[cfg(all(test, target_os = "macos"))]
mod tests {
    use super::*;
    use crate::{tools::runner, workspace::hash};
    use std::sync::atomic::AtomicBool;

    fn call(query: &str) -> Result<String> {
        let binary = fixture();
        runner::run(binary, &hash(binary), &AtomicBool::new(false), |io| {
            exchange(
                io,
                "search",
                &json!({"query":query}),
                &json!({"docs/checkout.md":"Checkout guide"}),
            )
        })
    }

    #[test]
    fn p12_tool_plugin_one_document_and_clean_exit() {
        assert_eq!(call("checkout").unwrap(), "fixture excerpt");
        for query in [
            "malformed",
            "trailing",
            "bad-result",
            "failed",
            "overflow",
            "oversized",
        ] {
            assert!(call(query).is_err(), "{query}");
        }
    }
}
