//! Native MCP communication server backed by the shared phonebook / directory.
//!
//! Exposes the toolkit's peer-communication tools over standard MCP (`2025-11-25`
//! and `2025-06-18` for OpenBot/Codex/OpenCode native MCP clients) over either:
//! - stdio: `oc-toolkit mcp-serve --state DIR [--from DEFAULT_SENDER] [--directory-url URL]`
//! - authenticated loopback Streamable HTTP (`/mcp`):
//!   `oc-toolkit mcp-http --state DIR --port N [--from DEFAULT_SENDER] [--directory-url URL]`
//!
//! Tools exposed:
//! - `peers_list`: list registered peers (redacted capability metadata only; no credentials or host paths)
//! - `peer_resolve`: resolve one peer by exact name, registration ID, or session ID
//! - `peer_send`: send one durable, idempotent message to a named peer
//! - `peer_receive`: read incoming relay messages for a named participant (defaults to `--from` if configured)
//! - `peer_reply`: send a correlated reply to an observed incoming message by `--parent` messageId
//! - `message_reconcile`: inspect durable receipt state by messageId without resending
//!
//! Credentials stay strictly on the owning side. Responses never expose owning-side
//! credential references (`passwordEnv`, `tokenEnv`, `sessionFile`, `automationDir`).
use crate::{Result, coord::no_links, directory, phonebook, providers, receive, relay};
use axum::{
    Router,
    body::to_bytes,
    extract::{Request, State},
    http::{HeaderMap, Method, StatusCode},
    response::{IntoResponse, Response},
    routing::{any, get},
};
use serde_json::{Value, json};
use std::{
    collections::HashMap,
    io::{BufRead, Read, Write},
    path::{Path, PathBuf},
    sync::{Arc, Mutex},
    time::{Duration, Instant},
};
use subtle::ConstantTimeEq;
use zeroize::Zeroizing;

pub const MCP_TOKEN_ENV: &str = "OC_TOOLKIT_MCP_TOKEN";
const SUPPORTED_VERSIONS: [&str; 2] = ["2025-11-25", "2025-06-18"];

enum Backend {
    Local(PathBuf),
    Remote { url: String, token_env: String },
}

pub struct McpApp {
    backend: Backend,
    default_from: Option<String>,
}

impl McpApp {
    pub fn open(
        state: &Path,
        default_from: Option<String>,
        directory_url: Option<&str>,
        token_env: Option<&str>,
    ) -> Result<Self> {
        let state = std::path::absolute(state).map_err(|_| "invalid state directory")?;
        no_links(&state)?;
        let backend = match directory::configured_url(directory_url, &state)? {
            Some((url, def_tok)) => {
                let env_name = token_env.unwrap_or(&def_tok).to_owned();
                // Validate connectivity config eagerly (checks URL + env presence).
                let _ = directory::RemoteClient::connect(&url, &env_name)?;
                Backend::Remote {
                    url,
                    token_env: env_name,
                }
            }
            None => Backend::Local(state),
        };
        Ok(Self {
            backend,
            default_from: default_from.filter(|s| !s.trim().is_empty()),
        })
    }

