//! Commands for the standalone `goodbase-plugin-agent`. Upstream
//! maintains this file. The routes exist only on a server that runs the
//! plugin. Other servers return 404.
//!
//! `ask` and the two decision commands are custom handlers. `ask` submits a
//! message with an `Idempotency-Key`, then polls the run until it finishes
//! or waits for an approval. Approvals need a signed-in user, so a decision
//! sent with an API key is refused and the command points at the browser.

use super::{
    Args, CliError, CommandContext, CommandOutput, FlagKind, FlagSpec,
    Method::{Get, Post},
    Resource, kv, op, table, text, yes_no,
};
use crate::{NAME, config, format, output, request::Request};
use serde_json::Value;
use std::{
    io::{Read, Write},
    time::{Duration, Instant},
};

pub const RESOURCES: &[Resource] = &[Resource {
    name: "agents",
    summary: "Talk to the account's agents and follow their runs (optional Agent app)",
    default: "list",
    help: include_str!("../../help/agent-agents.txt"),
    operations: &[
        op("list", Get, "/agents").view(agents),
        op("conversations", Get, "/agents/{name}/conversations")
            .query()
            .view(conversations),
        op("start", Post, "/agents/{name}/conversations").view(conversation),
        op("show", Get, "/agents/conversations/{id}")
            .query()
            .view(conversation_detail),
        op("ask", Post, "/agents/conversations/{id}/runs")
            .flags(ASK_FLAGS)
            .handler(ask),
        op("status", Get, "/agents/runs/{id}").view(run),
        op("cancel", Post, "/agents/runs/{id}/cancel").view(run),
        op("approve", Post, "/agents/approvals/{id}/decisions").handler(decide),
        op("deny", Post, "/agents/approvals/{id}/decisions").handler(decide),
    ],
}];

const ASK_FLAGS: &[FlagSpec] = &[
    FlagSpec {
        name: "--text",
        kind: FlagKind::Value,
        required: true,
        repeatable: false,
        help: "The message; - reads it from standard input",
    },
    FlagSpec {
        name: "--new",
        kind: FlagKind::Switch,
        required: false,
        repeatable: false,
        help: "Treat the argument as an agent name and start a conversation",
    },
    FlagSpec {
        name: "--key",
        kind: FlagKind::Value,
        required: false,
        repeatable: false,
        help: "Idempotency key; reuse one to retry without a second run",
    },
    FlagSpec {
        name: "--wait",
        kind: FlagKind::Value,
        required: false,
        repeatable: false,
        help: "Seconds to wait for the run (default 300; 0 returns at once)",
    },
];

/// How long `ask` waits for a run unless `--wait` says otherwise.
const DEFAULT_WAIT: u64 = 300;
/// The first pause between polls, doubled after each poll up to the cap.
const FIRST_POLL: Duration = Duration::from_millis(250);
const MAX_POLL: Duration = Duration::from_secs(5);

