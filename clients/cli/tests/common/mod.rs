#![allow(dead_code)]

use goodbase_cli::APP;
use std::{
    io::{Read, Write},
    net::{SocketAddr, TcpListener},
    process::{Command, Output, Stdio},
    sync::{
        Arc,
        atomic::{AtomicBool, Ordering},
    },
    thread,
    time::{Duration, Instant},
};
use tempfile::TempDir;

pub const BIN: &str = env!(concat!("CARGO_BIN_EXE_", env!("CARGO_PKG_NAME")));
pub const NAME: &str = APP.bin_name;

/// The name of one of the CLI's environment variables: `var("URL")`.
pub fn var(suffix: &str) -> String {
    format!("{}_{suffix}", APP.env_prefix)
}

/// The config file's name inside the home directory.
pub fn config_file() -> String {
    format!(".{}", APP.config_filename)
}

/// `text` with `{bin}` and `{PREFIX}` filled in, for expected output.
pub fn fill(text: &str) -> String {
    text.replace("{bin}", NAME).replace("{PREFIX}_", &var(""))
}

/// Runs the CLI with `home` as its home directory and `input` on stdin.
/// `vars` are the CLI's own variables by suffix, `("URL", "http://...")`;
/// the caller's own are never passed on.
pub fn cli(home: &TempDir, args: &[&str], vars: &[(&str, &str)], input: &str) -> Output {
    run_binary(BIN.as_ref(), home, args, vars, input)
}

pub fn stock_binary() -> &'static std::path::Path {
    static STOCK: std::sync::OnceLock<std::path::PathBuf> = std::sync::OnceLock::new();
    STOCK.get_or_init(|| {
        if APP.api_prefix == goodbase_cli::config::AppConfig::default().api_prefix
            && APP.hidden_resources.is_empty()
            && APP.enable_webhooks
            && APP.enable_agents
            && goodbase_cli::commands::app::RESOURCES.is_empty()
        {
            return BIN.into();
        }
        let build = Command::new(env!("CARGO"))
            .args([
                "build",
                "--locked",
                "--example",
                "stock",
                "--message-format=json",
            ])
            .output()
            .unwrap();
        assert!(
            build.status.success(),
            "{}",
            String::from_utf8_lossy(&build.stderr)
        );
        String::from_utf8(build.stdout)
            .unwrap()
            .lines()
            .filter_map(|line| serde_json::from_str::<serde_json::Value>(line).ok())
            .find_map(|artifact| {
                artifact["executable"]
                    .as_str()
                    .map(std::path::PathBuf::from)
            })
            .expect("stock CLI fixture")
    })
}

pub fn stock_cli(home: &TempDir, args: &[&str], vars: &[(&str, &str)], input: &str) -> Output {
    run_binary(stock_binary(), home, args, vars, input)
}

fn run_binary(
    bin: &std::path::Path,
    home: &TempDir,
    args: &[&str],
    vars: &[(&str, &str)],
    input: &str,
) -> Output {
    let mut child = Command::new(bin)
        .args(args)
        .env("HOME", home.path())
        .env("USERPROFILE", home.path())
        .env("NO_PROXY", "127.0.0.1")
        .env_remove(var("URL"))
        .env_remove(var("API_KEY"))
        .env_remove(var("CLIENT_ID"))
        .env_remove(var("CLIENT_SECRET"))
        .env_remove(var("CLIENT_SCOPES"))
        .env_remove(var("ACCOUNT"))
        .env_remove(var("CONFIG"))
        .env_remove(var("TIMEOUT"))
        .env_remove("XDG_CONFIG_HOME")
        .envs(vars.iter().map(|(suffix, value)| (var(suffix), value)))
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .spawn()
        .unwrap();
    // The CLI may exit without reading stdin; a closed pipe is not a failure.
    let _ = child.stdin.take().unwrap().write_all(input.as_bytes());
    child.wait_with_output().unwrap()
}

/// A test server answering one connection.
pub struct Server {
    handle: thread::JoinHandle<String>,
    done: Arc<AtomicBool>,
}

impl Server {
    /// The raw request the server received, or an empty string when none
    /// arrived. Call it after the CLI has exited: it tells the server to
    /// stop waiting for a connection that never came.
    pub fn join(self) -> String {
        self.done.store(true, Ordering::SeqCst);
        self.handle.join().unwrap()
    }
}

/// Answers one HTTP connection with `status`, `content_type` and `body`.
pub fn serve(status: u16, content_type: &str, body: &str) -> (SocketAddr, Server) {
    serve_with(status, &format!("Content-Type: {content_type}\r\n"), body)
}

/// Answers one HTTP connection with `status`, `headers` (each ending in
/// CRLF) and `body`.
pub fn serve_with(status: u16, headers: &str, body: &str) -> (SocketAddr, Server) {
    let response = format!(
        "HTTP/1.1 {status} OK\r\nContent-Length: {}\r\n{headers}Connection: close\r\n\r\n{body}",
        body.len()
    );
    let listener = TcpListener::bind("127.0.0.1:0").unwrap();
    listener.set_nonblocking(true).unwrap();
    let address = listener.local_addr().unwrap();
    let done = Arc::new(AtomicBool::new(false));
    let finished = Arc::clone(&done);
    let handle = thread::spawn(move || {
        // Long enough for a slow machine; `join` ends the wait early.
        let deadline = Instant::now() + Duration::from_secs(15);
        let mut stream = loop {
            if let Ok((stream, _)) = listener.accept() {
                break stream;
            }
            if finished.load(Ordering::SeqCst) || Instant::now() > deadline {
                return String::new();
            }
            thread::sleep(Duration::from_millis(5));
        };
        // Windows and BSD/macOS can inherit the listener's nonblocking mode.
        // Only accept() is polled; request reads must block with a timeout.
        stream.set_nonblocking(false).unwrap();
        stream
            .set_read_timeout(Some(Duration::from_secs(15)))
            .unwrap();
        let mut bytes = Vec::new();
        let mut buf = [0; 4096];
        loop {
            let n = stream.read(&mut buf).unwrap();
            if n == 0 {
                break;
            }
            bytes.extend_from_slice(&buf[..n]);
            if let Some(end) = bytes.windows(4).position(|w| w == b"\r\n\r\n") {
                let headers = String::from_utf8_lossy(&bytes[..end]).to_lowercase();
                let length = headers
                    .lines()
                    .find_map(|l| l.strip_prefix("content-length: "))
                    .unwrap_or("0")
                    .parse::<usize>()
                    .unwrap();
                if bytes.len() >= end + 4 + length {
                    break;
                }
            }
        }
        let _ = stream.write_all(response.as_bytes());
        String::from_utf8_lossy(&bytes).into_owned()
    });
    (address, Server { handle, done })
}
