#![cfg(all(target_os = "linux", feature = "runtime-local"))]

use rmcp::{
    ServerHandler, ServiceExt,
    model::{ServerCapabilities, ServerConfig},
    service::QuitReason,
    transport::async_rw::AsyncRwTransport,
};
use serde_json::Value;
use std::time::Duration;
use tokio::io::{AsyncBufReadExt, AsyncWriteExt, BufReader, DuplexStream};

struct EmptyRegistry;

impl ServerHandler for EmptyRegistry {
    fn get_info(&self) -> ServerConfig {
        ServerConfig::new(ServerCapabilities::builder().enable_tools().build())
    }
}

async fn send(client: &mut BufReader<DuplexStream>, message: &Value) {
    client
        .write_all(format!("{message}\n").as_bytes())
        .await
        .unwrap();
}

async fn receive(client: &mut BufReader<DuplexStream>) -> Value {
    let mut line = String::new();
    client.read_line(&mut line).await.unwrap();
    serde_json::from_str(&line).unwrap()
}

#[test]
fn bounded_initialize_list_eof() {
    let app = std::path::Path::new("../../app/apps/goodbase_runtime");
    if !app.try_exists().unwrap() {
        return;
    }
    let bytes = std::fs::read(app.join("test/fixtures/history_v1/initialize.json")).unwrap();
    let transcript = serde_json::from_slice(&bytes).unwrap();
    let runtime = tokio::runtime::Builder::new_current_thread()
        .enable_time()
        .build()
        .unwrap();
    runtime.block_on(async {
        tokio::time::timeout(Duration::from_secs(2), exchange(transcript))
            .await
            .unwrap();
    });
}

async fn exchange(transcript: Value) {
    let (client, server) = tokio::io::duplex(4096);
    let mut client = BufReader::new(client);
    let (read, write) = tokio::io::split(server);
    let transport = AsyncRwTransport::new(read, write).with_max_line_length(65536);
    let server = tokio::spawn(async move {
        EmptyRegistry
            .serve(transport)
            .await
            .unwrap()
            .waiting()
            .await
            .unwrap()
    });

    send(&mut client, &transcript["initialize"]).await;
    assert_eq!(receive(&mut client).await, transcript["negotiated"]);
    send(&mut client, &transcript["initialized"]).await;

    let oversized = format!(
        r#"{{"jsonrpc":"2.0","id":2,"method":"ping","params":{{"padding":"{}"}}}}"#,
        "a".repeat(65536)
    );
    client.write_all(oversized.as_bytes()).await.unwrap();
    client.write_all(b"\n").await.unwrap();
    let error = receive(&mut client).await;
    assert_eq!(error["id"], 2);
    assert_eq!(error["error"]["code"], -32600);

    send(&mut client, &transcript["list"]).await;
    assert_eq!(receive(&mut client).await, transcript["listed"]);
    client.shutdown().await.unwrap();
    assert!(matches!(server.await.unwrap(), QuitReason::Closed));
    assert_eq!(client.fill_buf().await.unwrap(), b"");
}