/// `ask`: submit a message, then poll its run.
fn ask(ctx: &CommandContext, args: &Args) -> Result<CommandOutput, CliError> {
    let message = message_text(args)?;
    let key = match args.flag("--key") {
        Some(key) => valid_key(key)?.to_owned(),
        None => request_key(),
    };
    let wait = match args.flag("--wait") {
        Some(value) => value
            .parse::<u64>()
            .map_err(|_| "--wait requires a whole number of seconds.")?,
        None => DEFAULT_WAIT,
    };
    let target = args.positional(1).unwrap_or_default();
    let api = Api::new(ctx);

    let conversation_id = if args.switch("--new") {
        let request = api.request(
            Post,
            &format!("/agents/{}/conversations", encode(target)),
            None,
        );
        let body = ctx
            .client
            .with_headers(&[(IDEMPOTENCY_KEY, &key)])?
            .execute(&request, args)
            .map_err(|error| submit_error(error, &key))?;
        let conversation: Value = parse(&body)?;
        let id = conversation["id"]
            .as_str()
            .ok_or("the API returned a conversation without an id.")?
            .to_owned();
        note(&format!("Started conversation {id} with {target}."));
        id
    } else {
        target.to_owned()
    };

    note(&format!(
        "Request key: {key} (repeat with --key {key} to retry without a second run)"
    ));
    let submit = serde_json::json!({ "text": message })
        .to_string()
        .into_bytes();
    let path = format!("/agents/conversations/{}/runs", encode(&conversation_id));
    let mut body = ctx
        .client
        .with_headers(&[(IDEMPOTENCY_KEY, &key)])?
        .execute(&api.request(Post, &path, Some(submit)), args)
        .map_err(|error| submit_error(error, &key))?;
    let mut current: Value = parse(&body)?;
    let run_id = current["id"]
        .as_str()
        .ok_or("the API returned a run without an id.")?
        .to_owned();
    note(&format!("Run {run_id} in conversation {conversation_id}."));

    if wait == 0 {
        if args.json() {
            return json(&body);
        }
        return Ok(run(&current).into_bytes());
    }
    let deadline = Instant::now() + Duration::from_secs(wait);
    let mut pause = FIRST_POLL;
    while !settled(&current) {
        let now = Instant::now();
        if now >= deadline {
            let status = text(&current, &["status"]).to_owned();
            emit(args, &body, &current, run)?;
            return Err(format!(
                "run {run_id} is still {status} after {wait}s. Check it with \
                 '{NAME} agents status {run_id}' or stop it with '{NAME} agents cancel {run_id}'."
            )
            .into());
        }
        std::thread::sleep(pause.min(deadline - now));
        pause = (pause * 2).min(MAX_POLL);
        body = api
            .send(
                Get,
                &format!("/agents/runs/{}", encode(&run_id)),
                None,
                args,
            )
            .map_err(|error| {
                with_hint(
                    error,
                    &format!("Check the run with '{NAME} agents status {run_id}'."),
                )
            })?;
        current = parse(&body)?;
    }

    match text(&current, &["status"]) {
        "completed" => {
            if args.json() {
                return json(&body);
            }
            Ok(answer(&current).into_bytes())
        }
        "awaiting_approval" | "waiting_for_children"
            if current["pending_approval"].is_object()
                || current["status"] == "awaiting_approval" =>
        {
            if args.json() {
                return json(&body);
            }
            let link = browser_link(&api, args, Some(&current));
            Ok(awaiting(&current, &link).into_bytes())
        }
        status => {
            emit(args, &body, &current, run)?;
            let reason = match current["error_code"].as_str() {
                Some(code) => format!(" ({code})"),
                None => String::new(),
            };
            let verb = match status {
                "failed" => "failed",
                "cancelled" => "was cancelled",
                "interrupted" => "was interrupted",
                other => return Err(format!("run {run_id} ended as {other}{reason}.").into()),
            };
            Err(format!("run {run_id} {verb}{reason}.").into())
        }
    }
}

/// Whether polling can stop: the run is final or waits for a person.
fn settled(run: &Value) -> bool {
    run["pending_approval"].is_object()
        || run["done"].as_bool() == Some(true)
        || matches!(
            text(run, &["status"]),
            "completed" | "failed" | "cancelled" | "interrupted" | "awaiting_approval"
        )
}

/// `approve` and `deny`: record a decision as the signed-in user.
fn decide(ctx: &CommandContext, args: &Args) -> Result<CommandOutput, CliError> {
    let decision = ctx.operation.name;
    let id = args.positional(1).unwrap_or_default();
    let api = Api::new(ctx);
    let body = serde_json::json!({ "decision": decision })
        .to_string()
        .into_bytes();
    let request = Request {
        method: Post,
        path: ctx.request.path.clone(),
        body: Some(body),
        requires_api_key: ctx.request.requires_api_key,
        account_scoped: ctx.request.account_scoped,
        account: ctx.request.account.clone(),
    };
    match ctx.client.execute(&request, args) {
        Ok(body) => Ok(format::render(Some(approval), &body, args.json())?.into_bytes()),
        Err(CliError::Message(message)) => {
            Err(decision_error(&message, id, || browser_link(&api, args, None)).into())
        }
        Err(error) => Err(error),
    }
}

