use super::{
    contracts::*,
    inspection::{self, Client, Targets, Wire},
};
use rmcp::{
    RoleServer, ServerHandler,
    model::{
        self, CallToolRequestParams, CallToolResponse, CallToolResult, ClientJsonRpcMessage,
        ErrorData, ListToolsResult, PaginatedRequestParams, ServerCapabilities, ServerConfig,
        ServerJsonRpcMessage,
    },
    service::RequestContext,
    transport::Transport,
};
use serde_json::{Value, json};
use std::{
    collections::HashSet,
    io,
    sync::{
        Arc,
        atomic::{AtomicBool, Ordering},
    },
    time::{Duration, Instant},
};
use tokio::{
    io::{AsyncBufReadExt, AsyncRead, AsyncWrite, AsyncWriteExt, BufReader},
    sync::{Semaphore, mpsc, watch},
};

const LIMIT: usize = 65536;
const SHUTDOWN: Duration = Duration::from_secs(2);
const IO_ERROR: ToolError = ToolError("disconnected");

pub(super) fn run(policy: Policy) -> Result<(), ToolError> {
    let rt = tokio::runtime::Builder::new_current_thread()
        .enable_time()
        .build()
        .map_err(|_| IO_ERROR)?;
    let tools = super::tools(&policy);
    let result = rt.block_on(serve(
        tokio::io::stdin(),
        tokio::io::stdout(),
        policy,
        tools,
    ));
    rt.shutdown_background();
    result
}

#[derive(PartialEq)]
enum Phase {
    Initial,
    Negotiated,
    Ready,
}

struct Stdio<R> {
    reader: BufReader<R>,
    line: Vec<u8>,
    oversized: bool,
    phase: Phase,
    output: mpsc::Sender<Value>,
    closed: watch::Sender<bool>,
}

impl<R: AsyncRead + Unpin> Stdio<R> {
    // Keep the partially read line across cancelled receive futures.
    async fn frame(&mut self) -> Option<Result<Value, i32>> {
        loop {
            let buf = self.reader.fill_buf().await.ok()?;
            if buf.is_empty() {
                return None;
            }
            let end = buf.iter().position(|&b| b == b'\n');
            let n = end.unwrap_or(buf.len());
            self.oversized |= self.line.len() + n > LIMIT;
            if !self.oversized {
                self.line.extend_from_slice(&buf[..n]);
            }
            self.reader.consume(n + usize::from(end.is_some()));
            if end.is_some() {
                let result = if std::mem::take(&mut self.oversized) {
                    Err(-32600)
                } else {
                    serde_json::from_slice(&self.line).map_err(|_| -32700)
                };
                self.line.clear();
                return Some(result);
            }
        }
    }
    fn decode(&mut self, v: Value) -> Result<Option<ClientJsonRpcMessage>, i32> {
        if !v.is_object() || v["jsonrpc"] != "2.0" {
            return Err(-32600);
        }
        let method = v["method"].as_str().ok_or(-32600)?;
        let msg: ClientJsonRpcMessage = serde_json::from_value(v.clone()).map_err(|_| -32600)?;
        match &msg {
            ClientJsonRpcMessage::Request(req) => {
                match method {
                    "initialize"
                        if self.phase == Phase::Initial
                            && matches!(
                                req.request,
                                model::ClientRequest::InitializeRequest(_)
                            ) =>
                    {
                        self.phase = Phase::Negotiated
                    }
                    "initialize" => return Err(-32600),
                    _ if self.phase != Phase::Ready => return Err(-32600),
                    "tools/list" | "tools/call" | "ping" => {}
                    _ => return Err(-32601),
                }
                if matches!(req.request, model::ClientRequest::CustomRequest(_)) {
                    return Err(-32602);
                }
            }
            ClientJsonRpcMessage::Notification(n) => {
                if matches!(
                    n.notification,
                    model::ClientNotification::InitializedNotification(_)
                ) && self.phase == Phase::Negotiated
                {
                    self.phase = Phase::Ready;
                } else if self.phase != Phase::Ready {
                    return Ok(None);
                }
            }
            _ => return Ok(None),
        }
        Ok(Some(msg))
    }
}
impl<R: AsyncRead + Unpin + Send> Transport<RoleServer> for Stdio<R> {
    type Error = io::Error;
    fn send(
        &mut self,
        item: ServerJsonRpcMessage,
    ) -> impl Future<Output = io::Result<()>> + Send + 'static {
        let tx = self.output.clone();
        async move {
            tx.send(serde_json::to_value(item)?)
                .await
                .map_err(|_| io::ErrorKind::BrokenPipe.into())
        }
    }
    async fn receive(&mut self) -> Option<ClientJsonRpcMessage> {
        while let Some(frame) = self.frame().await {
            let id = frame
                .as_ref()
                .ok()
                .map(|v| &v["id"])
                .filter(|id| id.is_string() || id.is_i64())
                .cloned();
            match frame.and_then(|v| self.decode(v)) {
                Ok(Some(msg)) => return Some(msg),
                Ok(None) => continue,
                Err(code) => {
                    let error = json!({"jsonrpc":"2.0","id":id,"error":{"code":code,"message":"Invalid MCP request"}});
                    if self.output.send(error).await.is_err() {
                        break;
                    }
                }
            }
        }
        self.closed.send_replace(true);
        None
    }
    async fn close(&mut self) -> io::Result<()> {
        Ok(())
    }
}

