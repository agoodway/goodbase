//! `agents` commands against a local server that answers a sequence of
//! requests, one connection each, so `ask` can be followed through polling.

mod common;
use common::{serve, stock_cli as cli};
use std::{
    io::{Read, Write},
    net::{SocketAddr, TcpListener},
    process::Output,
    sync::{
        Arc,
        atomic::{AtomicBool, Ordering},
    },
    thread,
    time::{Duration, Instant},
};
use tempfile::TempDir;

const JSON: &str = "application/json";
const CONVERSATION: &str = r#"{"id":"c1","agent":"billing","title":null,"last_activity_at":"2026-12-01T00:00:00Z","inserted_at":"2026-12-01T00:00:00Z"}"#;

fn run_body(status: &str, extra: &str) -> String {
    let done = matches!(status, "completed" | "failed" | "cancelled" | "interrupted");
    format!(
        r#"{{"id":"r1","conversation_id":"c1","agent":"billing","status":"{status}","done":{done},"cancel_requested":false,"error_code":null,"error_details":{{}},"answer":null,"tool_calls":[],"inserted_at":"t0","started_at":null,"finished_at":null{extra}}}"#
    )
}

/// Answers one connection per response, in order, until `done` is set.
/// The thread returns the raw requests received.
fn serve_all(
    responses: Vec<(u16, String)>,
    done: Arc<AtomicBool>,
) -> (SocketAddr, thread::JoinHandle<Vec<String>>) {
    let listener = TcpListener::bind("127.0.0.1:0").unwrap();
    let address = listener.local_addr().unwrap();
    let handle = thread::spawn(move || {
        listener.set_nonblocking(true).unwrap();
        let mut requests = Vec::new();
        for (status, body) in responses {
            let deadline = Instant::now() + Duration::from_secs(15);
            let mut stream = loop {
                if let Ok((stream, _)) = listener.accept() {
                    break stream;
                }
                if done.load(Ordering::SeqCst) || Instant::now() > deadline {
                    return requests;
                }
                thread::sleep(Duration::from_millis(5));
            };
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
                    let head = String::from_utf8_lossy(&bytes[..end]).to_lowercase();
                    let length = head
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
            let response = format!(
                "HTTP/1.1 {status} OK\r\nContent-Type: {JSON}\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{body}",
                body.len()
            );
            let _ = stream.write_all(response.as_bytes());
            requests.push(String::from_utf8_lossy(&bytes).into_owned());
        }
        requests
    });
    (address, handle)
}

fn run(args: &[&str], responses: Vec<(u16, String)>) -> (Output, Vec<String>) {
    run_with(args, responses, &[])
}

fn run_with(
    args: &[&str],
    responses: Vec<(u16, String)>,
    extra: &[(&str, &str)],
) -> (Output, Vec<String>) {
    let done = Arc::new(AtomicBool::new(false));
    let (address, server) = serve_all(responses, Arc::clone(&done));
    let url = format!("http://{address}");
    let mut vars = vec![("URL", url.as_str()), ("API_KEY", "sk_fixture")];
    vars.extend_from_slice(extra);
    let out = cli(&TempDir::new().unwrap(), args, &vars, "");
    done.store(true, Ordering::SeqCst);
    (out, server.join().unwrap())
}

fn stdout(out: &Output) -> String {
    String::from_utf8_lossy(&out.stdout).into_owned()
}
fn stderr(out: &Output) -> String {
    String::from_utf8_lossy(&out.stderr).into_owned()
}
fn header<'a>(request: &'a str, name: &str) -> Option<&'a str> {
    request.lines().find_map(|line| {
        let (key, value) = line.split_once(':')?;
        key.eq_ignore_ascii_case(name).then(|| value.trim())
    })
}

