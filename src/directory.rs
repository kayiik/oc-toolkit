//! Shared coordination-group directory and owning-side router.
//!
//! One configured directory URL (`--directory-url` or `OC_TOOLKIT_DIRECTORY_URL`)
//! lets participant B register once on B's owning host/group and lets participant
//! A on a fresh host resolve B by name, submit into B's exact existing native
//! conversation, and receive B's correlated reply—without copying B's credentials
//! onto A or maintaining duplicate address books on every host.
//!
//! All native execution credentials remain on the owning side that serves the
//! directory/router. Outbound sends and receipt lookups reuse `phonebook`,
//! `relay`, `receive`, and `providers` directly.
use crate::{Address, Result, binding, coord::no_links, phonebook, providers, receive, relay};
use axum::{
    Router,
    body::to_bytes,
    extract::{Path as AxumPath, Request, State},
    http::{HeaderMap, StatusCode},
    response::{IntoResponse, Response},
    routing::{get, post},
};
use reqwest::{Url, blocking::Client, redirect::Policy};
use serde_json::{Value, json};
use std::{
    env,
    io::{Read, Write},
    net::IpAddr,
    path::{Path, PathBuf},
    sync::Arc,
    time::Duration,
};
use subtle::ConstantTimeEq;
use zeroize::Zeroizing;

pub const URL_ENV: &str = "OC_TOOLKIT_DIRECTORY_URL";
pub const TOKEN_ENV: &str = "OC_TOOLKIT_DIRECTORY_TOKEN";

/// Public projection of a registered participant: exposes stable ID, label,
/// tool, session identifier, adapter binding, and non-secret capability
/// metadata. Never leaks owning-side credential references (`passwordEnv`,
/// `tokenEnv`, `sessionFile`, `automationDir`, `remoteAuthTokenEnv`) or local
/// filesystem paths to remote directory clients.
pub fn redact_participant(row: &Value) -> Value {
    let tool = row["address"]["tool"].as_str().unwrap_or("");
    let session = row["address"]["session"].as_str().unwrap_or("");
    let adapter = serde_json::from_value::<Address>(row["address"].clone())
        .map(|a| binding(&a))
        .unwrap_or("unsupported");
    let mut cap = json!({
        "send": adapter.starts_with("rust-"),
        "receive": matches!(adapter, "rust-opencode" | "rust-mailbox" | "rust-openbot-team" | "rust-codex"),
        "deliveryStatus": adapter == "rust-openbot-local",
        "nativeContextRequired": adapter == "native-context-required",
    });
    if let Some(kind) = row["address"]["route"]["kind"].as_str() {
        cap["kind"] = kind.into();
    }
    if let Some(transport) = row["address"]["route"]["transport"].as_str() {
        cap["transport"] = transport.into();
    }
    if let Some(server_id) = row["address"]["route"]["serverId"].as_str() {
        cap["serverId"] = server_id.into();
    }
    json!({
        "id": row["id"],
        "label": row["label"],
        "tool": tool,
        "session": session,
        "adapter": adapter,
        "capabilities": cap,
        "lastSeen": row["lastSeen"],
    })
}

pub(crate) fn redact_receipt_public(v: Value) -> Value {
    redact_receipt(v)
}

/// Remove owning-side route fields from an outgoing/incoming receipt returned
/// over the network so remote callers receive capability-based receipts without
/// seeing credential references or host-private paths.
fn redact_receipt(mut v: Value) -> Value {
    if let Some(obj) = v.as_object_mut() {
        if let Some(t) = obj.get("target").cloned()
            && let Ok(a) = serde_json::from_value::<Address>(t)
        {
            obj.insert(
                "target".into(),
                json!({"tool": a.tool, "session": a.session, "adapter": binding(&a)}),
            );
        }
        if let Some(s) = obj.get_mut("sender").and_then(Value::as_object_mut)
            && let Some(addr) = s.get("address").cloned()
            && let Ok(a) = serde_json::from_value::<Address>(addr)
        {
            s.insert(
                "address".into(),
                json!({"tool": a.tool, "session": a.session, "adapter": binding(&a)}),
            );
        }
        if let Some(rt) = obj.get("replyTo").cloned()
            && !rt.is_null()
            && let Ok(a) = serde_json::from_value::<Address>(rt)
        {
            obj.insert(
                "replyTo".into(),
                json!({"tool": a.tool, "session": a.session, "adapter": binding(&a)}),
            );
        }
        obj.remove("receipt");
    }
    v
}

