//! Toolkit-owned destination logic. Only native service APIs and the actual
//! Codex executable are invoked. No toolkit script, shell or Go sidecar.
use crate::{
    Address, Outcome, Result, Submission, binding,
    relay::{self, Message},
};
use reqwest::{
    Url,
    blocking::{Client, Response},
    redirect::Policy,
};
use serde_json::{Value, json};
use std::{
    env, fs,
    io::Read,
    path::{Path, PathBuf},
    process::{Command, Stdio},
    time::{Duration, Instant},
};
#[cfg(windows)]
use zeroize::Zeroize;
use zeroize::Zeroizing;

fn val<'a>(j: &'a Value, k: &str) -> Result<&'a str> {
    j[k].as_str()
        .filter(|s| !s.is_empty())
        .ok_or_else(|| format!("missing {k}"))
}
fn textfile(p: &Path, n: u64) -> Result<String> {
    let f = fs::File::open(p).map_err(|_| "configured file unavailable")?;
    if f.metadata().map_err(|_| "unreadable file")?.len() > n {
        return Err("configured file too large".into());
    }
    let mut s = String::new();
    f.take(n + 1)
        .read_to_string(&mut s)
        .map_err(|_| "unreadable file")?;
    if s.len() as u64 > n {
        return Err("configured file too large".into());
    }
    Ok(s)
}
fn exact(v: &str) -> bool {
    !v.is_empty()
        && v.len() <= 256
        && v.as_bytes()[0].is_ascii_alphanumeric()
        && v.bytes()
            .all(|x| x.is_ascii_alphanumeric() || b"._:-".contains(&x))
}
fn absolute(j: &Value, k: &str) -> Result<PathBuf> {
    let path = PathBuf::from(val(j, k)?);
    if !path.is_absolute() {
        return Err(format!("{k} must be absolute"));
    }
    Ok(path)
}
pub(crate) fn secret(k: &str) -> Result<String> {
    if k.is_empty() || !k.bytes().all(|b| b.is_ascii_alphanumeric() || b == b'_') {
        return Err("invalid credential reference".into());
    }
    env::var(k)
        .ok()
        .filter(|x| !x.is_empty())
        .ok_or_else(|| "credential reference unavailable".into())
}
fn url(s: &str, origin: bool) -> Result<Url> {
    let u = Url::parse(s).map_err(|_| "invalid service URL")?;
    if u.host().is_none()
        || !u.username().is_empty()
        || u.password().is_some()
        || u.query().is_some()
        || u.fragment().is_some()
        || (origin && u.path() != "/")
        || !(u.scheme() == "https"
            || u.scheme() == "http"
                && u.host_str().is_some_and(|s| {
                    s.trim_matches(['[', ']'])
                        .parse::<std::net::IpAddr>()
                        .is_ok_and(|ip| ip.is_loopback())
                }))
    {
        return Err("use a configured HTTPS endpoint or literal loopback HTTP endpoint".into());
    }
    Ok(u)
}
fn client(secs: u64) -> Result<Client> {
    if !(1..=120).contains(&secs) {
        return Err("invalid timeout".into());
    }
    Client::builder()
        .timeout(Duration::from_secs(secs))
        .redirect(Policy::none())
        .no_proxy()
        .retry(reqwest::retry::never())
        .build()
        .map_err(|_| "HTTP client unavailable".into())
}
fn body(r: Response, code: u16) -> Result<Value> {
    if r.status().as_u16() != code {
        return Err(format!("native HTTP {}", r.status().as_u16()));
    }
    if !r
        .headers()
        .get("content-type")
        .and_then(|x| x.to_str().ok())
        .is_some_and(|x| {
            x.split(';')
                .next()
                .is_some_and(|t| t.trim().eq_ignore_ascii_case("application/json"))
        })
    {
        return Err("invalid service content type".into());
    }
    let mut bytes = Vec::new();
    r.take(1_048_577)
        .read_to_end(&mut bytes)
        .map_err(|_| "incomplete native response")?;
    if bytes.len() > 1_048_576 {
        return Err("oversized native response".into());
    }
    serde_json::from_slice(&bytes).map_err(|_| "invalid native JSON".into())
}
#[cfg(windows)]
pub(crate) fn unlock(s: &str) -> Result<String> {
    use windows_sys::Win32::{
        Foundation::LocalFree,
        Security::Cryptography::{
            CRYPT_INTEGER_BLOB, CRYPTPROTECT_UI_FORBIDDEN, CryptUnprotectData,
        },
    };
    if !s.is_ascii() || s.is_empty() || s.len() > 65536 || !s.len().is_multiple_of(2) {
        return Err("invalid DPAPI record".into());
    }
    let mut bytes = (0..s.len())
        .step_by(2)
        .map(|i| u8::from_str_radix(&s[i..i + 2], 16))
        .collect::<std::result::Result<Vec<_>, _>>()
        .map_err(|_| "invalid DPAPI record")?;
    let input = CRYPT_INTEGER_BLOB {
        cbData: bytes.len() as u32,
        pbData: bytes.as_mut_ptr(),
    };
    let mut out = CRYPT_INTEGER_BLOB {
        cbData: 0,
        pbData: std::ptr::null_mut(),
    };
    // DPAPI allocates out.pbData with LocalAlloc; release on every successful call.
    unsafe {
        if CryptUnprotectData(
            &input,
            std::ptr::null_mut(),
            std::ptr::null(),
            std::ptr::null_mut(),
            std::ptr::null_mut(),
            CRYPTPROTECT_UI_FORBIDDEN,
            &mut out,
        ) == 0
        {
            return Err("native session cannot be unlocked by the current user".into());
        }
        if out.pbData.is_null() {
            return Err("empty native session".into());
        }
        let b = std::slice::from_raw_parts_mut(out.pbData, out.cbData as usize);
        let token = if !b.is_empty() && b.len() <= 65536 && b.len().is_multiple_of(2) {
            let w = Zeroizing::new(
                b.as_chunks::<2>()
                    .0
                    .iter()
                    .map(|v| u16::from_le_bytes([v[0], v[1]]))
                    .collect::<Vec<_>>(),
            );
            String::from_utf16(&w).ok()
        } else {
            None
        };
        b.zeroize();
        LocalFree(out.pbData.cast());
        token
            .filter(|x| !x.is_empty())
            .ok_or_else(|| "invalid native session".into())
    }
}
#[cfg(not(windows))]
pub(crate) fn unlock(_: &str) -> Result<String> {
    Err("DPAPI session requires its Windows user; select a host-local credential reference".into())
}

