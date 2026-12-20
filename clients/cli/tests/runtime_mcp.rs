#![cfg(all(target_os = "linux", feature = "runtime-local"))]
mod common;
use serde_json::{Value, json};
use std::{
    io::{BufRead, BufReader, Write},
    process::{Command, Stdio},
    sync::mpsc,
    time::Duration,
};

fn exercise(flags: &[&str]) -> Vec<String> {
    let root = tempfile::tempdir().unwrap();
    let app = root.path().join("app");
    std::fs::create_dir(&app).unwrap();
    for name in ["mix.exs", "umbrella_apps.exs"] {
        std::fs::write(app.join(name), "").unwrap();
    }
    let mut child = Command::new(common::stock_binary())
        .current_dir(root.path())
        .env_clear()
        .args(["runtime", "mcp"])
        .args(flags)
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .spawn()
        .unwrap();
    let mut input = child.stdin.take().unwrap();
    let output = child.stdout.take().unwrap();
    let (tx, rx) = mpsc::channel();
    let reader = std::thread::spawn(move || {
        for line in BufReader::new(output).lines() {
            tx.send(serde_json::from_str::<Value>(&line.unwrap()).unwrap())
                .unwrap()
        }
    });
    let mut request = |id, method, params: Value| {
        writeln!(
            input,
            "{}",
            json!({"jsonrpc":"2.0","id":id,"method":method,"params":params})
        )
        .unwrap();
        let reply = rx
            .recv_timeout(Duration::from_secs(4))
            .expect("MCP response");
        assert_eq!(reply["id"], id);
        if id == 1 {
            writeln!(
                input,
                "{}",
                json!({"jsonrpc":"2.0","method":"notifications/initialized"})
            )
            .unwrap();
        }
        reply
    };
    assert!(request(1,"initialize",json!({"protocolVersion":"2025-11-25","capabilities":{},"clientInfo":{"name":"test","version":"1"}}))["result"]["capabilities"]["tools"].is_object());
    let list = request(2, "tools/list", json!({}));
    let names = list["result"]["tools"]
        .as_array()
        .unwrap()
        .iter()
        .map(|t| t["name"].as_str().unwrap().to_owned())
        .collect();
    let result = request(
        3,
        "tools/call",
        json!({"name":"runtime_discover","arguments":{}}),
    );
    assert_eq!(
        result["result"]["structuredContent"]["instances"],
        json!([])
    );
    if flags.is_empty() {
        let denied = request(
            4,
            "tools/call",
            json!({"name":"observe_start","arguments":{"window":true,"key":"a"}}),
        );
        assert_eq!(denied["error"]["code"], -32602);
    }
    drop(input);
    let deadline = std::time::Instant::now() + Duration::from_secs(4);
    while child.try_wait().unwrap().is_none() {
        if std::time::Instant::now() > deadline {
            let _ = child.kill();
            panic!("stdio did not exit")
        }
        std::thread::sleep(Duration::from_millis(10));
    }
    reader.join().unwrap();
    let result = child.wait_with_output().unwrap();
    assert!(result.status.success() && result.stderr.is_empty());
    names
}

#[test]
fn launch_flags_bound_registry_and_execution() {
    let reads = exercise(&[]);
    assert!(reads.iter().any(|n| n == "logs_search"));
    assert!(
        !reads
            .iter()
            .any(|n| n == "observe_start" || n.starts_with("trace_"))
    );
    let all = exercise(&["--allow-observe", "--allow-trace"]);
    assert!(all.iter().any(|n| n == "trace_start"));
    assert_eq!(all.len(), reads.len() + 7);
}