    fn tools_def(&self) -> Vec<Value> {
        let from_hint = match &self.default_from {
            Some(f) => format!(" Optional; defaults to configured participant '{f}'."),
            None => " Registered sender label or ID (optional for one-way notices, required for replies).".into(),
        };
        vec![
            json!({
                "name": "peers_list",
                "description": "List peers registered in the shared coordination phonebook/directory. Returns only names, IDs, tools, sessions and capabilities (no credentials or host paths).",
                "inputSchema": {
                    "type": "object",
                    "additionalProperties": false,
                    "properties": {
                        "query": { "type": "string", "description": "Optional exact label, registration ID, or session ID filter." }
                    }
                },
                "annotations": { "readOnlyHint": true, "destructiveHint": false, "idempotentHint": true }
            }),
            json!({
                "name": "peer_resolve",
                "description": "Resolve one peer by exact name, registration ID, or native session ID.",
                "inputSchema": {
                    "type": "object",
                    "additionalProperties": false,
                    "required": ["to"],
                    "properties": {
                        "to": { "type": "string", "minLength": 1, "maxLength": 256, "description": "Exact peer label, registration ID, or session ID." }
                    }
                },
                "annotations": { "readOnlyHint": true, "destructiveHint": false, "idempotentHint": true }
            }),
            json!({
                "name": "peer_send",
                "description": "Send one bounded, durable, idempotent message to a named peer in the shared phonebook/directory. Admission is not a reply or task completion.",
                "inputSchema": {
                    "type": "object",
                    "additionalProperties": false,
                    "required": ["to", "text"],
                    "properties": {
                        "to": { "type": "string", "minLength": 1, "maxLength": 256, "description": "Exact recipient peer name or registration ID." },
                        "text": { "type": "string", "minLength": 1, "maxLength": 65536, "description": "Message body." },
                        "from": { "type": "string", "maxLength": 256, "description": format!("Sender name for reply routing.{from_hint}") },
                        "id": { "type": "string", "maxLength": 96, "description": "Optional stable idempotency message ID. Reuse on uncertainty; never invent a new ID to retry." },
                        "parent": { "type": "string", "maxLength": 96, "description": "Optional parent message ID when continuing a thread." },
                        "root": { "type": "string", "maxLength": 96, "description": "Optional correlation root ID." },
                        "quiet": { "type": "boolean", "description": "Deliver as quiet context when supported (default false)." }
                    }
                },
                "annotations": { "readOnlyHint": false, "destructiveHint": false, "idempotentHint": true }
            }),
            json!({
                "name": "peer_receive",
                "description": "Read incoming relay messages observed for a registered participant.",
                "inputSchema": {
                    "type": "object",
                    "additionalProperties": false,
                    "properties": {
                        "to": { "type": "string", "maxLength": 256, "description": format!("Participant to inspect.{from_hint}") }
                    }
                },
                "annotations": { "readOnlyHint": true, "destructiveHint": false, "idempotentHint": true }
            }),
            json!({
                "name": "peer_reply",
                "description": "Reply to a previously received message using its verified saved return route and correlation ID.",
                "inputSchema": {
                    "type": "object",
                    "additionalProperties": false,
                    "required": ["parent", "text"],
                    "properties": {
                        "parent": { "type": "string", "minLength": 1, "maxLength": 96, "description": "Incoming messageId being answered." },
                        "text": { "type": "string", "minLength": 1, "maxLength": 65536, "description": "Reply body." },
                        "from": { "type": "string", "maxLength": 256, "description": format!("Replying participant name.{from_hint}") },
                        "id": { "type": "string", "maxLength": 96, "description": "Optional stable idempotency message ID." },
                        "quiet": { "type": "boolean", "description": "Deliver as quiet context when supported (default false)." }
                    }
                },
                "annotations": { "readOnlyHint": false, "destructiveHint": false, "idempotentHint": true }
            }),
            json!({
                "name": "message_reconcile",
                "description": "Inspect the durable receipt state for an existing messageId without sending again.",
                "inputSchema": {
                    "type": "object",
                    "additionalProperties": false,
                    "required": ["id"],
                    "properties": {
                        "id": { "type": "string", "minLength": 1, "maxLength": 96, "description": "Message ID to reconcile." }
                    }
                },
                "annotations": { "readOnlyHint": true, "destructiveHint": false, "idempotentHint": true }
            }),
        ]
    }

    fn only_keys(v: &Value, allowed: &[&str]) -> Result<()> {
        if !v
            .as_object()
            .is_some_and(|o| o.keys().all(|k| allowed.contains(&k.as_str())))
        {
            return Err("unexpected tool argument".into());
        }
        Ok(())
    }