struct Server {
    policy: Policy,
    registry: Vec<Tool>,
    session: Session,
    targets: Targets,
    pending: Arc<Semaphore>,
    closed: watch::Receiver<bool>,
}
impl Server {
    fn with_context<T>(
        &self,
        id: &str,
        deadline: Instant,
        cancelled: Arc<AtomicBool>,
        f: impl FnOnce(&CallContext) -> T,
    ) -> T {
        let wire = Wire {
            worktree: &self.policy.worktree,
            pin: self.policy.instance.as_deref(),
            deadline,
        };
        let client = Client::new(&wire, &self.targets, &cancelled, deadline);
        f(&CallContext {
            client: &client,
            session: &self.session,
            policy: &self.policy,
            deadline,
            cancelled: cancelled.clone(),
            instance: id,
        })
    }
    async fn cleanup(self: Arc<Self>) {
        let deadline = Instant::now() + SHUTDOWN;
        let _ = tokio::time::timeout(SHUTDOWN, async move {
            let _all = self.pending.clone().acquire_many_owned(4).await;
            tokio::task::spawn_blocking(move || {
                let ids = self
                    .session
                    .handles
                    .lock()
                    .unwrap()
                    .values()
                    .filter_map(|h| h["instance"].as_str().map(String::from))
                    .collect::<HashSet<_>>();
                for id in ids {
                    if Instant::now() >= deadline {
                        break;
                    }
                    self.with_context(&id, deadline, Default::default(), super::active::cleanup);
                }
            })
            .await
        })
        .await;
    }
}

fn failure(e: ToolError) -> CallToolResponse {
    CallToolResult::structured_error(
        json!({"code":e.0,"retryable":matches!(e.0,"busy"|"timeout"|"unavailable")}),
    )
    .into()
}
struct Handler(Arc<Server>);
impl ServerHandler for Handler {
    fn get_info(&self) -> ServerConfig {
        ServerConfig::new(ServerCapabilities::builder().enable_tools().build())
    }
    async fn list_tools(
        &self,
        _: Option<PaginatedRequestParams>,
        _: RequestContext<RoleServer>,
    ) -> Result<ListToolsResult, ErrorData> {
        let tools = self
            .0
            .registry
            .iter()
            .map(|t| {
                let mut schema = t.schema.clone();
                if t.name != "runtime_discover" && self.0.policy.instance.is_none() {
                    schema["required"]
                        .as_array_mut()
                        .unwrap()
                        .push(json!("instance"));
                }
                model::Tool::new(t.name, t.description, schema.as_object().unwrap().clone())
            })
            .collect();
        Ok(ListToolsResult::with_all_items(tools))
    }
    async fn call_tool(
        &self,
        req: CallToolRequestParams,
        context: RequestContext<RoleServer>,
    ) -> Result<CallToolResponse, ErrorData> {
        let server = self.0.clone();
        let index = server
            .registry
            .iter()
            .position(|t| t.name == req.name)
            .ok_or_else(|| ErrorData::invalid_params("Unknown tool", None))?;
        let tool = &server.registry[index];
        let mut args = Value::Object(req.arguments.unwrap_or_default());
        if let Err(e) = tool.validate(&args) {
            return Ok(failure(e));
        }
        let id = if tool.name == "runtime_discover" {
            String::new()
        } else {
            let raw = args.as_object_mut().unwrap().remove("instance");
            match inspection::select(&server.policy, raw.as_ref().and_then(Value::as_str)) {
                Ok(id) => id.to_owned(),
                Err(e) => return Ok(failure(e)),
            }
        };
        let Ok(permit) = server.pending.clone().try_acquire_owned() else {
            return Ok(failure(ToolError("busy")));
        };
        // Keep a session slot for stops when the VM can own active probes.
        if server.policy.observe
            && server.pending.available_permits() == 0
            && (tool.name.starts_with("logs_")
                || tool.name.starts_with("telemetry_")
                || tool.name == "request_timeline")
        {
            return Ok(failure(ToolError("busy")));
        }
        let deadline = Instant::now() + Duration::from_secs(2);
        let cancelled = Arc::new(AtomicBool::new(false));
        let flag = cancelled.clone();
        let mut closed = server.closed.clone();
        // A blocking start may finish after cancellation. Keep its permit until
        // the caller accepts the result or the worker stops the orphaned probe.
        let (send, result_rx) = tokio::sync::oneshot::channel();
        let (accept, accepted) = std::sync::mpsc::channel::<()>();
        tokio::task::spawn_blocking(move || {
            let _permit = permit;
            let tool = &server.registry[index];
            let result = server.with_context(&id, deadline, flag, |ctx| tool.call(args, ctx));
            let orphan = match tool.name {
                "observe_start" => Some(("observe_stop", "observation_id")),
                "trace_start" => Some(("trace_stop", "trace_id")),
                _ => None,
            }
            .and_then(|(stop, key)| {
                Some((
                    stop,
                    result.as_ref().ok()?["data"][key].as_str()?.to_owned(),
                ))
            });
            let _ = send.send(result);
            if let Some((stop, handle)) = orphan
                && accepted.recv().is_err()
            {
                server.with_context(&id, Instant::now() + SHUTDOWN, Default::default(), |ctx| {
                    let _ = super::active::run(stop, json!({"id":handle}), ctx);
                });
            }
        });
        let result = tokio::select! {
            r = result_rx => {let _=accept.send(());r.unwrap_or(Err(ToolError("internal")))},
            _ = context.ct.cancelled() => Err(ToolError("cancelled")),
            _ = async {
                let _ = closed.wait_for(|v| *v).await;
                // Allow fast, in-flight tool replies to drain on stdin EOF.
                tokio::time::sleep(Duration::from_millis(50)).await;
            } => Err(IO_ERROR),
            _ = tokio::time::sleep_until(deadline.into()) => Err(ToolError("timeout")),
        };
        cancelled.store(true, Ordering::Relaxed);
        Ok(match result {
            Ok(v) => CallToolResult::structured(v).into(),
            Err(e) => failure(e),
        })
    }
}