/// Resolve a configured directory URL from `--directory-url`, environment, or
/// `<state>/directory.json` (if saved via `directory-use`).
pub fn configured_url(opt_url: Option<&str>, state: &Path) -> Result<Option<(String, String)>> {
    if let Some(u) = opt_url.filter(|s| !s.trim().is_empty()) {
        return Ok(Some((u.trim().to_owned(), TOKEN_ENV.to_owned())));
    }
    if let Ok(u) = env::var(URL_ENV)
        && !u.trim().is_empty()
    {
        return Ok(Some((u.trim().to_owned(), TOKEN_ENV.to_owned())));
    }
    let cfg_path = state.join("directory.json");
    if cfg_path.exists() {
        no_links(&cfg_path)?;
        let v: Value = serde_json::from_slice(
            &std::fs::read(&cfg_path).map_err(|_| "cannot read directory config")?,
        )
        .map_err(|_| "invalid directory config")?;
        if v["schemaVersion"] != 1 {
            return Err("unsupported directory config version".into());
        }
        let u = v["url"]
            .as_str()
            .filter(|s| !s.trim().is_empty())
            .ok_or("directory config missing url")?;
        let tok_env = v["tokenEnv"]
            .as_str()
            .filter(|s| !s.is_empty())
            .unwrap_or(TOKEN_ENV);
        return Ok(Some((u.to_owned(), tok_env.to_owned())));
    }
    Ok(None)
}

pub fn save_config(state: &Path, url: &str, token_env: &str) -> Result<Value> {
    let parsed = validate_url(url)?;
    if token_env.is_empty()
        || token_env.len() > 128
        || !token_env
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || b == b'_')
    {
        return Err("invalid directory tokenEnv reference".into());
    }
    no_links(state)?;
    std::fs::create_dir_all(state).map_err(|_| "cannot create state directory")?;
    let cfg = json!({
        "schemaVersion": 1,
        "url": parsed.as_str().trim_end_matches('/'),
        "tokenEnv": token_env,
    });
    relay::save(&state.join("directory.json"), &cfg)?;
    Ok(cfg)
}

fn validate_url(raw: &str) -> Result<Url> {
    let u = Url::parse(raw).map_err(|_| "invalid directory URL")?;
    if !matches!(u.scheme(), "http" | "https")
        || !u.username().is_empty()
        || u.password().is_some()
        || u.query().is_some()
        || u.fragment().is_some()
    {
        return Err("directory URL must be a clean http(s) origin".into());
    }
    let host = u.host_str().unwrap_or("").trim_matches(['[', ']']);
    let loopback = host.eq_ignore_ascii_case("localhost")
        || host.parse::<IpAddr>().is_ok_and(|ip| ip.is_loopback());
    if u.scheme() == "http" && !loopback {
        return Err("non-loopback directory requires HTTPS".into());
    }
    Ok(u)
}

pub struct RemoteClient {
    base: Url,
    client: Client,
    token: Zeroizing<String>,
}

impl RemoteClient {
    pub fn connect(raw_url: &str, token_env: &str) -> Result<Self> {
        let base = validate_url(raw_url)?;
        let token = Zeroizing::new(providers::secret(token_env)?);
        if token.len() < 16 || token.chars().any(char::is_control) {
            return Err("invalid directory bearer token".into());
        }
        let client = Client::builder()
            .no_proxy()
            .redirect(Policy::none())
            .retry(reqwest::retry::never())
            .timeout(Duration::from_secs(60))
            .build()
            .map_err(|_| "directory HTTP client unavailable")?;
        Ok(Self {
            base,
            client,
            token,
        })
    }