    fn str_opt<'a>(v: &'a Value, k: &str) -> Result<Option<&'a str>> {
        match v.get(k) {
            None | Some(Value::Null) => Ok(None),
            Some(Value::String(s)) => Ok(Some(s.as_str())),
            _ => Err(format!("{k} must be a string")),
        }
    }

    fn str_req<'a>(v: &'a Value, k: &str) -> Result<&'a str> {
        Self::str_opt(v, k)?
            .filter(|s| !s.trim().is_empty())
            .ok_or_else(|| format!("{k} is required"))
    }

    fn bool_opt(v: &Value, k: &str) -> Result<bool> {
        match v.get(k) {
            None | Some(Value::Null) => Ok(false),
            Some(Value::Bool(b)) => Ok(*b),
            _ => Err(format!("{k} must be a boolean")),
        }
    }

    fn call_tool(&self, name: &str, args: &Value) -> Result<Value> {
        match name {
            "peers_list" => {
                Self::only_keys(args, &["query"])?;
                let q = Self::str_opt(args, "query")?;
                let rows = match &self.backend {
                    Backend::Local(st) => {
                        let mut list = phonebook::rows(st)?;
                        if let Some(k) = q.filter(|s| !s.is_empty()) {
                            list.retain(|r| {
                                r["id"] == k || r["label"] == k || r["address"]["session"] == k
                            });
                        }
                        Value::Array(list.iter().map(directory::redact_participant).collect())
                    }
                    Backend::Remote { url, token_env } => {
                        directory::RemoteClient::connect(url, token_env)?.list(q)?
                    }
                };
                Ok(json!({"peers": rows}))
            }
            "peer_resolve" => {
                Self::only_keys(args, &["to"])?;
                let to = Self::str_req(args, "to")?;
                match &self.backend {
                    Backend::Local(st) => {
                        let book = phonebook::load(st)?;
                        let addr = phonebook::resolve(&book, to)?;
                        let rows = phonebook::rows(st)?;
                        let row = rows
                            .iter()
                            .find(|r| r["address"] == json!(addr))
                            .ok_or("participant missing")?;
                        Ok(directory::redact_participant(row))
                    }
                    Backend::Remote { url, token_env } => {
                        directory::RemoteClient::connect(url, token_env)?.resolve(to)
                    }
                }
            }
            "peer_send" => {
                Self::only_keys(
                    args,
                    &["to", "text", "from", "id", "parent", "root", "quiet"],
                )?;
                let to = Self::str_req(args, "to")?;
                let text = Self::str_req(args, "text")?;
                let from = Self::str_opt(args, "from")?
                    .filter(|s| !s.trim().is_empty())
                    .or(self.default_from.as_deref())
                    .unwrap_or("");
                let id = match Self::str_opt(args, "id")?.filter(|s| !s.is_empty()) {
                    Some(s) => s.to_owned(),
                    None => relay::random_id()?,
                };
                let parent = Self::str_opt(args, "parent")?.unwrap_or("");
                let root = Self::str_opt(args, "root")?.unwrap_or("");
                let quiet = Self::bool_opt(args, "quiet")?;
                match &self.backend {
                    Backend::Local(st) => {
                        let book = phonebook::load(st)?;
                        let dest = phonebook::resolve(&book, to)?;
                        let src = if from.is_empty() {
                            None
                        } else {
                            Some(phonebook::resolve(&book, from)?)
                        };
                        let res = relay::send(
                            st,
                            dest,
                            &relay::Message {
                                id: &id,
                                text,
                                from,
                                from_address: src,
                                parent,
                                root,
                                quiet,
                                wake: false,
                            },
                        )?;
                        Ok(directory::redact_receipt_public(res))
                    }
                    Backend::Remote { url, token_env } => {
                        directory::RemoteClient::connect(url, token_env)?.send(json!({
                            "to": to,
                            "from": from,
                            "id": id,
                            "parent": parent,
                            "root": root,
                            "text": text,
                            "quiet": quiet,
                            "wake": false,
                        }))
                    }
                }
            }
            "peer_receive" => {
                Self::only_keys(args, &["to"])?;
                let to = Self::str_opt(args, "to")?
                    .filter(|s| !s.trim().is_empty())
                    .or(self.default_from.as_deref())
                    .ok_or("to is required (or start mcp-serve/mcp-http with --from NAME)")?;
                let rows = match &self.backend {
                    Backend::Local(st) => {
                        let book = phonebook::load(st)?;
                        let dest = phonebook::resolve(&book, to)?;
                        let raw = receive::receive(st, dest)?;
                        Value::Array(
                            raw.as_array()
                                .into_iter()
                                .flatten()
                                .cloned()
                                .map(directory::redact_receipt_public)
                                .collect(),
                        )
                    }
                    Backend::Remote { url, token_env } => {
                        directory::RemoteClient::connect(url, token_env)?.receive(to)?
                    }
                };
                Ok(json!({"messages": rows}))
            }
            "peer_reply" => {
                Self::only_keys(args, &["parent", "text", "from", "id", "quiet"])?;
                let parent = Self::str_req(args, "parent")?;
                let text = Self::str_req(args, "text")?;
                let from = Self::str_opt(args, "from")?
                    .filter(|s| !s.trim().is_empty())
                    .or(self.default_from.as_deref())
                    .ok_or("from is required (or start mcp-serve/mcp-http with --from NAME)")?;
                let id = match Self::str_opt(args, "id")?.filter(|s| !s.is_empty()) {
                    Some(s) => s.to_owned(),
                    None => relay::random_id()?,
                };
                let quiet = Self::bool_opt(args, "quiet")?;
                match &self.backend {
                    Backend::Local(st) => {
                        let book = phonebook::load(st)?;
                        let src = phonebook::resolve(&book, from)?;
                        let rows = receive::receive(st, src)?;
                        let mut matches: Vec<Value> = rows
                            .as_array()
                            .into_iter()
                            .flatten()
                            .filter(|r| r["messageId"] == parent)
                            .cloned()
                            .collect();
                        if matches.len() != 1 {
                            return Err("no unique incoming message matches parent".into());
                        }
                        let rec = matches.pop().unwrap();
                        let dest: crate::Address =
                            serde_json::from_value(rec["replyTo"].clone())
                                .map_err(|_| "incoming message has no saved replyTo address")?;
                        if !book.iter().any(|p| p.address == dest) {
                            return Err("return address is not registered; no submission".into());
                        }
                        let root = rec["correlationId"]
                            .as_str()
                            .filter(|s| !s.is_empty())
                            .unwrap_or(parent);
                        let res = relay::send(
                            st,
                            &dest,
                            &relay::Message {
                                id: &id,
                                text,
                                from,
                                from_address: Some(src),
                                parent,
                                root,
                                quiet,
                                wake: false,
                            },
                        )?;
                        Ok(directory::redact_receipt_public(res))
                    }
                    Backend::Remote { url, token_env } => {
                        directory::RemoteClient::connect(url, token_env)?.reply(json!({
                            "from": from,
                            "parent": parent,
                            "id": id,
                            "text": text,
                            "quiet": quiet,
                            "wake": false,
                        }))
                    }
                }
            }
            "message_reconcile" => {
                Self::only_keys(args, &["id"])?;
                let id = Self::str_req(args, "id")?;
                match &self.backend {
                    Backend::Local(st) => {
                        Ok(directory::redact_receipt_public(relay::lookup(st, id)?))
                    }
                    Backend::Remote { url, token_env } => {
                        directory::RemoteClient::connect(url, token_env)?.reconcile(id)
                    }
                }
            }
            _ => Err(format!("unknown tool: {name}")),
        }
    }
}