/// A readable reason for a refused decision.
fn decision_error(message: &str, id: &str, link: impl FnOnce() -> String) -> String {
    match status(message) {
        Some(403) => format!(
            "{message}\nApprovals need a signed-in user. An API key is a machine credential \
             and cannot approve or deny, whatever its scopes. A sign-in with '{} login' can, \
             if the server trusts this CLI's OAuth client. Decide in the browser:\n  {}",
            crate::NAME,
            link()
        ),
        Some(409) if message.contains("expired") => format!(
            "approval {id} expired before it was decided. Ask the agent again so it \
             proposes the change anew. ({message})"
        ),
        Some(409) => format!(
            "approval {id} can no longer be decided: it was already decided, or its run \
             moved on. ({message})"
        ),
        Some(404) => format!("approval {id} was not found, or it is not yours. ({message})"),
        _ => message.to_owned(),
    }
}

/// The HTTP status at the start of a client error message.
fn status(message: &str) -> Option<u16> {
    message.split_whitespace().next()?.parse().ok()
}

fn submit_error(error: CliError, key: &str) -> CliError {
    match &error {
        CliError::Message(message)
            if status(message).is_some_and(|s| (400..500).contains(&s) && s != 429) =>
        {
            error
        }
        _ => with_hint(
            error,
            &format!("Retry with --key {key} so the server replays the same request."),
        ),
    }
}

fn with_hint(error: CliError, hint: &str) -> CliError {
    match error {
        CliError::Message(message) => format!("{message}\n{hint}").into(),
        other => other,
    }
}

/// Builds requests under the same prefix and account as the command line.
struct Api<'a> {
    ctx: &'a CommandContext,
    prefix: &'a str,
}

impl<'a> Api<'a> {
    fn new(ctx: &'a CommandContext) -> Self {
        let path = ctx.request.path.as_str();
        let prefix = path.rfind("/agents/").map_or("", |end| &path[..end]);
        Self { ctx, prefix }
    }

    fn request(&self, method: super::Method, path: &str, body: Option<Vec<u8>>) -> Request {
        Request {
            method,
            path: format!("{}{path}", self.prefix),
            body,
            requires_api_key: true,
            account_scoped: self.ctx.request.account_scoped,
            account: self.ctx.request.account.clone(),
        }
    }

    fn send(
        &self,
        method: super::Method,
        path: &str,
        body: Option<Vec<u8>>,
        args: &Args,
    ) -> Result<Vec<u8>, CliError> {
        self.ctx
            .client
            .execute(&self.request(method, path, body), args)
    }
}

/// The header `submitAgentRun` declares for the run's request ID. It
/// replaces any `--header` of the same name.
const IDEMPOTENCY_KEY: &str = "Idempotency-Key";

fn message_text(args: &Args) -> Result<String, CliError> {
    let text = match args.flag("--text") {
        Some("-") => {
            let mut text = String::new();
            std::io::stdin().lock().read_to_string(&mut text)?;
            text.trim_end_matches(['\n', '\r']).to_owned()
        }
        Some(text) => text.to_owned(),
        None => return Err("--text is required.".into()),
    };
    if text.trim().is_empty() {
        return Err("--text must not be blank.".into());
    }
    Ok(text)
}

fn valid_key(key: &str) -> Result<&str, CliError> {
    let printable = key.bytes().all(|b| b.is_ascii_graphic());
    if !(1..=255).contains(&key.len()) || !printable {
        return Err("--key must be 1 to 255 printable ASCII characters, without spaces.".into());
    }
    Ok(key)
}

/// A random UUID (version 4), seeded from the standard library's per-process
/// random hash keys, the clock and the process ID.
fn request_key() -> String {
    use std::hash::{BuildHasher, Hasher};
    let nanos = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map_or(0, |d| d.as_nanos());
    let mut bytes = [0u8; 16];
    for (index, chunk) in bytes.chunks_mut(8).enumerate() {
        let mut hasher = std::collections::hash_map::RandomState::new().build_hasher();
        hasher.write_u128(nanos);
        hasher.write_u32(std::process::id());
        hasher.write_usize(index);
        chunk.copy_from_slice(&hasher.finish().to_be_bytes());
    }
    bytes[6] = (bytes[6] & 0x0f) | 0x40;
    bytes[8] = (bytes[8] & 0x3f) | 0x80;
    let hex: String = bytes.iter().map(|b| format!("{b:02x}")).collect();
    format!(
        "{}-{}-{}-{}-{}",
        &hex[..8],
        &hex[8..12],
        &hex[12..16],
        &hex[16..20],
        &hex[20..]
    )
}