    fn call(&self, method: reqwest::Method, path: &str, body: Option<Value>) -> Result<Value> {
        let mut u = self.base.clone();
        let prefix = self.base.path().trim_end_matches('/');
        u.set_path(&format!("{prefix}{path}"));
        let mut req = self
            .client
            .request(method, u)
            .bearer_auth(self.token.as_str());
        if let Some(b) = body {
            req = req.json(&b);
        }
        let resp = req.send().map_err(|_| "directory router unreachable")?;
        let status = resp.status();
        let mut bytes = Vec::new();
        resp.take(4 * 1024 * 1024 + 1)
            .read_to_end(&mut bytes)
            .map_err(|_| "incomplete directory response")?;
        if bytes.len() > 4 * 1024 * 1024 {
            return Err("directory response too large".into());
        }
        let parsed: Value = serde_json::from_slice(&bytes)
            .unwrap_or_else(|_| json!({"error": format!("directory HTTP {}", status.as_u16())}));
        if !status.is_success() {
            let msg = parsed["error"]
                .as_str()
                .unwrap_or("directory request failed");
            return Err(format!("directory HTTP {}: {msg}", status.as_u16()));
        }
        Ok(parsed)
    }

    pub fn list(&self, filter: Option<&str>) -> Result<Value> {
        let mut u = self.base.clone();
        let prefix = self.base.path().trim_end_matches('/');
        u.set_path(&format!("{prefix}/v1/participants"));
        if let Some(q) = filter.filter(|s| !s.is_empty()) {
            u.query_pairs_mut().append_pair("q", q);
        }
        let resp = self
            .client
            .get(u)
            .bearer_auth(self.token.as_str())
            .send()
            .map_err(|_| "directory router unreachable")?;
        let status = resp.status();
        let mut bytes = Vec::new();
        resp.take(4 * 1024 * 1024 + 1)
            .read_to_end(&mut bytes)
            .map_err(|_| "incomplete directory response")?;
        let parsed: Value = serde_json::from_slice(&bytes)
            .unwrap_or_else(|_| json!({"error": format!("directory HTTP {}", status.as_u16())}));
        if !status.is_success() {
            return Err(format!(
                "directory HTTP {}: {}",
                status.as_u16(),
                parsed["error"].as_str().unwrap_or("request failed")
            ));
        }
        Ok(parsed)
    }

    pub fn resolve(&self, selector: &str) -> Result<Value> {
        self.call(
            reqwest::Method::POST,
            "/v1/resolve",
            Some(json!({"selector": selector})),
        )
    }

    pub fn announce(&self, label: &str, address: &Address) -> Result<Value> {
        self.call(
            reqwest::Method::POST,
            "/v1/participants",
            Some(json!({"label": label, "address": address})),
        )
    }

    pub fn forget(&self, selector: &str) -> Result<Value> {
        self.call(
            reqwest::Method::POST,
            "/v1/participants/forget",
            Some(json!({"selector": selector})),
        )
    }

    pub fn send(&self, payload: Value) -> Result<Value> {
        self.call(reqwest::Method::POST, "/v1/send", Some(payload))
    }

    pub fn receive(&self, to: &str) -> Result<Value> {
        self.call(
            reqwest::Method::POST,
            "/v1/receive",
            Some(json!({"to": to})),
        )
    }

    pub fn reply(&self, payload: Value) -> Result<Value> {
        self.call(reqwest::Method::POST, "/v1/reply", Some(payload))
    }

    pub fn reconcile(&self, id: &str) -> Result<Value> {
        self.call(reqwest::Method::GET, &format!("/v1/messages/{id}"), None)
    }

    pub fn delivery(&self, id: &str) -> Result<Value> {
        self.call(reqwest::Method::GET, &format!("/v1/deliveries/{id}"), None)
    }
}

// ============================================================================
// Server side — mounted on the existing bridge/router (`dot-http`) or via
// `directory-serve --state DIR --port N`.
// ============================================================================

pub(crate) struct DirectoryApp {
    pub(crate) state: PathBuf,
    pub(crate) auth: Zeroizing<String>,
    pub(crate) capacity: tokio::sync::Semaphore,
}

fn json_err(code: StatusCode, msg: &str) -> Response {
    (
        code,
        [("content-type", "application/json")],
        json!({"error": msg}).to_string(),
    )
        .into_response()
}

fn json_ok(v: Value) -> Response {
    (
        StatusCode::OK,
        [("content-type", "application/json")],
        v.to_string(),
    )
        .into_response()
}