#[derive(Default)]
struct Conn {
    version: Option<&'static str>,
    initialized: bool,
}

fn rpc_err(id: &Value, code: i32, msg: &str) -> Value {
    json!({"jsonrpc": "2.0", "id": id, "error": {"code": code, "message": msg}})
}

impl Conn {
    fn handle(&mut self, app: &McpApp, msg: &Value) -> Option<Value> {
        if !msg.is_object() || msg["jsonrpc"] != "2.0" {
            return Some(rpc_err(
                &Value::Null,
                -32600,
                "Expected JSON-RPC 2.0 object",
            ));
        }
        let id = &msg["id"];
        let method = msg["method"].as_str().unwrap_or("");
        let params = &msg["params"];
        if id.is_null() {
            if method == "notifications/initialized" && self.version.is_some() {
                self.initialized = true;
            }
            return None;
        }
        match method {
            "initialize" => {
                let req_v = params["protocolVersion"].as_str().unwrap_or("");
                let selected = SUPPORTED_VERSIONS
                    .iter()
                    .copied()
                    .find(|v| *v == req_v)
                    .unwrap_or(SUPPORTED_VERSIONS[0]);
                self.version = Some(selected);
                Some(json!({
                    "jsonrpc": "2.0",
                    "id": id,
                    "result": {
                        "protocolVersion": selected,
                        "capabilities": { "tools": { "listChanged": false } },
                        "serverInfo": { "name": "oc-toolkit-mcp", "version": env!("CARGO_PKG_VERSION") },
                        "instructions": "Use peers_list or peer_resolve to discover named peers in the shared phonebook/directory, peer_send to send bounded idempotent messages, peer_receive/peer_reply for correlated returns, and message_reconcile on uncertainty without resending under a new ID."
                    }
                }))
            }
            "ping" => Some(json!({"jsonrpc": "2.0", "id": id, "result": {}})),
            "tools/list" => Some(json!({
                "jsonrpc": "2.0",
                "id": id,
                "result": { "tools": app.tools_def() }
            })),
            "tools/call" => {
                let name = params["name"].as_str().unwrap_or("");
                let empty = json!({});
                let args = params.get("arguments").unwrap_or(&empty);
                let out = match app.call_tool(name, args) {
                    Ok(v) => {
                        let is_err = v["state"]
                            .as_str()
                            .is_some_and(|s| matches!(s, "refused" | "rejected"));
                        json!({
                            "content": [{ "type": "text", "text": v.to_string() }],
                            "structuredContent": v,
                            "isError": is_err
                        })
                    }
                    Err(e) => json!({
                        "content": [{ "type": "text", "text": e }],
                        "isError": true
                    }),
                };
                Some(json!({"jsonrpc": "2.0", "id": id, "result": out}))
            }
            "resources/list" => {
                Some(json!({"jsonrpc": "2.0", "id": id, "result": {"resources": []}}))
            }
            "prompts/list" => Some(json!({"jsonrpc": "2.0", "id": id, "result": {"prompts": []}})),
            _ => Some(rpc_err(id, -32601, "Unsupported MCP method")),
        }
    }
}

