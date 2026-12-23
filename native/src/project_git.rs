//! Disable configured hooks as well as hook files for project Git runners.
use anyhow::{Result, ensure};
use std::{
    collections::BTreeSet, ffi::OsString, os::unix::ffi::OsStringExt, process::Command,
    sync::atomic::AtomicBool, time::Duration,
};

fn hook_names(keys: &[u8]) -> BTreeSet<Vec<u8>> {
    keys.split(|b| *b == 0)
        .filter_map(|key| {
            let rest = key
                .get(5..)
                .filter(|_| key[..5].eq_ignore_ascii_case(b"hook."))?;
            let end = rest.iter().rposition(|b| *b == b'.')?;
            Some(rest[..end].to_vec())
        })
        .collect()
}

pub(crate) fn disable_hooks(cmd: &mut Command, cancel: &AtomicBool) -> Result<()> {
    let mut list = Command::new(cmd.get_program());
    list.env_clear();
    if let Some(root) = cmd.get_current_dir() {
        list.current_dir(root);
    }
    for (key, value) in cmd.get_envs() {
        if let Some(value) = value {
            list.env(key, value);
        } else {
            list.env_remove(key);
        }
    }
    // A config query does not dispatch hook events or access the index. Keep hook files
    // and fsmonitor disabled even for this query; never run a protected subcommand first.
    list.args([
        "--no-pager",
        "--no-replace-objects",
        "-c",
        "core.hooksPath=/dev/null",
        "-c",
        "core.fsmonitor=false",
        "config",
        "--null",
        "--name-only",
        "--get-regexp",
        "^hook\\.",
    ]);
    let (status, keys, _) =
        crate::provider::capture_process(list, "", cancel, Duration::from_secs(5))?;
    ensure!(
        status.success() || status.code() == Some(1),
        "Git hook configuration unavailable"
    );
    let names = hook_names(&keys);
    cmd.env("GIT_CONFIG_COUNT", names.len().to_string());
    for (i, name) in names.into_iter().enumerate() {
        let key = [b"hook.".as_slice(), &name, b".enabled"].concat();
        cmd.env(format!("GIT_CONFIG_KEY_{i}"), OsString::from_vec(key));
        cmd.env(format!("GIT_CONFIG_VALUE_{i}"), "false");
    }
    Ok(())
}

#[cfg(test)]
mod sec1_tests {
    use super::*;
    #[test]
    fn hook_names_preserve_subsections_and_deduplicate() {
        assert_eq!(hook_names(b"Hook.Name.With= space.command\0hook.Name.With= space.event\0hook.Other.enabled\0hook.variable\0"),
            BTreeSet::from([b"Name.With= space".to_vec(), b"Other".to_vec()]));
    }
    #[test]
    fn unreadable_hook_configuration_fails_closed() {
        let dir = crate::private_scratch().unwrap();
        std::fs::write(dir.path().join(".gitconfig"), "[broken\n").unwrap();
        let mut cmd = Command::new("/usr/bin/git");
        cmd.env_clear()
            .env("HOME", dir.path())
            .env("GIT_CONFIG_NOSYSTEM", "1")
            .current_dir(dir.path());
        assert!(disable_hooks(&mut cmd, &AtomicBool::new(false)).is_err());
    }
}