/// The browser page where the signed-in user decides. Without a run, the
/// account's agents page.
fn browser_link(api: &Api, args: &Args, run: Option<&Value>) -> String {
    let connection = config::resolve(args).ok();
    let base = connection
        .as_ref()
        .map_or("<server>", |c| c.base_url.as_str())
        .to_owned();
    let account = connection
        .and_then(|c| c.account)
        .or_else(|| {
            let body = api.send(Get, "/me", None, args).ok()?;
            let me: Value = serde_json::from_slice(&body).ok()?;
            me["data"]["account"]["slug"].as_str().map(str::to_owned)
        })
        .unwrap_or_else(|| "<account>".into());
    let mut link = format!("{base}/dashboard/accounts/{}/agents", encode(&account));
    if let Some(run) = run
        && let (Some(agent), Some(conversation)) =
            (run["agent"].as_str(), run["conversation_id"].as_str())
    {
        link.push_str(&format!(
            "/{}/conversations/{}",
            encode(agent),
            encode(conversation)
        ));
    }
    link
}

/// Percent-encodes one path segment.
fn encode(segment: &str) -> String {
    segment
        .bytes()
        .map(|b| {
            if b.is_ascii_alphanumeric() || matches!(b, b'-' | b'_' | b'~') {
                (b as char).to_string()
            } else {
                format!("%{b:02X}")
            }
        })
        .collect()
}

fn parse(body: &[u8]) -> Result<Value, CliError> {
    serde_json::from_slice(body).map_err(|_| "the API returned a response that is not JSON.".into())
}

fn json(body: &[u8]) -> Result<CommandOutput, CliError> {
    Ok(format::render(None, body, true)?.into_bytes())
}

/// Prints the run before an error: unchanged with `--json`, else its view.
fn emit(
    args: &Args,
    body: &[u8],
    value: &Value,
    view: fn(&Value) -> String,
) -> Result<(), CliError> {
    if args.json() {
        output::write(format::render(None, body, true)?)
    } else {
        output::write(view(value))
    }
}

/// A progress line on standard error, which `--json` leaves untouched.
fn note(line: &str) {
    let mut stderr = std::io::stderr().lock();
    let _ = writeln!(stderr, "{line}");
    let _ = stderr.flush();
}

/// `agents list`.
fn agents(response: &Value) -> String {
    let items = response["data"].as_array().cloned().unwrap_or_default();
    if items.is_empty() {
        return "No agents are available to you in this account.\n".into();
    }
    let rows: Vec<Vec<String>> = items
        .iter()
        .map(|a| {
            vec![
                text(a, &["name"]).into(),
                a["description"].as_str().unwrap_or("").into(),
            ]
        })
        .collect();
    table(&["NAME", "DESCRIPTION"], &rows)
}

/// `agents conversations <name>`.
fn conversations(response: &Value) -> String {
    let items = response["data"].as_array().cloned().unwrap_or_default();
    let mut out = if items.is_empty() {
        "No conversations.\n".into()
    } else {
        let rows: Vec<Vec<String>> = items
            .iter()
            .map(|c| {
                vec![
                    text(c, &["id"]).into(),
                    text(c, &["last_activity_at"]).into(),
                    c["title"].as_str().unwrap_or("(untitled)").into(),
                ]
            })
            .collect();
        table(&["ID", "LAST ACTIVITY", "TITLE"], &rows)
    };
    if let Some(cursor) = response["next_cursor"].as_str() {
        out.push_str(&format!("\nMore: --query 'cursor={cursor}'\n"));
    }
    out
}

/// `agents start <name>`.
fn conversation(response: &Value) -> String {
    kv(&[
        ("Conversation", text(response, &["id"])),
        ("Agent", text(response, &["agent"])),
        ("Title", response["title"].as_str().unwrap_or("(untitled)")),
        ("Started", text(response, &["inserted_at"])),
    ])
}

