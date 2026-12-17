//! W0 compatibility fences for the full-file protocol.
use super::*;

#[test]
fn legacy_limits_source_bytes_are_shared_by_editor_paths() {
    let dir = tempfile::tempdir().unwrap();
    let root = dir.path().canonicalize().unwrap();
    let mut editor = crate::default_team().remove(1);
    editor.permission = "edit".into();
    editor.scope = "first.rs".into();
    let first = root.join("first.rs");
    fs::write(&first, "é".repeat(16384)).unwrap();
    assert!(inputs(&root, &editor).is_ok());
    fs::write(&first, "x".repeat(32769)).unwrap();
    assert!(inputs(&root, &editor).is_err());
    fs::write(first, "a".repeat(16384)).unwrap();
    editor.edit_files.push("second.rs".into());
    let second = root.join("second.rs");
    fs::write(&second, "b".repeat(16384)).unwrap();
    assert!(inputs(&root, &editor).is_ok());
    fs::write(second, "b".repeat(16385)).unwrap();
    assert!(
        inputs(&root, &editor)
            .unwrap_err()
            .to_string()
            .contains("context budget")
    );
}

#[test]
fn legacy_limits_whole_file_output_is_checked_separately() {
    let mut team = crate::default_team();
    team[1].permission = "edit".into();
    team[1].scope = "file.rs".into();
    for bytes in [32768, 32769] {
        let reply = serde_json::json!({"path":"file.rs","content":"x".repeat(bytes)});
        let replies = HashMap::from([(team[1].name.clone(), reply.to_string())]);
        assert_eq!(edits(&team, &replies).is_ok(), bytes == 32768);
    }
}
