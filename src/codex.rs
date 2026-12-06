//! Native app-server JSON-RPC; it never responds to approval requests or
//! launches a server. Connect only to the operator's explicit remote.
use crate::{Address, Result};
use reqwest::Url;
use serde_json::{Value, json};
use std::{
    net::{TcpStream, ToSocketAddrs},
    time::{Duration, Instant},
};
use tungstenite::{
    client::IntoClientRequest,
    protocol::{Message, WebSocketConfig},
};

fn flag(a: &Address, k: &str) -> Result<bool> {
    match a.route.get(k) {
        None => Ok(false),
        Some(Value::Bool(v)) => Ok(*v),
        _ => Err(format!("{k} must be a JSON boolean")),
    }
}
fn rpc(a: &Address, method: &str, params: Value) -> Result<Value> {
    let raw = a.route["remote"]
        .as_str()
        .ok_or("select a native app-server WS endpoint")?;
    let u = Url::parse(raw).map_err(|_| "invalid WS endpoint")?;
    let host = u.host_str().ok_or("missing host")?.trim_matches(['[', ']']);
    let local = host == "localhost"
        || host
            .parse::<std::net::IpAddr>()
            .is_ok_and(|ip| ip.is_loopback());
    if !matches!(u.scheme(), "ws" | "wss")
        || !u.username().is_empty()
        || u.password().is_some()
        || u.query().is_some()
        || u.fragment().is_some()
        || !local && (u.scheme() != "wss" || a.route["remoteAuthTokenEnv"].as_str().is_none())
    {
        return Err("invalid native WS origin".into());
    }
    let mut req = raw
        .into_client_request()
        .map_err(|_| "invalid app-server request")?;
    if let Some(k) = a.route["remoteAuthTokenEnv"].as_str() {
        let s = super::providers::secret(k)?;
        let mut auth = tungstenite::http::HeaderValue::from_str(&format!("Bearer {s}"))
            .map_err(|_| "invalid credential")?;
        auth.set_sensitive(true);
        req.headers_mut().insert("authorization", auth);
    }
    let addr = (host, u.port_or_known_default().ok_or("missing port")?)
        .to_socket_addrs()
        .map_err(|_| "cannot resolve app-server")?
        .next()
        .ok_or("app-server unavailable")?;
    let timeout = Duration::from_secs(15);
    let socket = TcpStream::connect_timeout(&addr, timeout)
        .map_err(|_| "cannot reach selected app-server")?;
    socket
        .set_read_timeout(Some(timeout))
        .and_then(|_| socket.set_write_timeout(Some(timeout)))
        .map_err(|_| "cannot bound app-server request")?;
    let cfg = WebSocketConfig::default()
        .max_message_size(Some(5 << 20))
        .max_frame_size(Some(5 << 20));
    let (mut ws, _) = tungstenite::client_tls_with_config(req, socket, Some(cfg), None)
        .map_err(|_| "native WS handshake failed")?;
    let exp = flag(a, "experimentalQueue")?;
    let until = Instant::now() + timeout;
    for (id, m, p) in [
        (
            1,
            "initialize",
            json!({"clientInfo":{"name":"oc-toolkit","version":env!("CARGO_PKG_VERSION")},"capabilities":{"experimentalApi":exp}}),
        ),
        (2, method, params),
    ] {
        ws.send(Message::text(
            json!({"jsonrpc":"2.0","id":id,"method":m,"params":p}).to_string(),
        ))
        .map_err(|_| "app-server write unavailable")?;
        let mut found = false;
        for _ in 0..512 {
            if Instant::now() > until {
                return Err("app-server deadline".into());
            }
            let msg = ws.read().map_err(|_| "app-server read unavailable")?;
            if msg.is_close() {
                return Err("app-server closed".into());
            }
            if !msg.is_text() {
                continue;
            }
            let j: Value =
                serde_json::from_str(msg.to_text().map_err(|_| "invalid native response")?)
                    .map_err(|_| "invalid JSON-RPC response")?;
            if !j["method"].is_null() && !j["id"].is_null() {
                return Err("unexpected interactive native request; no answer sent".into());
            }
            if j["id"] == id {
                if !j["error"].is_null() {
                    return Err("native app-server rejected request".into());
                }
                if id == 2 {
                    return Ok(j["result"].clone());
                }
                found = true;
                break;
            }
        }
        if !found {
            return Err("app-server response not observed".into());
        }
        ws.send(Message::text(
            json!({"jsonrpc":"2.0","method":"initialized"}).to_string(),
        ))
        .map_err(|_| "cannot complete native initialize")?;
    }
    Err("native response missing".into())
}
pub fn inbox(a: &Address) -> Result<Value> {
    let hist = flag(a, "nativeRead")?;
    let queue = flag(a, "experimentalQueue")?;
    if !hist && !queue {
        return Err("enable nativeRead or experimentalQueue for this endpoint".into());
    }
    let identity = rpc(
        a,
        "thread/read",
        json!({"threadId":a.session,"includeTurns":false}),
    )?;
    let thread = &identity["thread"];
    if thread["id"] != a.session
        || a.route["directory"].as_str().is_some_and(|d| {
            thread["cwd"].as_str().is_none_or(|x| {
                d.replace('\\', "/").trim_end_matches('/')
                    != x.replace('\\', "/").trim_end_matches('/')
            })
        })
    {
        return Err("native Codex thread or directory mismatch".into());
    }
    let mut rows = vec![];
    for (enabled, method) in [(hist, "thread/items/list"), (queue, "thread/queue/list")] {
        if !enabled {
            continue;
        }
        let mut p = json!({"threadId":a.session,"limit":100});
        if method == "thread/items/list" {
            p["sortDirection"] = "desc".into()
        }
        let result = rpc(a, method, p)?;
        for v in result["data"]
            .as_array()
            .ok_or("invalid native thread result")?
        {
            let (id, parts, at) = if method == "thread/items/list" {
                if v["item"]["type"] != "userMessage" {
                    continue;
                }
                (
                    &v["item"]["id"],
                    &v["item"]["content"],
                    "native-codex-history",
                )
            } else {
                (&v["id"], &v["input"], "native-codex-queue")
            };
            let text = parts
                .as_array()
                .into_iter()
                .flatten()
                .filter_map(|x| x["text"].as_str())
                .collect::<Vec<_>>()
                .join("\n");
            rows.push(json!({"id":id,"type":"user","text":text,"observedIn":at}));
        }
    }
    Ok(json!(rows))
}