/// `agents show <id>`: the transcript, oldest first, and any active run.
fn conversation_detail(response: &Value) -> String {
    let c = &response["conversation"];
    let mut out = kv(&[
        ("Conversation", text(c, &["id"])),
        ("Agent", text(c, &["agent"])),
        ("Title", c["title"].as_str().unwrap_or("(untitled)")),
        ("Last activity", text(c, &["last_activity_at"])),
    ]);
    let mut messages = response["messages"].as_array().cloned().unwrap_or_default();
    messages.sort_by_key(|m| m["seq"].as_i64().unwrap_or(0));
    for message in &messages {
        let who = match text(message, &["role"]) {
            "user" => "You",
            "assistant" => "Agent",
            other => other,
        };
        out.push_str(&format!(
            "\n{who} ({}):\n{}\n",
            text(message, &["inserted_at"]),
            indent(&terminal_text(text(message, &["body"])))
        ));
    }
    if messages.is_empty() {
        out.push_str("\nNo messages yet.\n");
    }
    if let Some(cursor) = response["next_cursor"].as_str() {
        out.push_str(&format!("\nEarlier: --query 'cursor={cursor}'\n"));
    }
    let active = &response["active_run"];
    if active.is_object() {
        out.push_str(&format!(
            "\nActive run {}: {}\n",
            text(active, &["id"]),
            text(active, &["status"])
        ));
        if let Some(approval) = response["pending_approval"]
            .as_object()
            .map(|_| &response["pending_approval"])
            .or_else(|| {
                active["pending_approval"]
                    .as_object()
                    .map(|_| &active["pending_approval"])
            })
        {
            out.push('\n');
            out.push_str(&pending(approval));
        }
    }
    out
}

/// `agents status` and `agents cancel`.
fn run(response: &Value) -> String {
    let mut status = text(response, &["status"]).to_owned();
    if response["cancel_requested"].as_bool() == Some(true) && response["done"] != true {
        status.push_str(" (cancel requested)");
    }
    let mut rows = vec![
        ("Run", text(response, &["id"])),
        ("Agent", text(response, &["agent"])),
        ("Conversation", text(response, &["conversation_id"])),
        ("Status", status.as_str()),
    ];
    if let Some(code) = response["error_code"].as_str() {
        rows.push(("Error", code));
    }
    rows.push(("Queued", text(response, &["inserted_at"])));
    rows.push(("Started", text(response, &["started_at"])));
    rows.push(("Finished", text(response, &["finished_at"])));
    let mut out = kv(&rows);
    let calls = response["tool_calls"]
        .as_array()
        .cloned()
        .unwrap_or_default();
    if !calls.is_empty() {
        let rows: Vec<Vec<String>> = calls
            .iter()
            .map(|t| {
                vec![
                    t["step"].as_i64().map_or("-".into(), |s| s.to_string()),
                    text(t, &["tool_name"]).into(),
                    text(t, &["effect"]).into(),
                    text(t, &["status"]).into(),
                ]
            })
            .collect();
        out.push('\n');
        out.push_str(&table(&["STEP", "TOOL", "EFFECT", "STATUS"], &rows));
    }
    if response["pending_approval"].is_object() {
        out.push('\n');
        out.push_str(&pending(&response["pending_approval"]));
    }
    if let Some(answer) = response["answer"].as_str() {
        out.push_str(&format!("\n{}\n", terminal_text(answer)));
    }
    out
}

/// A pending approval and where to decide it.
fn pending(approval: &Value) -> String {
    let mut out = kv(&[
        ("Approval", text(approval, &["id"])),
        ("Tool", text(approval, &["tool_name"])),
        ("Dangerous", yes_no(&approval["danger"])),
        ("Expires", text(approval, &["expires_at"])),
    ]);
    out.push_str("Preview:\n");
    out.push_str(&indent(
        &serde_json::to_string_pretty(&approval["preview"]).unwrap_or_default(),
    ));
    out.push_str("\n\nApprovals need a signed-in user: decide in the browser.\n");
    out
}