pub fn serve_stdio(app: McpApp) -> Result<()> {
    let mut conn = Conn::default();
    let mut input = std::io::stdin().lock();
    let mut out = std::io::stdout().lock();
    loop {
        let mut line = String::new();
        let n = (&mut input)
            .take(1_048_577)
            .read_line(&mut line)
            .map_err(|_| "unreadable MCP frame")?;
        if n == 0 {
            return Ok(());
        }
        if n > 1_048_576 {
            return Err("oversized MCP frame".into());
        }
        if line.trim().is_empty() {
            continue;
        }
        let reply = match serde_json::from_str::<Value>(&line) {
            Ok(v) => conn.handle(&app, &v),
            Err(_) => Some(rpc_err(&Value::Null, -32700, "Parse error")),
        };
        if let Some(v) = reply {
            writeln!(out, "{v}")
                .and_then(|_| out.flush())
                .map_err(|_| "MCP stdio disconnected")?;
        }
    }
}

type McpSessions = Mutex<HashMap<String, (Arc<Mutex<Conn>>, Instant)>>;

struct HttpState {
    app: McpApp,
    auth: Zeroizing<String>,
    sessions: McpSessions,
    capacity: tokio::sync::Semaphore,
}

fn header<'a>(h: &'a HeaderMap, k: &str) -> std::result::Result<Option<&'a str>, StatusCode> {
    let mut it = h.get_all(k).iter();
    let v = it
        .next()
        .map(|x| x.to_str().map_err(|_| StatusCode::BAD_REQUEST))
        .transpose()?;
    if it.next().is_some() {
        return Err(StatusCode::BAD_REQUEST);
    }
    Ok(v)
}

