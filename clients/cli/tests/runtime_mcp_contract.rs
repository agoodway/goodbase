#![cfg(all(target_os = "linux", feature = "runtime-local"))]
use serde_json::Value;
use std::{fs, path::Path};

#[test]
fn history_wire_operations_are_local_only() {
    let dir = Path::new("../../app/apps/goodbase_runtime/test/fixtures/history_v1");
    if !dir.exists() {
        return;
    }
    let load =
        |name: &str| serde_json::from_slice::<Value>(&fs::read(dir.join(name)).unwrap()).unwrap();
    let overview = load("overview.json");
    let valid = load("valid.json");
    for name in ["status", "page", "get", "context"] {
        let op = format!("history.{name}");
        for id in [name.to_owned(), format!("{name}_error")] {
            let case = &valid[id];
            assert_eq!(case["request"]["operation"], op);
            assert_eq!(case["response"]["operation"], op);
        }
        for version in ["old", "extended"] {
            let ops = overview[version]["data"]["operations"].as_array().unwrap();
            assert_eq!(ops.iter().any(|o| o == &op), version == "extended");
        }
    }
}