fn check_auth(
    h: &HeaderMap,
    expected: &str,
) -> std::result::Result<(), (StatusCode, &'static str)> {
    if h.contains_key("origin") {
        return Err((StatusCode::FORBIDDEN, "browser origin refused"));
    }
    let mut it = h.get_all("authorization").iter();
    let got = it.next().and_then(|v| v.to_str().ok()).unwrap_or("");
    if it.next().is_some() || !bool::from(got.as_bytes().ct_eq(expected.as_bytes())) {
        return Err((StatusCode::UNAUTHORIZED, "unauthorized"));
    }
    Ok(())
}

async fn read_body(req: Request) -> std::result::Result<Value, (StatusCode, &'static str)> {
    let b = tokio::time::timeout(
        Duration::from_secs(20),
        to_bytes(req.into_body(), 512 * 1024),
    )
    .await
    .map_err(|_| (StatusCode::REQUEST_TIMEOUT, "request body timeout"))?
    .map_err(|_| (StatusCode::PAYLOAD_TOO_LARGE, "request body too large"))?;
    serde_json::from_slice(&b).map_err(|_| (StatusCode::BAD_REQUEST, "invalid JSON"))
}

async fn h_list(State(app): State<Arc<DirectoryApp>>, req: Request) -> Response {
    if let Err((c, m)) = check_auth(req.headers(), app.auth.as_str()) {
        return json_err(c, m);
    }
    let filter = req.uri().query().and_then(|q| {
        Url::parse(&format!("http://localhost/?{q}"))
            .ok()?
            .query_pairs()
            .find(|(k, _)| k == "q")
            .map(|(_, v)| v.into_owned())
    });
    let state = app.state.clone();
    match tokio::task::spawn_blocking(move || {
        let mut rows = phonebook::rows(&state)?;
        if let Some(k) = filter.filter(|s| !s.is_empty()) {
            rows.retain(|r| r["id"] == k || r["label"] == k || r["address"]["session"] == k);
        }
        Ok::<_, String>(Value::Array(rows.iter().map(redact_participant).collect()))
    })
    .await
    {
        Ok(Ok(v)) => json_ok(v),
        Ok(Err(e)) => json_err(StatusCode::BAD_REQUEST, &e),
        Err(_) => json_err(StatusCode::INTERNAL_SERVER_ERROR, "worker failed"),
    }
}

async fn h_resolve(State(app): State<Arc<DirectoryApp>>, req: Request) -> Response {
    if let Err((c, m)) = check_auth(req.headers(), app.auth.as_str()) {
        return json_err(c, m);
    }
    let body = match read_body(req).await {
        Ok(v) => v,
        Err((c, m)) => return json_err(c, m),
    };
    let Some(sel) = body["selector"].as_str().map(str::to_owned) else {
        return json_err(StatusCode::BAD_REQUEST, "selector required");
    };
    let state = app.state.clone();
    match tokio::task::spawn_blocking(move || {
        let book = phonebook::load(&state)?;
        let addr = phonebook::resolve(&book, &sel)?;
        let rows = phonebook::rows(&state)?;
        let row = rows
            .iter()
            .find(|r| r["address"] == json!(addr))
            .ok_or("participant missing")?;
        Ok::<_, String>(redact_participant(row))
    })
    .await
    {
        Ok(Ok(v)) => json_ok(v),
        Ok(Err(e)) => json_err(StatusCode::NOT_FOUND, &e),
        Err(_) => json_err(StatusCode::INTERNAL_SERVER_ERROR, "worker failed"),
    }
}

async fn h_announce(State(app): State<Arc<DirectoryApp>>, req: Request) -> Response {
    if let Err((c, m)) = check_auth(req.headers(), app.auth.as_str()) {
        return json_err(c, m);
    }
    let body = match read_body(req).await {
        Ok(v) => v,
        Err((c, m)) => return json_err(c, m),
    };
    let label = body["label"].as_str().unwrap_or("").to_owned();
    let addr: Address = match serde_json::from_value(body["address"].clone()) {
        Ok(a) => a,
        Err(_) => return json_err(StatusCode::BAD_REQUEST, "valid address required"),
    };
    let state = app.state.clone();
    match tokio::task::spawn_blocking(move || {
        let row = phonebook::update(&state, &label, Some(addr))?;
        Ok::<_, String>(redact_participant(&row))
    })
    .await
    {
        Ok(Ok(v)) => json_ok(v),
        Ok(Err(e)) => json_err(StatusCode::BAD_REQUEST, &e),
        Err(_) => json_err(StatusCode::INTERNAL_SERVER_ERROR, "worker failed"),
    }
}

