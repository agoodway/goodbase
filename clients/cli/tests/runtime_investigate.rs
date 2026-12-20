#![cfg(all(target_os = "linux", feature = "runtime-local"))]

mod common;

use serde_json::Value;
use std::{fs, os::unix::fs::PermissionsExt, process::Command};

fn invoke(args: &[&str], script: &str, exit: i32) -> Value {
    let root = tempfile::tempdir().unwrap();
    let dir = root
        .path()
        .join("app/apps/goodbase_runtime/test/acceptance");
    fs::create_dir_all(&dir).unwrap();
    for file in ["app/mix.exs", "app/umbrella_apps.exs", "a patch", "policy"] {
        fs::write(root.path().join(file), "").unwrap();
    }
    let driver = dir.join("browser.sh");
    fs::write(
        &driver,
        format!("#!/bin/bash\nset -eu\necho noisy\n{script}\n"),
    )
    .unwrap();
    fs::set_permissions(driver, fs::Permissions::from_mode(0o700)).unwrap();
    let output = Command::new(common::stock_binary())
        .args(["runtime", "investigate", "--json"])
        .args(args)
        .current_dir(root.path())
        .env("GB_DELAY", "1")
        .output()
        .unwrap();
    assert_eq!(output.status.code(), Some(exit), "{output:?}");
    let result: Value = serde_json::from_slice(&output.stdout).unwrap();
    assert_eq!(result["operation"], "investigate");
    assert_eq!(result["ok"], matches!(exit, 0 | 1 | 3));
    if matches!(exit, 0 | 1 | 3) {
        assert_eq!(result["data"]["exit_code"], exit);
    } else {
        assert_eq!(result["exit_code"], exit);
    }
    result
}

const ARGS: &[&str] = &["--workload", "save", "--out", "my run"];

#[test]
fn capture_and_replay_propagate_only_the_artifact_verdict() {
    for (status, code) in [("pass", 0), ("fail", 1), ("inconclusive", 3)] {
        let script = format!(
            r#"
[[ -z ${{GB_DELAY+x}} ]]
if [[ $1 == capture ]]; then
  [[ $# == 4 && $2 == --workload && $3 == save && $4 == 'my run' ]]
else
  [[ $# == 9 && $1 == replay && $2 == --workload && $3 == save && $4 == --patch && $5 == 'a patch' && $6 == --policy && $7 == policy && $8 == --applied && $9 == 'my run' ]]
fi
mkdir 'my run'
echo '{{"workload":"save","status":"{status}","before":{{}},"after":{{}},"checks":[],"gaps":[],"outcomes":{{}},"diagnosis":{{}}}}' > 'my run/result.json'
exit {code}"#
        );
        let capture = invoke(ARGS, &script, code);
        assert_eq!(capture["data"]["status"], status);
        assert_eq!(capture["coverage"]["complete"], code != 3);
        let args = [
            ARGS,
            &["--patch=a patch", "--policy", "policy", "--applied"],
        ]
        .concat();
        assert_eq!(invoke(&args, &script, code)["data"], capture["data"]);
    }
}

#[test]
fn reject_invalid_options_and_existing_output_before_execution() {
    for bad in [
        &["--applied"][..],
        &["--policy", "policy"],
        &["--out", "again"],
        &["--production"],
        &["--workload=other"],
        &["--timeout-ms=500"],
        &["--patch", "missing"],
        &["--instance", "ri_7946ced45017407cabb113734120fced"],
    ] {
        invoke(&[ARGS, bad].concat(), "exit 4", 2);
    }
    invoke(&["--workload=save", "--out=app"], "exit 4", 2);
    invoke(&["--out=new"], "exit 4", 2);
    invoke(&["--workload=save"], "exit 4", 2);
    invoke(ARGS, "exit 2", 2);
}

#[test]
fn failed_build_and_inconsistent_verdict_are_operational_errors() {
    invoke(ARGS, "exit 1", 4);
    for (workload, status, code) in [
        ("other", "pass", 0),
        ("save", "pass", 1),
        ("save", "frozen", 0),
    ] {
        let script = format!(
            r#"mkdir 'my run'
echo '{{"workload":"{workload}","status":"{status}","before":{{}},"checks":[],"gaps":[],"outcomes":{{}},"diagnosis":{{}}}}' > 'my run/result.json'
exit {code}"#
        );
        invoke(ARGS, &script, 4);
    }
}