/// What `ask` prints when the run stops for an approval.
fn awaiting(run: &Value, link: &str) -> String {
    let approval = &run["pending_approval"];
    let mut out = format!("Run {} is waiting for approval.\n\n", text(run, &["id"]));
    if approval.is_object() {
        out.push_str(&kv(&[
            ("Approval", text(approval, &["id"])),
            ("Tool", text(approval, &["tool_name"])),
            ("Dangerous", yes_no(&approval["danger"])),
            ("Expires", text(approval, &["expires_at"])),
        ]));
        out.push_str("Preview:\n");
        out.push_str(&indent(
            &serde_json::to_string_pretty(&approval["preview"]).unwrap_or_default(),
        ));
        out.push_str("\n\n");
    }
    out.push_str(&format!(
        "Approvals need a signed-in user. Open the conversation in the browser to decide:\n  {link}\n"
    ));
    out
}

/// What `ask` prints when the run has finished: the agent's answer.
fn answer(run: &Value) -> String {
    match run["answer"].as_str() {
        Some(answer) => format!("{}\n", terminal_text(answer)),
        None => format!(
            "Run {} is {} with no answer.\n",
            text(run, &["id"]),
            text(run, &["status"])
        ),
    }
}

/// An approval decision.
fn approval(response: &Value) -> String {
    kv(&[
        ("Approval", text(response, &["id"])),
        ("Run", text(response, &["run_id"])),
        ("Tool", text(response, &["tool_name"])),
        ("Status", text(response, &["status"])),
        ("Decided", text(response, &["decided_at"])),
    ])
}

fn terminal_text(text: &str) -> String {
    text.chars()
        .filter(|c| !c.is_control() || matches!(*c, '\n' | '\t'))
        .collect()
}