struct Bot<'a> {
    a: &'a Address,
    c: Client,
    base: Url,
    token: Zeroizing<String>,
    team: bool,
}
impl<'a> Bot<'a> {
    fn open(a: &'a Address, t: u64) -> Result<Self> {
        let r = &a.route;
        let team = binding(a) == "rust-openbot-team";
        if !exact(&a.session) {
            return Err("invalid native target ID".into());
        }
        let fields = if team {
            &[
                "kind",
                "transport",
                "server",
                "serverId",
                "agentId",
                "threadId",
                "sessionFile",
                "tokenEnv",
            ][..]
        } else {
            &["kind", "transport", "automationDir"][..]
        };
        if !r
            .as_object()
            .is_some_and(|o| o.keys().all(|k| fields.contains(&k.as_str())))
        {
            return Err("unrecognized route field".into());
        }
        let (base, token) = if team {
            for k in ["serverId", "agentId", "threadId"] {
                if !exact(val(r, k)?) {
                    return Err("exact server, agent and thread IDs required".into());
                }
            }
            let u = url(val(r, "server")?, true)?;
            let token = match (r.get("sessionFile"), r.get("tokenEnv")) {
                (Some(_), None) => {
                    let j: Value =
                        serde_json::from_str(&textfile(&absolute(r, "sessionFile")?, 65536)?)
                            .map_err(|_| "invalid session record")?;
                    if url(val(&j, "endpoint")?, true)? != u
                        || j["server_id"] != r["serverId"]
                        || chrono::DateTime::parse_from_rfc3339(val(&j, "expires_at")?)
                            .map_err(|_| "invalid session expiry")?
                            .timestamp()
                            <= chrono::DateTime::<chrono::Utc>::from(std::time::SystemTime::now())
                                .timestamp()
                    {
                        return Err("session identity, origin or expiry mismatch".into());
                    }
                    unlock(val(&j, "token_dpapi")?)?
                }
                (None, Some(_)) => secret(val(r, "tokenEnv")?)?,
                _ => return Err("exactly one service credential reference required".into()),
            };
            (u, token)
        } else {
            let d = absolute(r, "automationDir")?;
            for f in ["url", "token"] {
                let m = fs::symlink_metadata(d.join(f))
                    .map_err(|_| "native automation store missing")?;
                if !m.is_file() || m.file_type().is_symlink() {
                    return Err("invalid native store entry".into());
                }
            }
            let u = url(textfile(&d.join("url"), 2048)?.trim(), true)?;
            if u.scheme() != "http" || u.host_str() != Some("127.0.0.1") || u.port().is_none() {
                return Err("invalid local automation origin".into());
            }
            (u, textfile(&d.join("token"), 16384)?.trim().to_string())
        };
        if token.is_empty() || token.contains(['\r', '\n']) {
            return Err("invalid service credential".into());
        }
        let b = Self {
            a,
            c: client(t)?,
            base,
            token: Zeroizing::new(token),
            team,
        };
        if team {
            if b.call("/v1/identity", None, 200)?["serverId"] != r["serverId"] {
                return Err("wrong native server".into());
            }
            let v = b.call(
                "/v1/agent-tasks/list",
                Some(json!({"agentId":r["agentId"]})),
                200,
            )?;
            let matches: Vec<_> = v["tasks"]
                .as_array()
                .into_iter()
                .flatten()
                .filter(|x| x["id"] == a.session)
                .collect();
            if v["agentId"] != r["agentId"]
                || matches.len() != 1
                || matches[0]["threadId"] != r["threadId"]
                || matches[0]["agentId"] != r["agentId"]
            {
                return Err("native agent/task/thread binding mismatch".into());
            }
        } else {
            let v = b.call("/v1/agents", None, 200)?;
            if v.as_array()
                .into_iter()
                .flatten()
                .filter(|x| x["id"] == a.session)
                .count()
                != 1
            {
                return Err("no unique enabled agent".into());
            }
        }
        Ok(b)
    }
    fn call(&self, path: &str, data: Option<Value>, code: u16) -> Result<Value> {
        let u = self.base.join(path).map_err(|_| "invalid operation")?;
        let mut b = match data {
            Some(v) => self.c.post(u).json(&v),
            None => self.c.get(u),
        }
        .bearer_auth(self.token.as_str());
        if self.team {
            b = b
                .header("OpenBot-Protocol-Version", "9")
                .header("OpenBot-App-Version", "0.81.3")
                .header(
                    "OpenBot-Capabilities",
                    "agent-tasks-v1,message-client-id-v1,agent-threads-v1",
                )
        }
        body(
            b.send()
                .map_err(|_| "native request ended without receipt")?,
            code,
        )
    }
    fn send(&self, wire: &str, key: &str) -> Result<Value> {
        let a = self.a;
        let mut v = json!({"text":wire,"clientMessageId":key});
        let (path, agent) = if self.team {
            v["agentId"] = a.route["agentId"].clone();
            v["taskId"] = a.session.clone().into();
            ("/v1/agent-tasks/send".into(), val(&a.route, "agentId")?)
        } else {
            (
                format!("/v1/agents/{}/messages", a.session),
                a.session.as_str(),
            )
        };
        let res = self.call(&path, Some(v), 202)?;
        let mid = val(&res, "messageId")?;
        let d: Vec<_> = res["deliveries"]
            .as_array()
            .into_iter()
            .flatten()
            .filter(|v| v["recipientAgentId"] == agent)
            .collect();
        if d.len() != 1 {
            return Err("native receipt did not identify one exact recipient".into());
        }
        let id = val(d[0], "id")?;
        Ok(if self.team {
            json!({"messageId":mid,"deliveryId":id,"taskId":a.session,"agentId":agent,"threadId":a.route["threadId"]})
        } else {
            let status = val(d[0], "status")?;
            if !matches!(
                status,
                "queued"
                    | "starting"
                    | "running"
                    | "completed"
                    | "failed"
                    | "interrupted"
                    | "cancelled"
            ) {
                return Err("invalid native delivery status".into());
            }
            json!({"messageId":mid,"deliveryId":id,"status":status})
        })
    }
}
pub fn inbox(a: &Address) -> Result<Value> {
    match binding(a) {
        "rust-mailbox" => {
            let dir = absolute(&a.route, "path")?;
            if !dir.exists() {
                return Ok(json!([]));
            }
            let mut paths = Vec::new();
            for e in fs::read_dir(dir).map_err(|_| "cannot list mailbox")? {
                let e = e.map_err(|_| "cannot read entry")?;
                if e.file_type().map_err(|_| "invalid entry")?.is_file()
                    && e.path().extension().is_some_and(|x| x == "json")
                {
                    paths.push(e.path())
                }
            }
            paths.sort();
            let mut rows = vec![];
            for p in paths.into_iter().rev().take(100) {
                let v: Value = serde_json::from_str(&textfile(&p, 1 << 20)?)
                    .map_err(|_| "invalid mailbox entry")?;
                if !relay::token(val(&v, "id")?) || val(&v, "text")?.trim().is_empty() {
                    return Err("invalid mailbox entry".into());
                }
                rows.push(v)
            }
            Ok(json!(rows))
        }
        "rust-openbot-team" => {
            let b = Bot::open(a, 30)?;
            let v = b.call(
                "/v1/agent-tasks/read",
                Some(json!({"agentId":a.route["agentId"],"taskId":a.session})),
                200,
            )?;
            if v["agentId"] != a.route["agentId"]
                || v["threadId"] != a.route["threadId"]
                || !v["messages"].is_array()
            {
                return Err("wrong native conversation".into());
            }
            Ok(v["messages"].clone())
        }
        "rust-codex" => crate::codex::inbox(a),
        "rust-opencode" => {
            let n = crate::Native::pinned(a, 30)?;
            n.get(n.url("inbox"))
        }
        _ => Err("destination does not provide a readable native inbox here".into()),
    }
}
pub fn delivery(a: &Address, id: &str) -> Result<Value> {
    if binding(a) != "rust-openbot-local" || !exact(id) {
        return Err("local delivery requires its saved exact agent and native delivery ID".into());
    }
    let b = Bot::open(a, 30)?;
    let v = b.call(
        &format!("/v1/agents/{}/deliveries/{id}", a.session),
        None,
        200,
    )?;
    if v["id"] != id
        || !matches!(
            v["status"].as_str(),
            Some(
                "queued"
                    | "starting"
                    | "running"
                    | "completed"
                    | "failed"
                    | "interrupted"
                    | "cancelled"
            )
        )
    {
        return Err("mismatched native delivery".into());
    }
    Ok(v)
}
fn accepted(v: Value) -> Outcome {
    let mut o = Outcome::new(
        "accepted",
        Some(true),
        None,
        "Destination admitted the message.",
    );
    o.native_reference = (!v.is_null()).then_some(v);
    o
}
pub fn deliver(s: &mut Submission, m: &Message, hash: &str) -> Outcome {
    let a = &s.target;
    let work = || -> Result<Outcome> {
        let mut payload = json!({"id":m.id,"text":m.text});
        if !m.from.is_empty() {
            payload["from"] = m.from.into()
        }
        if !m.parent.is_empty() {
            payload["inReplyTo"] = m.parent.into()
        }
        match binding(a) {
            "rust-mailbox" => {
                let d = absolute(&a.route, "path")?;
                fs::create_dir_all(&d).map_err(|_| "cannot open mailbox")?;
                if let Some(src) = m.from_address {
                    payload["replyTo"] = json!(src)
                }
                if !m.root.is_empty() {
                    payload["correlationId"] = m.root.into()
                }
                let p = d.join(format!("{}-{}.json", m.id, relay::random_id()?));
                relay::save(&p, &payload)?;
                Ok(accepted(m.id.into()))
            }
            "rust-webhook" => {
                let u = url(val(&a.route, "url")?, false)?;
                let mut req = client(s.timeout_seconds)?.post(u).json(&payload);
                if let Some(k) = a.route["tokenEnv"].as_str() {
                    req = req.bearer_auth(secret(k)?)
                }
                Ok(match req.send() {
                    Ok(r) if r.status().is_success() => accepted(Value::Null),
                    Ok(r) => Outcome::unknown(&format!(
                        "webhook returned HTTP {}; do not replay",
                        r.status().as_u16()
                    )),
                    Err(_) => Outcome::unknown("no webhook receipt; do not replay"),
                })
            }
            "rust-openbot-team" | "rust-openbot-local" => {
                if m.quiet {
                    return Err("OpenBot has no quiet delivery".into());
                }
                let bot = Bot::open(a, s.timeout_seconds)?;
                let key = format!(
                    "relay-{}",
                    relay::fingerprint(&json!({"messageId":m.id,"payloadHash":hash}))
                );
                Ok(match bot.send(&s.text, &key) {
                    Ok(r) => accepted(r),
                    Err(e) => Outcome::unknown(&e),
                })
            }
            "rust-codex" => {
                let path = a.route["codexPath"].as_str().unwrap_or("codex");
                if path != "codex"
                    && (!Path::new(path).is_absolute()
                        || cfg!(windows) && !path.to_lowercase().ends_with(".exe"))
                {
                    return Err("use an absolute native Codex executable".into());
                }
                if a.session.trim().is_empty() || a.session.chars().any(char::is_control) {
                    return Err("invalid Codex session".into());
                }
                let mut c = Command::new(path);
                c.args(["queue", "--thread", &a.session, "--message", &s.text]);
                if m.wake {
                    c.arg("--resume");
                }
                if let Some(u) = a.route["remote"].as_str() {
                    let uri = Url::parse(u).map_err(|_| "invalid native WS endpoint")?;
                    let local = uri.host_str().is_some_and(|h| {
                        h == "localhost"
                            || h.trim_matches(['[', ']'])
                                .parse::<std::net::IpAddr>()
                                .is_ok_and(|ip| ip.is_loopback())
                    });
                    if !matches!(uri.scheme(), "ws" | "wss")
                        || !uri.username().is_empty()
                        || uri.password().is_some()
                        || uri.fragment().is_some()
                        || uri.query().is_some()
                        || !local
                            && (uri.scheme() != "wss" || a.route["remoteAuthTokenEnv"].is_null())
                    {
                        return Err("invalid Codex remote".into());
                    }
                    c.args(["--remote", u]);
                    if let Some(k) = a.route["remoteAuthTokenEnv"].as_str() {
                        secret(k)?;
                        c.args(["--remote-auth-token-env", k]);
                    }
                } else if let Some(d) = a.route["directory"].as_str() {
                    c.current_dir(d).args(["-C", d]);
                }
                if let Some(h) = a.route["codexHome"].as_str() {
                    if !Path::new(h).is_dir() {
                        return Err("missing Codex home".into());
                    }
                    c.env("CODEX_HOME", h);
                }
                let mut child = c
                    .stdin(Stdio::null())
                    .stdout(Stdio::null())
                    .stderr(Stdio::null())
                    .spawn()
                    .map_err(|_| "native Codex executable unavailable")?;
                let until = Instant::now() + Duration::from_secs(s.timeout_seconds);
                loop {
                    match child.try_wait() {
                        Ok(Some(x)) => {
                            return Ok(if x.success() {
                                accepted(Value::Null)
                            } else {
                                Outcome::unknown(
                                    "native queue returned an error; inspect before retry",
                                )
                            });
                        }
                        Ok(None) if Instant::now() < until => {
                            std::thread::sleep(Duration::from_millis(25))
                        }
                        _ => {
                            let _ = child.kill();
                            let _ = child.wait();
                            return Ok(Outcome::unknown(
                                "native queue outcome unknown; do not replay",
                            ));
                        }
                    }
                }
            }
            _ => Err("unsupported delivery route".into()),
        }
    };
    work().unwrap_or_else(|e| Outcome::refused(&e))
}