async fn serve<R: AsyncRead + Unpin + Send + 'static, W: AsyncWrite + Unpin + Send + 'static>(
    input: R,
    mut out: W,
    policy: Policy,
    registry: Vec<Tool>,
) -> Result<(), ToolError> {
    let (output, mut rx) = mpsc::channel::<Value>(8);
    let writer = tokio::spawn(async move {
        while let Some(value) = rx.recv().await {
            let mut line = serde_json::to_vec(&value).map_err(|_| IO_ERROR)?;
            line.push(b'\n');
            out.write_all(&line).await.map_err(|_| IO_ERROR)?;
            out.flush().await.map_err(|_| IO_ERROR)?;
        }
        Ok(())
    });
    let (closed, signal) = watch::channel(false);
    let transport = Stdio {
        reader: BufReader::new(input),
        line: Vec::with_capacity(LIMIT),
        oversized: false,
        phase: Phase::Initial,
        output,
        closed,
    };
    let server = Arc::new(Server {
        targets: Targets::new(&policy),
        policy,
        registry,
        session: Session::default(),
        pending: Arc::new(Semaphore::new(4)),
        closed: signal,
    });
    if let Ok(service) = rmcp::serve_server(Handler(server.clone()), transport).await {
        let _ = service.waiting().await;
    }
    server.cleanup().await;
    writer.await.map_err(|_| IO_ERROR)?
}
#[cfg(test)]
mod tests {
    use super::*;
    use tokio::io::{AsyncReadExt, duplex};
    fn frame(method: &str, id: Value) -> Value {
        let mut v = json!({"jsonrpc":"2.0","method":method});
        if !id.is_null() {
            v["id"] = id;
        }
        v
    }
    fn initialize() -> String {
        let mut msg = frame("initialize", json!(1));
        msg["params"] = json!({"protocolVersion":"2025-11-25","capabilities":{},"clientInfo":{"name":"test","version":"1"}});
        format!("{msg}\n")
    }
    fn ready() -> String {
        format!(
            "{}{}\n",
            initialize(),
            frame("notifications/initialized", Value::Null)
        )
    }
    fn transcript(input: String) -> Vec<Value> {
        tokio::runtime::Builder::new_current_thread()
            .enable_time()
            .build()
            .unwrap()
            .block_on(async move {
                let (out, mut reader) = duplex(100000);
                serve(
                    std::io::Cursor::new(input.into_bytes()),
                    out,
                    Policy::default(),
                    vec![],
                )
                .await
                .unwrap();
                let mut s = String::new();
                reader.read_to_string(&mut s).await.unwrap();
                s.lines()
                    .map(|line| serde_json::from_str(line).unwrap())
                    .collect()
            })
    }
    #[test]
    fn initialize_then_list() {
        let r = transcript(format!("{}{}\n", ready(), frame("tools/list", json!("l"))));
        assert_eq!(r[0]["result"]["protocolVersion"], "2025-11-25");
        assert_eq!(r[1]["id"], "l");
        assert_eq!(r[1]["result"]["tools"], json!([]));
    }
    #[test]
    fn reject_before_initialized() {
        let r = transcript(format!(
            "{}{}\n",
            initialize(),
            frame("tools/list", json!(2))
        ));
        assert!(r[1]["error"].is_object());
    }
    #[test]
    fn unknown_tool() {
        let mut call = frame("tools/call", json!(42));
        call["params"] = json!({"name":"shell"});
        let r = transcript(format!("{}{call}\n", ready()));
        assert_eq!(r[1]["error"]["code"], -32602);
    }
    #[test]
    fn oversized_line() {
        let r = transcript(format!("{}\n{}", "a".repeat(70000), ready()));
        assert!(r[0]["error"].is_object());
        assert_eq!(r[1]["id"], 1);
    }
    #[test]
    fn malformed_then_valid() {
        let r = transcript(format!("{{\n[]\n{}", ready()));
        assert_eq!(r[0]["error"]["code"], -32700);
        assert_eq!(r[1]["error"]["code"], -32600);
        assert_eq!(r[2]["id"], 1);
    }
    #[test]
    fn notification_has_no_reply() {
        let r = transcript(format!(
            "{}{}\n{}\n",
            ready(),
            frame("notifications/test", Value::Null),
            frame("ping", json!("id"))
        ));
        assert_eq!(r.len(), 2);
        assert_eq!(r[1]["id"], "id");
    }
    #[test]
    fn eof_exits() {
        assert!(transcript(String::new()).is_empty());
    }
    #[tokio::test]
    async fn saturation_does_not_block_ping() {
        let (client, server) = duplex(8192);
        let (input, out) = tokio::io::split(server);
        let tool = Tool::new("runtime_discover", "blocking", &[], |_, _, ctx| {
            while !ctx.cancelled.load(Ordering::Relaxed) && Instant::now() < ctx.deadline {
                std::thread::sleep(Duration::from_millis(1));
            }
            Err(ToolError("cancelled"))
        });
        let task = tokio::spawn(serve(input, out, Policy::default(), vec![tool]));
        let mut client = BufReader::new(client);
        let mut input = ready();
        for id in 2..=6 {
            let mut call = frame("tools/call", json!(id));
            call["params"] = json!({"name":"runtime_discover"});
            input.push_str(&format!("{call}\n"));
        }
        input.push_str(&format!("{}\n", frame("ping", json!("ping"))));
        client.write_all(input.as_bytes()).await.unwrap();
        let mut replies = Vec::new();
        for _ in 0..3 {
            let mut line = String::new();
            tokio::time::timeout(Duration::from_millis(500), client.read_line(&mut line))
                .await
                .unwrap()
                .unwrap();
            replies.push(serde_json::from_str::<Value>(&line).unwrap());
        }
        assert!(replies.iter().any(|r| r["id"] == "ping"));
        assert!(
            replies.iter().any(
                |r| r["result"]["structuredContent"] == json!({"code":"busy","retryable":true})
            )
        );
        client.shutdown().await.unwrap();
        task.await.unwrap().unwrap();
    }
    #[tokio::test]
    async fn cancel_and_disconnect() {
        for cancel in [true, false] {
            let (mut client, server) = duplex(8192);
            let (input, out) = tokio::io::split(server);
            let tool = Tool::new("runtime_discover", "blocking", &[], |_, _, ctx| {
                while !ctx.cancelled.load(Ordering::Relaxed) && Instant::now() < ctx.deadline {
                    std::thread::sleep(Duration::from_millis(1));
                }
                Err(ToolError("cancelled"))
            });
            let task = tokio::spawn(serve(input, out, Policy::default(), vec![tool]));
            let mut call = frame("tools/call", json!(2));
            call["params"] = json!({"name":"runtime_discover"});
            client
                .write_all(format!("{}{call}\n", ready()).as_bytes())
                .await
                .unwrap();
            tokio::time::sleep(Duration::from_millis(25)).await;
            if cancel {
                let mut n = frame("notifications/cancelled", Value::Null);
                n["params"] = json!({"requestId":2});
                client.write_all(format!("{n}\n").as_bytes()).await.unwrap();
            }
            client.shutdown().await.unwrap();
            tokio::time::timeout(Duration::from_millis(500), task)
                .await
                .unwrap()
                .unwrap()
                .unwrap();
        }
    }
}