fn indent(text: &str) -> String {
    text.lines()
        .map(|line| format!("  {line}"))
        .collect::<Vec<_>>()
        .join("\n")
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::{
        args::{Args, strings},
        commands::Method::{Get, Post},
        request::build,
    };
    use serde_json::json;

    /// The request `agents <argv...>` sends.
    fn request(argv: &[&str]) -> crate::request::Request {
        let resource = &RESOURCES[0];
        let argv = strings(argv);
        let (operation, args) = Args::for_resource(&argv, resource).unwrap();
        build(operation, &args).unwrap()
    }

    #[test]
    fn commands_build_the_requests_the_api_expects() {
        let list = request(&[]);
        assert_eq!((list.method, list.path.as_str()), (Get, "/api/v1/agents"));

        let history = request(&["conversations", "billing", "--query", "cursor=c1"]);
        assert_eq!(
            history.path,
            "/api/v1/agents/billing/conversations?cursor=c1"
        );

        let start = request(&["start", "billing"]);
        assert_eq!(
            (start.method, start.path.as_str()),
            (Post, "/api/v1/agents/billing/conversations")
        );

        let show = request(&["show", "c1"]);
        assert_eq!(show.path, "/api/v1/agents/conversations/c1");

        let status = request(&["status", "r1"]);
        assert_eq!(status.path, "/api/v1/agents/runs/r1");

        let cancel = request(&["cancel", "r1"]);
        assert_eq!(
            (cancel.method, cancel.path.as_str()),
            (Post, "/api/v1/agents/runs/r1/cancel")
        );

        let approve = request(&["approve", "a1"]);
        assert_eq!(approve.path, "/api/v1/agents/approvals/a1/decisions");
        let deny = request(&["deny", "a1"]);
        assert_eq!(deny.path, "/api/v1/agents/approvals/a1/decisions");

        let ask = request(&["ask", "c1", "--text", "hi", "--wait", "0", "--new"]);
        assert_eq!(ask.path, "/api/v1/agents/conversations/c1/runs");
    }

    #[test]
    fn submit_agent_run_declares_the_key_ask_sends() {
        let spec: serde_json::Value =
            serde_json::from_str(include_str!("../../contracts/agent.openapi.json")).unwrap();
        let submit = &spec["paths"]["/api/v1/agents/conversations/{id}/runs"]["post"];
        assert_eq!(submit["operationId"], "submitAgentRun");
        let declared = submit["parameters"]
            .as_array()
            .unwrap()
            .iter()
            .find(|p| p["in"] == "header" && p["name"] == IDEMPOTENCY_KEY)
            .expect("submitAgentRun declares the Idempotency-Key header");
        assert_eq!(declared["required"], true);
    }

    #[test]
    fn ask_requires_text() {
        let argv = strings(&["ask", "c1"]);
        assert!(Args::for_resource(&argv, &RESOURCES[0]).is_err());
    }

    #[test]
    fn generated_keys_are_distinct_version_4_uuids() {
        let a = request_key();
        let b = request_key();
        assert_ne!(a, b);
        assert_eq!(a.len(), 36);
        assert_eq!(&a[14..15], "4");
        assert!(matches!(&a[19..20], "8" | "9" | "a" | "b"));
        assert!(valid_key(&a).is_ok());
        assert!(valid_key("").is_err());
        assert!(valid_key("has space").is_err());
        assert!(valid_key(&"k".repeat(256)).is_err());
    }

    #[test]
    fn polling_stops_at_final_states_and_approvals() {
        for status in [
            "completed",
            "failed",
            "cancelled",
            "interrupted",
            "awaiting_approval",
        ] {
            assert!(settled(&json!({ "status": status })), "{status}");
        }
        assert!(settled(
            &json!({"status":"waiting_for_children","pending_approval":{"id":"a"}})
        ));
        for status in ["queued", "running", "waiting_for_children"] {
            assert!(!settled(&json!({ "status": status })), "{status}");
        }
    }

    #[test]
    fn decision_errors_explain_what_to_do() {
        let link = || "http://h/dashboard/accounts/acme/agents".to_owned();
        let refused = decision_error(
            "403 Approvals need a signed-in user. API keys cannot decide; use the browser or an OAuth sign-in.",
            "a1",
            link,
        );
        assert!(refused.contains("machine credential"), "{refused}");
        assert!(refused.ends_with("\n  http://h/dashboard/accounts/acme/agents"));
        let expired = decision_error("409 The approval expired", "a1", link);
        assert!(expired.starts_with("approval a1 expired"), "{expired}");
        let moved = decision_error("409 The run has already moved on", "a1", link);
        assert!(moved.contains("already decided"), "{moved}");
        assert_eq!(decision_error("503", "a1", link), "503");
    }

    #[test]
    fn answers_cannot_control_the_terminal() {
        let value = json!({"answer":"hello\u{1b}[2J\rworld\nline"});
        assert_eq!(answer(&value), "hello[2Jworld\nline\n");
        assert!(!run(&value).contains('\u{1b}'));
    }

    #[test]
    fn views_read_well() {
        let list = agents(&json!({"data": [{"name": "billing", "description": "Invoices"}]}));
        assert_eq!(list, "NAME     DESCRIPTION\nbilling  Invoices\n");

        let page = conversations(&json!({
            "data": [{"id": "c1", "title": null, "last_activity_at": "2026-12-01T00:00:00Z"}],
            "next_cursor": "n1"
        }));
        assert!(
            page.contains("c1  2026-12-01T00:00:00Z  (untitled)\n"),
            "{page}"
        );
        assert!(page.ends_with("More: --query 'cursor=n1'\n"));

        let detail = conversation_detail(&json!({
            "conversation": {"id": "c1", "agent": "billing", "title": "Refunds"},
            "messages": [
                {"role": "assistant", "body": "Done.", "seq": 2, "inserted_at": "t2"},
                {"role": "user", "body": "Refund it", "seq": 1, "inserted_at": "t1"}
            ],
            "next_cursor": null
        }));
        let you = detail.find("You (t1):\n  Refund it").unwrap();
        let agent = detail.find("Agent (t2):\n  Done.").unwrap();
        assert!(you < agent, "{detail}");

        let waiting = run(&json!({
            "id": "r1", "agent": "billing", "conversation_id": "c1",
            "status": "awaiting_approval", "done": false,
            "tool_calls": [{"step": 1, "tool_name": "refund", "effect": "write", "status": "proposed"}],
            "pending_approval": {"id": "a1", "tool_name": "refund", "danger": true,
                                 "expires_at": "t9", "preview": {"amount": 5}}
        }));
        assert!(
            waiting.contains("Status:       awaiting_approval\n"),
            "{waiting}"
        );
        assert!(
            waiting.contains("1     refund  write   proposed\n"),
            "{waiting}"
        );
        assert!(waiting.contains("Approval:  a1\n"), "{waiting}");
        assert!(waiting.contains("Dangerous: yes\n"), "{waiting}");
        assert!(waiting.contains("\"amount\": 5"), "{waiting}");
    }
}