async fn h_forget(State(app): State<Arc<DirectoryApp>>, req: Request) -> Response {
    if let Err((c, m)) = check_auth(req.headers(), app.auth.as_str()) {
        return json_err(c, m);
    }
    let body = match read_body(req).await {
        Ok(v) => v,
        Err((c, m)) => return json_err(c, m),
    };
    let Some(sel) = body["selector"].as_str().map(str::to_owned) else {
        return json_err(StatusCode::BAD_REQUEST, "selector required");
    };
    let state = app.state.clone();
    match tokio::task::spawn_blocking(move || phonebook::update(&state, &sel, None)).await {
        Ok(Ok(v)) => json_ok(v),
        Ok(Err(e)) => json_err(StatusCode::BAD_REQUEST, &e),
        Err(_) => json_err(StatusCode::INTERNAL_SERVER_ERROR, "worker failed"),
    }
}

async fn h_send(State(app): State<Arc<DirectoryApp>>, req: Request) -> Response {
    if let Err((c, m)) = check_auth(req.headers(), app.auth.as_str()) {
        return json_err(c, m);
    }
    let _permit = match app.capacity.try_acquire() {
        Ok(p) => p,
        Err(_) => return json_err(StatusCode::SERVICE_UNAVAILABLE, "router busy"),
    };
    let body = match read_body(req).await {
        Ok(v) => v,
        Err((c, m)) => return json_err(c, m),
    };
    let state = app.state.clone();
    match tokio::task::spawn_blocking(move || -> Result<Value> {
        let book = phonebook::load(&state)?;
        let from = body["from"].as_str().unwrap_or("");
        let src = if from.is_empty() {
            None
        } else {
            Some(phonebook::resolve(&book, from)?)
        };
        let text = body["text"].as_str().ok_or("text required")?;
        let parent = body["parent"].as_str().unwrap_or("");
        let root = body["root"].as_str().unwrap_or("");
        let quiet = body["quiet"].as_bool().unwrap_or(false);
        let wake = body["wake"].as_bool().unwrap_or(false);
        let base_id = match body["id"].as_str().filter(|s| !s.is_empty()) {
            Some(s) => s.to_owned(),
            None => relay::random_id()?,
        };
        if let Some(list) = body["toList"].as_array().filter(|a| a.len() > 1) {
            let root = if root.is_empty() { &base_id } else { root };
            let mut results = Vec::new();
            for item in list {
                let name = item.as_str().unwrap_or("");
                let value = phonebook::resolve(&book, name).and_then(|a| {
                    use sha2::{Digest, Sha256};
                    let key = format!(
                        "fan_{:x}",
                        Sha256::digest(serde_json::to_vec(&json!([base_id, a])).unwrap())
                    );
                    relay::send(
                        &state,
                        a,
                        &relay::Message {
                            id: &key,
                            text,
                            from,
                            from_address: src,
                            parent,
                            root,
                            quiet,
                            wake,
                        },
                    )
                    .map(redact_receipt)
                });
                let v = value
                    .unwrap_or_else(|e| json!({"state":"refused","detail":e,"submitted":false}));
                results.push(json!({"name": name, "outcome": v}));
            }
            return Ok(json!({"correlationId": root, "results": results}));
        }
        let to = body["to"]
            .as_str()
            .or_else(|| {
                body["toList"]
                    .as_array()
                    .and_then(|a| a.first())
                    .and_then(Value::as_str)
            })
            .ok_or("to required")?;
        let dest = phonebook::resolve(&book, to)?;
        let res = relay::send(
            &state,
            dest,
            &relay::Message {
                id: &base_id,
                text,
                from,
                from_address: src,
                parent,
                root,
                quiet,
                wake,
            },
        )?;
        Ok(redact_receipt(res))
    })
    .await
    {
        Ok(Ok(v)) => json_ok(v),
        Ok(Err(e)) => json_err(StatusCode::BAD_REQUEST, &e),
        Err(_) => json_err(StatusCode::INTERNAL_SERVER_ERROR, "worker failed"),
    }
}