async fn handle_http(
    State(st): State<Arc<HttpState>>,
    req: Request,
) -> std::result::Result<Response, StatusCode> {
    let h = req.headers();
    if h.contains_key("origin") {
        return Err(StatusCode::FORBIDDEN);
    }
    if !bool::from(
        header(h, "authorization")?
            .unwrap_or("")
            .as_bytes()
            .ct_eq(st.auth.as_bytes()),
    ) {
        return Err(StatusCode::UNAUTHORIZED);
    }
    let sid = header(h, "mcp-session-id")?.map(str::to_owned);
    if req.method() == Method::DELETE {
        if let Some(s) = &sid {
            let mut map = st
                .sessions
                .lock()
                .map_err(|_| StatusCode::INTERNAL_SERVER_ERROR)?;
            map.remove(s);
            return Ok(StatusCode::NO_CONTENT.into_response());
        }
        return Err(StatusCode::BAD_REQUEST);
    }
    if req.method() != Method::POST {
        return Err(StatusCode::METHOD_NOT_ALLOWED);
    }
    let _permit = st
        .capacity
        .try_acquire()
        .map_err(|_| StatusCode::SERVICE_UNAVAILABLE)?;
    let bytes = tokio::time::timeout(
        Duration::from_secs(30),
        to_bytes(req.into_body(), 1_048_576),
    )
    .await
    .map_err(|_| StatusCode::REQUEST_TIMEOUT)?
    .map_err(|_| StatusCode::PAYLOAD_TOO_LARGE)?;
    let msg: Value = match serde_json::from_slice(&bytes) {
        Ok(v) => v,
        Err(_) => {
            return Ok((
                StatusCode::OK,
                [("content-type", "application/json")],
                rpc_err(&Value::Null, -32700, "Parse error").to_string(),
            )
                .into_response());
        }
    };
    let conn = if let Some(s) = &sid {
        let mut map = st
            .sessions
            .lock()
            .map_err(|_| StatusCode::INTERNAL_SERVER_ERROR)?;
        map.retain(|_, (_, exp)| *exp > Instant::now());
        map.get(s).ok_or(StatusCode::NOT_FOUND)?.0.clone()
    } else {
        Arc::new(Mutex::new(Conn::default()))
    };
    let is_init = msg["method"] == "initialize";
    let st2 = st.clone();
    let conn2 = conn.clone();
    let res = tokio::task::spawn_blocking(move || {
        conn2.lock().map_err(|_| ()).map(|mut c| {
            let out = c.handle(&st2.app, &msg);
            let ver = c.version.unwrap_or(SUPPORTED_VERSIONS[0]);
            (out, ver)
        })
    })
    .await
    .map_err(|_| StatusCode::INTERNAL_SERVER_ERROR)?
    .map_err(|_| StatusCode::INTERNAL_SERVER_ERROR)?;
    let (reply, version) = res;
    let out_sid =
        if is_init && sid.is_none() && reply.as_ref().is_some_and(|r| r["error"].is_null()) {
            let mut map = st
                .sessions
                .lock()
                .map_err(|_| StatusCode::INTERNAL_SERVER_ERROR)?;
            map.retain(|_, (_, exp)| *exp > Instant::now());
            if map.len() >= 128 {
                return Err(StatusCode::SERVICE_UNAVAILABLE);
            }
            let new_id = format!(
                "mcp_{}",
                relay::random_id().map_err(|_| StatusCode::INTERNAL_SERVER_ERROR)?
            );
            map.insert(
                new_id.clone(),
                (conn, Instant::now() + Duration::from_secs(1800)),
            );
            Some(new_id)
        } else {
            sid
        };
    let mut resp = match reply {
        Some(v) => ([("content-type", "application/json")], v.to_string()).into_response(),
        None => StatusCode::ACCEPTED.into_response(),
    };
    resp.headers_mut()
        .insert("mcp-protocol-version", version.parse().unwrap());
    if let Some(s) = out_sid {
        resp.headers_mut()
            .insert("mcp-session-id", s.parse().unwrap());
    }
    Ok(resp)
}

pub fn serve_http(app: McpApp, port: u16) -> Result<()> {
    let token = Zeroizing::new(providers::secret(MCP_TOKEN_ENV)?);
    if token.len() < 16 || token.chars().any(char::is_control) {
        return Err("select a valid MCP bearer in OC_TOOLKIT_MCP_TOKEN".into());
    }
    let state = Arc::new(HttpState {
        app,
        auth: Zeroizing::new(format!("Bearer {}", token.as_str())),
        sessions: Mutex::default(),
        capacity: tokio::sync::Semaphore::new(16),
    });
    tokio::runtime::Builder::new_multi_thread()
        .worker_threads(2)
        .enable_all()
        .build()
        .map_err(|_| "MCP HTTP runtime unavailable")?
        .block_on(async {
            let l = tokio::net::TcpListener::bind(("127.0.0.1", port))
                .await
                .map_err(|_| "MCP port unavailable")?;
            let addr = l.local_addr().map_err(|_| "MCP address unavailable")?;
            let router = Router::new()
                .route(
                    "/health",
                    get(|| async { ([("content-type", "application/json")], "{\"ok\":true}") }),
                )
                .route("/mcp", any(handle_http))
                .with_state(state);
            println!(
                "{}",
                json!({"listen": format!("http://{addr}/mcp"), "port": addr.port()})
            );
            std::io::stdout()
                .flush()
                .map_err(|_| "cannot report MCP address")?;
            axum::serve(l, router)
                .await
                .map_err(|_| "MCP listener failed".into())
        })
}
