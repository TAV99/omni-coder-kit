//! Exercise the existing private reader rules without widening Core's API.
//! Range/search unit tests await the K1 reader module; no surrogate algorithm.
pub use omni_native::label;
#[path = "../src/context.rs"]
mod context;
use std::{fs, path::Path};

#[test]
fn project_read_rules_path_components_and_manifest_baseline() {
    for name in [
        ".env",
        "secret.rs",
        "api_key.rs",
        "x:y.rs",
        "x\\y.rs",
        "bad\n.rs",
    ] {
        assert!(!context::eligible(name), "{name}");
    }
    assert!(context::eligible("checkout.rs"));
    for name in [
        "package.json",
        "tsconfig.json",
        "Cargo.toml",
        "pyproject.toml",
        "go.mod",
    ] {
        assert!(context::eligible(name));
        assert!(
            !context::source_file(Path::new(name)),
            "manifest extension baseline changed: {name}"
        );
    }
    let dir = tempfile::tempdir().unwrap();
    for name in ["../outside.rs", "/etc/hosts"] {
        assert!(
            context::checked_path(dir.path(), Path::new(name))
                .unwrap_err()
                .to_string()
                .contains("project-relative")
        );
    }
    // The shared skill limit stays independent of the new read-round budget.
    assert_eq!(context::MAX_SKILLS, 10);
}

#[test]
fn project_read_rules_credential_screening_includes_search_terms() {
    for term in [
        "password=synthetic",
        "authorization: bearer synthetic",
        "ghp_synthetic",
        "AKIAX7X7X7X7X7X7X7X7",
    ] {
        assert_eq!(
            context::check_text(term).unwrap_err().to_string(),
            "Possible credential in input or output"
        );
        assert_eq!(
            context::check_edit(term, 100).unwrap_err().to_string(),
            "Possible credential in input or output"
        );
    }
    for term in ["checkout", "password: String,", "password: ${VAR}"] {
        context::check_text(term).unwrap();
    }
}

#[test]
fn project_read_rules_binary_invalid_utf8_hardlink_and_budget_reasons() {
    let dir = tempfile::tempdir().unwrap();
    let root = dir.path().canonicalize().unwrap();
    let file = root.join("safe.rs");
    for (bytes, reason) in [
        (b"abc\0".as_slice(), "Binary input"),
        (b"abc\xff".as_slice(), "UTF-8"),
        (b"password=synthetic".as_slice(), "Possible credential"),
    ] {
        fs::write(&file, bytes).unwrap();
        let e = context::read_text(&file, &mut 100).unwrap_err();
        assert!(e.to_string().contains(reason), "{e}");
    }
    fs::write(&file, "12345").unwrap();
    assert!(
        context::read_text(&file, &mut 4)
            .unwrap_err()
            .to_string()
            .contains("context budget")
    );
    fs::hard_link(&file, root.join("linked.rs")).unwrap();
    assert!(
        context::read_text(&file, &mut 100)
            .unwrap_err()
            .to_string()
            .contains("without hard links")
    );
}

#[test]
fn project_read_rules_symlink_added_after_check_is_refused_at_open() {
    let dir = tempfile::tempdir().unwrap();
    let root = dir.path().canonicalize().unwrap();
    fs::write(root.join("safe.rs"), "SAFE").unwrap();
    fs::write(root.join("other.rs"), "MUST_NOT_READ").unwrap();
    let checked = context::checked_path(&root, Path::new("safe.rs")).unwrap();
    fs::remove_file(&checked).unwrap();
    std::os::unix::fs::symlink(root.join("other.rs"), &checked).unwrap();
    let error = context::read_text(&checked, &mut 100).unwrap_err();
    assert_eq!(
        error
            .downcast_ref::<std::io::Error>()
            .unwrap()
            .raw_os_error(),
        Some(libc::ELOOP)
    );
}