async fn h_receive(State(app): State<Arc<DirectoryApp>>, req: Request) -> Response {
    if let Err((c, m)) = check_auth(req.headers(), app.auth.as_str()) {
        return json_err(c, m);
    }
    let body = match read_body(req).await {
        Ok(v) => v,
        Err((c, m)) => return json_err(c, m),
    };
    let Some(to) = body["to"].as_str().map(str::to_owned) else {
        return json_err(StatusCode::BAD_REQUEST, "to required");
    };
    let state = app.state.clone();
    match tokio::task::spawn_blocking(move || -> Result<Value> {
        let book = phonebook::load(&state)?;
        let dest = phonebook::resolve(&book, &to)?;
        let rows = receive::receive(&state, dest)?;
        let redacted: Vec<Value> = rows
            .as_array()
            .into_iter()
            .flatten()
            .cloned()
            .map(redact_receipt)
            .collect();
        Ok(Value::Array(redacted))
    })
    .await
    {
        Ok(Ok(v)) => json_ok(v),
        Ok(Err(e)) => json_err(StatusCode::BAD_REQUEST, &e),
        Err(_) => json_err(StatusCode::INTERNAL_SERVER_ERROR, "worker failed"),
    }
}

async fn h_reply(State(app): State<Arc<DirectoryApp>>, req: Request) -> Response {
    if let Err((c, m)) = check_auth(req.headers(), app.auth.as_str()) {
        return json_err(c, m);
    }
    let _permit = match app.capacity.try_acquire() {
        Ok(p) => p,
        Err(_) => return json_err(StatusCode::SERVICE_UNAVAILABLE, "router busy"),
    };
    let body = match read_body(req).await {
        Ok(v) => v,
        Err((c, m)) => return json_err(c, m),
    };
    let state = app.state.clone();
    match tokio::task::spawn_blocking(move || -> Result<Value> {
        let book = phonebook::load(&state)?;
        let from = body["from"]
            .as_str()
            .filter(|s| !s.is_empty())
            .ok_or("from required")?;
        let src = phonebook::resolve(&book, from)?;
        let parent_id = body["parent"]
            .as_str()
            .filter(|s| relay::token(s))
            .ok_or("valid parent messageId required")?;
        let text = body["text"].as_str().ok_or("text required")?;
        let id = match body["id"].as_str().filter(|s| !s.is_empty()) {
            Some(s) => s.to_owned(),
            None => relay::random_id()?,
        };
        // Find the verified incoming receipt for (src, parent_id) in router state
        let rows = receive::receive(&state, src)?;
        let mut matching: Vec<Value> = rows
            .as_array()
            .into_iter()
            .flatten()
            .filter(|r| r["messageId"] == parent_id)
            .cloned()
            .collect();
        if matching.len() != 1 {
            return Err("no unique incoming receipt matches parent messageId".into());
        }
        let rec = matching.pop().unwrap();
        let dest: Address =
            serde_json::from_value(rec["replyTo"].clone()).map_err(|_| "missing replyTo")?;
        if !book.iter().any(|p| p.address == dest) {
            return Err("return address is not registered in this directory".into());
        }
        let root = rec["correlationId"]
            .as_str()
            .filter(|s| !s.is_empty())
            .unwrap_or(parent_id);
        let res = relay::send(
            &state,
            &dest,
            &relay::Message {
                id: &id,
                text,
                from,
                from_address: Some(src),
                parent: parent_id,
                root,
                quiet: body["quiet"].as_bool().unwrap_or(false),
                wake: body["wake"].as_bool().unwrap_or(false),
            },
        )?;
        Ok(redact_receipt(res))
    })
    .await
    {
        Ok(Ok(v)) => json_ok(v),
        Ok(Err(e)) => json_err(StatusCode::BAD_REQUEST, &e),
        Err(_) => json_err(StatusCode::INTERNAL_SERVER_ERROR, "worker failed"),
    }
}