#[test]
fn ask_starts_a_conversation_and_polls_to_the_answer() {
    let completed = run_body("completed", "").replace(
        r#""answer":null"#,
        r#""answer":"Invoice 1042 failed: card expired.""#,
    );
    let (out, requests) = run(
        &["agents", "ask", "billing", "--new", "--text", "Why?"],
        vec![
            (201, CONVERSATION.into()),
            (202, run_body("queued", "")),
            (200, run_body("running", "")),
            (200, completed),
        ],
    );
    assert!(out.status.success(), "{}", stderr(&out));
    assert_eq!(stdout(&out), "Invoice 1042 failed: card expired.\n");
    assert_eq!(requests.len(), 4);
    assert!(requests[0].starts_with("POST /api/v1/agents/billing/conversations HTTP/1.1\r\n"));
    assert!(requests[1].starts_with("POST /api/v1/agents/conversations/c1/runs HTTP/1.1\r\n"));
    assert!(
        requests[1].ends_with(r#"{"text":"Why?"}"#),
        "{}",
        requests[1]
    );
    assert!(requests[2].starts_with("GET /api/v1/agents/runs/r1 HTTP/1.1\r\n"));
    assert!(requests[3].starts_with("GET /api/v1/agents/runs/r1 HTTP/1.1\r\n"));

    let key = header(&requests[1], "idempotency-key").expect("Idempotency-Key header");
    assert_eq!(key.len(), 36, "{key}");
    assert!(stderr(&out).contains(&format!("Request key: {key}")));
    assert_eq!(header(&requests[0], "idempotency-key"), Some(key));
    for other in [&requests[2], &requests[3]] {
        assert_eq!(header(other, "idempotency-key"), None);
    }
}

#[test]
fn ask_resumes_with_the_given_key_and_prints_the_run_unchanged_with_json() {
    let completed = run_body("completed", "").replace(r#""answer":null"#, r#""answer":"Yes.""#);
    let (out, requests) = run(
        &[
            "agents", "ask", "c1", "--text", "Again", "--key", "k-123", "--json",
        ],
        vec![(202, run_body("queued", "")), (200, completed.clone())],
    );
    assert!(out.status.success(), "{}", stderr(&out));
    assert_eq!(stdout(&out), format!("{completed}\n"));
    assert_eq!(header(&requests[0], "idempotency-key"), Some("k-123"));
    assert!(requests[0].starts_with("POST /api/v1/agents/conversations/c1/runs "));
}

#[test]
fn ask_sends_the_declared_key_once_and_keeps_other_headers() {
    let (out, requests) = run(
        &[
            "agents",
            "ask",
            "c1",
            "--text",
            "Again",
            "--key",
            "k-9",
            "--wait",
            "0",
            "--header",
            "Idempotency-Key: mine",
            "--header",
            "X-Trace: t1",
        ],
        vec![(202, run_body("queued", ""))],
    );
    assert!(out.status.success(), "{}", stderr(&out));
    let keys: Vec<_> = requests[0]
        .lines()
        .filter(|line| line.to_lowercase().starts_with("idempotency-key:"))
        .collect();
    assert_eq!(keys, ["idempotency-key: k-9"], "{}", requests[0]);
    assert_eq!(header(&requests[0], "x-trace"), Some("t1"));
}

#[test]
fn ask_stops_at_a_pending_approval_and_points_at_the_browser() {
    let approval = r#","pending_approval":{"id":"a1","run_id":"r1","tool_call_id":"t1","tool_name":"refund","preview":{"amount":5},"danger":true,"status":"pending","expires_at":"t9","decided_at":null}"#;
    let (out, requests) = run_with(
        &["agents", "ask", "c1", "--text", "Refund it"],
        vec![
            (202, run_body("running", "")),
            (200, run_body("awaiting_approval", approval)),
        ],
        &[("ACCOUNT", "acme")],
    );
    assert!(out.status.success(), "{}", stderr(&out));
    assert_eq!(requests.len(), 2, "no poll after the approval");
    let text = stdout(&out);
    assert!(
        text.starts_with("Run r1 is waiting for approval.\n"),
        "{text}"
    );
    assert!(text.contains("Approval:  a1\n"), "{text}");
    assert!(text.contains("Tool:      refund\n"), "{text}");
    assert!(text.contains("\"amount\": 5"), "{text}");
    assert!(
        text.contains("/dashboard/accounts/acme/agents/billing/conversations/c1\n"),
        "{text}"
    );
}

#[test]
fn ask_looks_up_the_account_for_the_link_when_none_is_set() {
    let me = r#"{"data":{"account":{"slug":"acme-corp"}}}"#;
    let (out, requests) = run(
        &["agents", "ask", "c1", "--text", "Refund it", "--wait", "5"],
        vec![(202, run_body("awaiting_approval", "")), (200, me.into())],
    );
    assert!(out.status.success(), "{}", stderr(&out));
    assert!(requests[1].starts_with("GET /api/v1/me "));
    assert!(
        stdout(&out).contains("/dashboard/accounts/acme-corp/agents/billing/conversations/c1\n")
    );
}

#[test]
fn ask_fails_when_the_run_fails_and_keeps_json_on_stdout() {
    let failed =
        run_body("failed", "").replace(r#""error_code":null"#, r#""error_code":"provider_error""#);
    let (out, _) = run(
        &["agents", "ask", "c1", "--text", "x", "--json"],
        vec![(202, run_body("queued", "")), (200, failed.clone())],
    );
    assert_eq!(out.status.code(), Some(1));
    assert_eq!(stdout(&out), format!("{failed}\n"));
    assert!(
        stderr(&out).contains("Error: run r1 failed (provider_error).\n"),
        "{}",
        stderr(&out)
    );
}

#[test]
fn ask_gives_up_after_the_wait() {
    let running = (0..10).map(|_| (200, run_body("running", "")));
    let (out, requests) = run(
        &["agents", "ask", "c1", "--text", "x", "--wait", "1"],
        std::iter::once((202, run_body("queued", "")))
            .chain(running)
            .collect(),
    );
    assert_eq!(out.status.code(), Some(1));
    assert!((2..=5).contains(&requests.len()), "{}", requests.len());
    let error = stderr(&out);
    assert!(
        error.contains("Error: run r1 is still running after 1s."),
        "{error}"
    );
    assert!(error.contains("agents status r1"), "{error}");
}

#[test]
fn ask_with_no_wait_returns_the_queued_run() {
    let queued = run_body("queued", "");
    let (out, requests) = run(
        &[
            "agents", "ask", "c1", "--text", "x", "--wait", "0", "--json",
        ],
        vec![(202, queued.clone())],
    );
    assert!(out.status.success(), "{}", stderr(&out));
    assert_eq!(requests.len(), 1);
    assert_eq!(stdout(&out), format!("{queued}\n"));
}

#[test]
fn a_rejected_submission_explains_itself() {
    let body =
        r#"{"errors":{"detail":"Another run is active in this conversation","code":"busy"}}"#;
    let (out, _) = run(
        &["agents", "ask", "c1", "--text", "x", "--key", "k1"],
        vec![(409, body.into())],
    );
    assert_eq!(out.status.code(), Some(1));
    assert!(stderr(&out).contains("Error: 409 Another run is active in this conversation\n"));
    let (out, _) = run(
        &["agents", "ask", "c1", "--text", "x", "--key", "k1"],
        vec![(
            503,
            r#"{"errors":{"detail":"The agent service is unavailable; try again"}}"#.into(),
        )],
    );
    assert!(
        stderr(&out).contains("Retry with --key k1"),
        "{}",
        stderr(&out)
    );
}

#[test]
fn an_api_key_cannot_approve_and_is_sent_to_the_browser() {
    let body = r#"{"errors":{"detail":"Approvals need a signed-in user. API keys cannot decide; use the browser or an OAuth sign-in."}}"#;
    let (out, requests) = run_with(
        &["agents", "approve", "a1"],
        vec![(403, body.into())],
        &[("ACCOUNT", "acme")],
    );
    assert_eq!(out.status.code(), Some(1));
    assert!(out.stdout.is_empty());
    assert!(requests[0].starts_with("POST /api/v1/agents/approvals/a1/decisions "));
    assert!(requests[0].ends_with(r#"{"decision":"approve"}"#));
    let error = stderr(&out);
    assert!(
        error.starts_with("Error: 403 Approvals need a signed-in user."),
        "{error}"
    );
    assert!(error.contains("machine credential"), "{error}");
    assert!(
        error.contains("/dashboard/accounts/acme/agents\n"),
        "{error}"
    );
}

#[test]
fn an_expired_approval_says_so() {
    let body = r#"{"errors":{"detail":"The approval expired","code":"approval_expired"}}"#;
    let (out, requests) = run(&["agents", "deny", "a1"], vec![(409, body.into())]);
    assert_eq!(out.status.code(), Some(1));
    assert!(requests[0].ends_with(r#"{"decision":"deny"}"#));
    assert!(
        stderr(&out).starts_with("Error: approval a1 expired before it was decided."),
        "{}",
        stderr(&out)
    );
}

#[test]
fn reads_print_views_and_json_unchanged() {
    let list = r#"{"data":[{"name":"billing","description":"Invoices and refunds"}]}"#;
    let (address, server) = serve(200, JSON, list);
    let url = format!("http://{address}");
    let vars = [("URL", url.as_str()), ("API_KEY", "sk_fixture")];
    let out = cli(&TempDir::new().unwrap(), &["agents"], &vars, "");
    assert!(server.join().starts_with("GET /api/v1/agents HTTP/1.1\r\n"));
    assert_eq!(
        stdout(&out),
        "NAME     DESCRIPTION\nbilling  Invoices and refunds\n"
    );

    let (out, _) = run(&["agents", "list", "--json"], vec![(200, list.into())]);
    assert_eq!(stdout(&out), format!("{list}\n"));

    let body = run_body("running", "");
    let (out, requests) = run(
        &["agents", "status", "r1", "--json"],
        vec![(200, body.clone())],
    );
    assert!(requests[0].starts_with("GET /api/v1/agents/runs/r1 "));
    assert_eq!(stdout(&out), format!("{body}\n"));

    let (out, _) = run(&["agents", "status", "r1"], vec![(200, body)]);
    assert!(
        stdout(&out).contains("Status:       running\n"),
        "{}",
        stdout(&out)
    );
}
