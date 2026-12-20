mod common;
use common::cli;
use tempfile::TempDir;

#[test]
fn version_prints_name_and_version() {
    let out = cli(&TempDir::new().unwrap(), &["--version"], &[], "");
    assert!(out.status.success());
    assert_eq!(
        String::from_utf8_lossy(&out.stdout),
        format!("{} {}\n", common::NAME, env!("CARGO_PKG_VERSION"))
    );
}

#[test]
fn unknown_command_fails_and_names_it() {
    let out = cli(&TempDir::new().unwrap(), &["nope"], &[], "");
    assert_eq!(out.status.code(), Some(1));
    assert!(String::from_utf8_lossy(&out.stderr).starts_with("Error: Unknown command: nope"));
}

#[test]
fn no_arguments_fails() {
    let out = cli(&TempDir::new().unwrap(), &[], &[], "");
    assert_eq!(out.status.code(), Some(1));
    assert!(out.stdout.is_empty());
}