async fn h_reconcile(
    State(app): State<Arc<DirectoryApp>>,
    AxumPath(id): AxumPath<String>,
    headers: HeaderMap,
) -> Response {
    if let Err((c, m)) = check_auth(&headers, app.auth.as_str()) {
        return json_err(c, m);
    }
    let state = app.state.clone();
    match tokio::task::spawn_blocking(move || relay::lookup(&state, &id).map(redact_receipt)).await
    {
        Ok(Ok(v)) => json_ok(v),
        Ok(Err(e)) => json_err(StatusCode::NOT_FOUND, &e),
        Err(_) => json_err(StatusCode::INTERNAL_SERVER_ERROR, "worker failed"),
    }
}

async fn h_delivery(
    State(app): State<Arc<DirectoryApp>>,
    AxumPath(id): AxumPath<String>,
    headers: HeaderMap,
) -> Response {
    if let Err((c, m)) = check_auth(&headers, app.auth.as_str()) {
        return json_err(c, m);
    }
    let state = app.state.clone();
    match tokio::task::spawn_blocking(move || -> Result<Value> {
        if !relay::token(&id) {
            return Err("invalid message ID".into());
        }
        let r: Value = serde_json::from_slice(
            &std::fs::read(state.join("messages").join(format!("{id}.json")))
                .map_err(|_| "missing receipt")?,
        )
        .map_err(|_| "invalid receipt")?;
        let a: Address =
            serde_json::from_value(r["target"].clone()).map_err(|_| "invalid saved target")?;
        let did = r["nativeReference"]["deliveryId"]
            .as_str()
            .ok_or("missing native delivery ID")?;
        providers::delivery(&a, did)
    })
    .await
    {
        Ok(Ok(v)) => json_ok(v),
        Ok(Err(e)) => json_err(StatusCode::BAD_REQUEST, &e),
        Err(_) => json_err(StatusCode::INTERNAL_SERVER_ERROR, "worker failed"),
    }
}

pub(crate) fn routes(app: Arc<DirectoryApp>) -> Router {
    Router::new()
        .route("/v1/participants", get(h_list).post(h_announce))
        .route("/v1/participants/forget", post(h_forget))
        .route("/v1/resolve", post(h_resolve))
        .route("/v1/send", post(h_send))
        .route("/v1/receive", post(h_receive))
        .route("/v1/reply", post(h_reply))
        .route("/v1/messages/{id}", get(h_reconcile))
        .route("/v1/deliveries/{id}", get(h_delivery))
        .with_state(app)
}

pub fn serve(state: &Path, port: u16) -> Result<()> {
    let state = std::path::absolute(state).map_err(|_| "invalid state directory")?;
    no_links(&state)?;
    std::fs::create_dir_all(&state).map_err(|_| "cannot create directory state")?;
    let token = Zeroizing::new(providers::secret(TOKEN_ENV)?);
    if token.len() < 16 || token.chars().any(char::is_control) {
        return Err("select a valid directory bearer in OC_TOOLKIT_DIRECTORY_TOKEN".into());
    }
    let app = Arc::new(DirectoryApp {
        state,
        auth: Zeroizing::new(format!("Bearer {}", token.as_str())),
        capacity: tokio::sync::Semaphore::new(16),
    });
    tokio::runtime::Builder::new_multi_thread()
        .worker_threads(2)
        .enable_all()
        .build()
        .map_err(|_| "directory runtime unavailable")?
        .block_on(async {
            let l = tokio::net::TcpListener::bind(("127.0.0.1", port))
                .await
                .map_err(|_| "directory port unavailable")?;
            let addr = l.local_addr().map_err(|_| "directory address unavailable")?;
            let router = Router::new()
                .route(
                    "/health",
                    get(|| async { ([("content-type", "application/json")], "{\"ok\":true}") }),
                )
                .merge(routes(app));
            println!(
                "{}",
                json!({"listen": format!("http://{addr}"), "directory": format!("http://{addr}/v1/participants")})
            );
            std::io::stdout()
                .flush()
                .map_err(|_| "cannot report directory address")?;
            axum::serve(l, router)
                .await
                .map_err(|_| "directory listener failed".into())
        })
}
