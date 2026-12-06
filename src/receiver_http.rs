//! Loopback transport only. A configured bearer authorizes the receiver,
//! never the host-bound source tools. Standard sessions expire after 30 minutes.
use crate::{
    Result,
    receiver::{Connection, EVENTS, Receiver, STANDARD},
    relay,
};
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
    io::Write,
    path::Path,
    sync::{Arc, Mutex},
    time::{Duration, Instant},
};
use subtle::ConstantTimeEq;
use zeroize::Zeroizing;
type Session = Arc<Mutex<Connection>>;
struct App {
    receiver: Receiver,
    auth: Zeroizing<String>,
    sessions: Mutex<HashMap<String, (Session, Instant)>>,
    capacity: tokio::sync::Semaphore,
}
fn response(v: Option<Value>, version: &'static str, sid: Option<&str>) -> Response {
    let mut r = if let Some(v) = v {
        ([("content-type", "application/json")], v.to_string()).into_response()
    } else {
        StatusCode::ACCEPTED.into_response()
    };
    r.headers_mut()
        .insert("mcp-protocol-version", version.parse().unwrap());
    if let Some(s) = sid {
        r.headers_mut().insert("mcp-session-id", s.parse().unwrap());
    }
    r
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
async fn handle(
    State(app): State<Arc<App>>,
    req: Request,
) -> std::result::Result<Response, StatusCode> {
    let h = req.headers();
    if !bool::from(
        header(h, "authorization")?
            .unwrap_or("")
            .as_bytes()
            .ct_eq(app.auth.as_bytes()),
    ) {
        return Err(StatusCode::UNAUTHORIZED);
    }
    if h.contains_key("origin") {
        return Err(StatusCode::FORBIDDEN);
    }
    let version = header(h, "mcp-protocol-version")?.unwrap_or("").to_owned();
    if !matches!(version.as_str(), "" | EVENTS | STANDARD) {
        return Err(StatusCode::BAD_REQUEST);
    }
    let sid = header(h, "mcp-session-id")?.map(str::to_owned);
    let mut session = None;
    if let Some(s) = &sid {
        let mut map = app
            .sessions
            .lock()
            .map_err(|_| StatusCode::INTERNAL_SERVER_ERROR)?;
        map.retain(|_, (_, t)| *t > Instant::now());
        session = Some(map.get(s).ok_or(StatusCode::NOT_FOUND)?.0.clone());
        if version == EVENTS {
            return Err(StatusCode::BAD_REQUEST);
        }
        if req.method() == Method::DELETE {
            map.remove(s);
            return Ok(StatusCode::NO_CONTENT.into_response());
        }
    }
    if req.method() != Method::POST {
        return Err(StatusCode::METHOD_NOT_ALLOWED);
    }
    let accept = header(h, "accept")?.unwrap_or("").to_ascii_lowercase();
    let ct = header(h, "content-type")?
        .unwrap_or("")
        .split(';')
        .next()
        .unwrap_or("")
        .trim()
        .to_ascii_lowercase();
    let _permit = app
        .capacity
        .try_acquire()
        .map_err(|_| StatusCode::SERVICE_UNAVAILABLE)?;
    let b = tokio::time::timeout(Duration::from_secs(30), to_bytes(req.into_body(), 1048576))
        .await
        .map_err(|_| StatusCode::REQUEST_TIMEOUT)?
        .map_err(|_| StatusCode::PAYLOAD_TOO_LARGE)?;
    let m: Value = match serde_json::from_slice(&b) {
        Ok(v) => v,
        Err(_) => {
            return Ok(response(
                Some(
                    json!({"jsonrpc":"2.0","id":null,"error":{"code":-32700,"message":"Parse error"}}),
                ),
                if version == STANDARD {
                    STANDARD
                } else {
                    EVENTS
                },
                None,
            ));
        }
    };
    let init = m["method"] == "initialize";
    let standard = version == STANDARD
        || session.is_some()
        || init && m["params"]["protocolVersion"] == STANDARD;
    if init && !version.is_empty() && m["params"]["protocolVersion"] != version {
        return Err(StatusCode::BAD_REQUEST);
    }
    if standard {
        let accepts = |wanted: &str| {
            accept
                .split(',')
                .any(|v| v.split(';').next().is_some_and(|x| x.trim() == wanted))
        };
        if !accepts("application/json")
            || !accepts("text/event-stream")
            || ct != "application/json"
            || !m.is_object()
        {
            return Err(StatusCode::BAD_REQUEST);
        }
        if session.is_none()
            && !(init && !m["id"].is_null() && m["params"]["protocolVersion"] == STANDARD)
        {
            return Err(StatusCode::BAD_REQUEST);
        }
    }
    let app2 = app.clone();
    let is_new = standard && session.is_none();
    let session = session.unwrap_or_default();
    let worker = session.clone();
    let res = tokio::task::spawn_blocking(move || {
        worker
            .lock()
            .map_err(|_| ())
            .map(|mut c| c.handle(&app2.receiver, &m, "local-http"))
    })
    .await
    .map_err(|_| StatusCode::INTERNAL_SERVER_ERROR)?
    .map_err(|_| StatusCode::INTERNAL_SERVER_ERROR)?;
    let sid = if is_new
        && res
            .as_ref()
            .is_some_and(|v| v["result"]["protocolVersion"] == STANDARD)
    {
        let mut map = app
            .sessions
            .lock()
            .map_err(|_| StatusCode::INTERNAL_SERVER_ERROR)?;
        map.retain(|_, (_, t)| *t > Instant::now());
        if map.len() >= 128 {
            return Err(StatusCode::SERVICE_UNAVAILABLE);
        }
        let id = format!(
            "mcp_{}",
            relay::random_id().map_err(|_| StatusCode::INTERNAL_SERVER_ERROR)?
        );
        map.insert(
            id.clone(),
            (session, Instant::now() + Duration::from_secs(1800)),
        );
        Some(id)
    } else {
        sid
    };
    Ok(response(
        res,
        if standard { STANDARD } else { EVENTS },
        sid.as_deref(),
    ))
}
pub fn serve(path: &Path, port: u16, directory_state: Option<&Path>) -> Result<()> {
    let cfg = Receiver::open(path)?;
    let token = Zeroizing::new(crate::providers::secret("DOTBRIDGE_LOCAL_TOKEN")?);
    if token.len() < 16 || token.chars().any(char::is_control) {
        return Err("select a valid local receiver bearer".into());
    }
    let dir_state = match directory_state {
        Some(p) => {
            let abs = std::path::absolute(p).map_err(|_| "invalid directory state")?;
            crate::coord::no_links(&abs)?;
            std::fs::create_dir_all(&abs).map_err(|_| "cannot create directory state")?;
            Some(abs)
        }
        None => None,
    };
    let dir_auth = Zeroizing::new(format!(
        "Bearer {}",
        crate::providers::secret(crate::directory::TOKEN_ENV)
            .ok()
            .filter(|t| t.len() >= 16 && !t.chars().any(char::is_control))
            .unwrap_or_else(|| token.as_str().to_owned())
    ));
    let app = Arc::new(App {
        receiver: cfg,
        auth: Zeroizing::new(format!("Bearer {}", token.as_str())),
        sessions: Mutex::default(),
        capacity: tokio::sync::Semaphore::new(16),
    });
    tokio::runtime::Builder::new_multi_thread()
        .worker_threads(2)
        .enable_all()
        .build()
        .map_err(|_| "receiver runtime unavailable")?
        .block_on(async {
            let l = tokio::net::TcpListener::bind(("127.0.0.1", port))
                .await
                .map_err(|_| "receiver port unavailable")?;
            let addr = l.local_addr().map_err(|_| "receiver address unavailable")?;
            let mut router = Router::new()
                .route(
                    "/health",
                    get(|| async { ([("content-type", "application/json")], "{\"ok\":true}") }),
                )
                .route("/mcp", any(handle))
                .with_state(app);
            if let Some(st) = dir_state {
                let dapp = Arc::new(crate::directory::DirectoryApp {
                    state: st,
                    auth: dir_auth,
                    capacity: tokio::sync::Semaphore::new(16),
                });
                router = router.merge(crate::directory::routes(dapp));
            }
            println!(
                "{}",
                json!({
                    "listen": format!("http://{addr}/mcp"),
                    "directory": format!("http://{addr}")
                })
            );
            std::io::stdout()
                .flush()
                .map_err(|_| "cannot report listener address")?;
            axum::serve(l, router)
                .await
                .map_err(|_| "receiver listener failed".into())
        })
}
