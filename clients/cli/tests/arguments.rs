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
