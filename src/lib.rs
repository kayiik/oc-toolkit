//! Shared destination operation. Human/agent names and coordination policy are
//! resolved by callers; only the exact destination determines native dispatch.
use reqwest::{Url, blocking::Client, redirect::Policy};
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};
use std::{env, io::Read, net::IpAddr, time::Duration};

mod callback;
mod codex;
pub mod codex_hook;
pub mod codex_peer;
mod codex_proxy;
pub mod coord;
mod copilot;
pub mod directory;
pub mod dot_source;
mod events;
pub mod guard;
pub mod mcp_comm;
pub mod native_ops;
pub mod phonebook;
pub mod project_files;
pub mod providers;
pub mod receive;
pub mod receiver;
pub mod receiver_http;
pub mod relay;
pub mod setup;
mod setup_runtime;
pub type Result<T> = std::result::Result<T, String>;

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct Address {
    pub tool: String,
    pub session: String,
    #[serde(default)]
    pub route: Value,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct Submission {
    pub target: Address,
    pub text: String,
    pub quiet: bool,
    // Managed coord historically leaves delivery at its host default; relay
    // explicitly requests queue. Preserve each wire contract.
    pub queue: bool,
    pub directory_query: bool,
    pub timeout_seconds: u64,
}

#[derive(Debug, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Outcome {
    pub state: String,
    pub submitted: Option<bool>,
    pub native_reference: Option<Value>,
    pub detail: String,
}
impl Outcome {
    fn new(state: &str, submitted: Option<bool>, id: Option<String>, detail: &str) -> Self {
        Self {
            state: state.into(),
            submitted,
            native_reference: id.map(Value::String),
            detail: detail.into(),
        }
    }
    pub fn refused(detail: &str) -> Self {
        Self::new("refused", Some(false), None, detail)
    }
    fn unknown(detail: &str) -> Self {
        Self::new("unknown", None, None, detail)
    }
}

pub fn binding(a: &Address) -> &'static str {
    match a.tool.as_str() {
        "opencode" => "rust-opencode",
        "dot" if a.session == "dot-main" => "native-context-required",
        "mailbox" => "rust-mailbox",
        "webhook" => "rust-webhook",
        "codex" => "rust-codex",
        "openbot" if a.route["transport"] == "team-http" && a.route["kind"] == "thread" => {
            "rust-openbot-team"
        }
        "openbot" if a.route["kind"] == "agent" && a.route["transport"] == "local-scripts" => {
            "rust-openbot-local"
        }
        _ => "unsupported",
    }
}

fn valid_session(id: &str) -> bool {
    id.strip_prefix("ses_").is_some_and(|s| {
        !s.is_empty()
            && s.bytes()
                .all(|b| b.is_ascii_alphanumeric() || b == b'_' || b == b'-')
    })
}
fn read_json(r: reqwest::blocking::Response) -> Result<Value> {
    let mut buf = Vec::new();
    r.take(4 * 1024 * 1024 + 1)
        .read_to_end(&mut buf)
        .map_err(|_| "incomplete native response")?;
    if buf.len() > 4 * 1024 * 1024 {
        return Err("native response too large".into());
    }
    if buf.is_empty() {
        return Ok(Value::Null);
    }
    let v: Value = serde_json::from_slice(&buf).map_err(|_| "invalid native JSON")?;
    Ok(v.get("data").cloned().unwrap_or(v))
}
fn same_dir(a: &str, b: &str) -> bool {
    if a == b {
        return true;
    }
    let is_win = |s: &str| {
        s.len() >= 3
            && s.as_bytes()[0].is_ascii_alphabetic()
            && s.as_bytes()[1] == b':'
            && matches!(s.as_bytes()[2], b'\\' | b'/')
    };
    if is_win(a) && is_win(b) {
        return a
            .replace('/', "\\")
            .trim_end_matches('\\')
            .eq_ignore_ascii_case(b.replace('/', "\\").trim_end_matches('\\'));
    }
    false
}
struct Native {
    client: Client,
    base: Url,
    user: String,
    password: String,
    dir: Option<String>,
}
impl Native {
    fn pinned(a: &Address, seconds: u64) -> Result<Self> {
        if a.tool != "opencode" || !valid_session(&a.session) || !(1..=120).contains(&seconds) {
            return Err("invalid OpenCode session or timeout".into());
        }
        let mut base = Url::parse(a.route["server"].as_str().unwrap_or(""))
            .map_err(|_| "explicit server origin required")?;
        let host = base.host_str().unwrap_or("").trim_matches(['[', ']']);
        if !(host.eq_ignore_ascii_case("localhost")
            || host.parse::<IpAddr>().is_ok_and(|ip| ip.is_loopback()))
            || !matches!(base.scheme(), "http" | "https")
            || !base.username().is_empty()
            || base.password().is_some()
            || base.query().is_some()
            || base.fragment().is_some()
            || !matches!(base.path().trim_end_matches('/'), "" | "/api")
        {
            return Err(
                "use a configured loopback origin without credentials, query or fragment".into(),
            );
        }
        base.set_path(&format!("/api/session/{}", a.session));
        let user = a.route["username"]
            .as_str()
            .unwrap_or("opencode")
            .to_owned();
        let key = a.route["passwordEnv"]
            .as_str()
            .unwrap_or("OPENCODE_SERVER_PASSWORD");
        let password = env::var(key)
            .ok()
            .filter(|s| !s.is_empty())
            .ok_or("existing password reference unavailable")?;
        let client = Client::builder()
            .no_proxy()
            .redirect(Policy::none())
            .retry(reqwest::retry::never())
            .timeout(Duration::from_secs(seconds))
            .build()
            .map_err(|_| "native client unavailable")?;
        let n = Self {
            client,
            base,
            user,
            password,
            dir: a.route["directory"]
                .as_str()
                .filter(|s| !s.is_empty())
                .map(String::from),
        };
        let got = n.get(n.base.clone())?;
        if got["id"] != a.session
            || n.dir.as_ref().is_some_and(|d| {
                !same_dir(
                    d,
                    got.pointer("/location/directory")
                        .or_else(|| got.get("directory"))
                        .and_then(Value::as_str)
                        .unwrap_or(""),
                )
            })
        {
            return Err("native session or directory does not match".into());
        }
        Ok(n)
    }
    fn get(&self, url: Url) -> Result<Value> {
        let r = self
            .client
            .get(url)
            .basic_auth(&self.user, Some(&self.password))
            .send()
            .map_err(|_| "native read unavailable")?;
        if !r.status().is_success() {
            return Err(format!("native read HTTP {}", r.status().as_u16()));
        }
        read_json(r)
    }
    fn url(&self, leaf: &str) -> Url {
        let mut u = self.base.clone();
        u.set_path(&format!("{}/{leaf}", self.base.path()));
        u
    }
}

pub fn submit(s: &Submission) -> Outcome {
    let adapter = binding(&s.target);
    if adapter != "rust-opencode" {
        return Outcome::new(
            adapter,
            Some(false),
            None,
            if adapter == "native-context-required" {
                "Use shared-message_send_message_to_dot in the authorized native source context."
            } else {
                "No submission. Use the public named send for destination adapters."
            },
        );
    }
    if s.text.trim().is_empty() {
        return Outcome::refused("nonempty text is required");
    }
    let n = match Native::pinned(&s.target, s.timeout_seconds) {
        Ok(v) => v,
        Err(e) => return Outcome::refused(&e),
    };
    let mut body = json!({"text":s.text,"resume":!s.quiet});
    if s.queue {
        body["delivery"] = "queue".into()
    }
    if s.quiet {
        body["description"] = "coordination context".into()
    }
    let mut url = n.url(if s.quiet { "synthetic" } else { "prompt" });
    if s.directory_query
        && let Some(d) = &n.dir
    {
        url.query_pairs_mut().append_pair("directory", d);
    }
    let response = n
        .client
        .post(url)
        .basic_auth(&n.user, Some(&n.password))
        .json(&body)
        .send();
    let r = match response {
        Ok(r) => r,
        Err(_) => return Outcome::unknown("submission outcome unknown; do not replay"),
    };
    if !r.status().is_success() {
        return Outcome::unknown(&format!(
            "native POST HTTP {}; reconcile without resending",
            r.status().as_u16()
        ));
    }
    let v = match read_json(r) {
        Ok(v) => v,
        Err(e) => return Outcome::unknown(&e),
    };
    if v.get("sessionID")
        .and_then(Value::as_str)
        .is_some_and(|id| id != s.target.session)
    {
        return Outcome::unknown("admission identifies another session");
    }
    Outcome::new(
        "accepted",
        Some(true),
        v["id"].as_str().map(String::from),
        "Native submission accepted; not a read or work receipt.",
    )
}

/// Evidence is an exact first-line marker on a native input, not quoted text
/// in an assistant response. This operation never posts.
pub fn observe(a: &Address, marker: &str) -> Result<Option<(&'static str, Option<String>)>> {
    let n = Native::pinned(a, 15)?;
    for (path, label) in [("message", "history"), ("inbox", "native-inbox")] {
        let mut u = n.url(path);
        if path == "message" {
            u.set_query(Some("limit=100&order=desc"))
        }
        let rows = n.get(u)?;
        for v in rows.as_array().into_iter().flatten() {
            let role = v["type"]
                .as_str()
                .or(v.pointer("/info/role").and_then(Value::as_str));
            if !matches!(role, Some("user" | "synthetic")) {
                continue;
            }
            let text = v["text"]
                .as_str()
                .or(v.pointer("/payload/text").and_then(Value::as_str))
                .or(v.pointer("/parts/0/text").and_then(Value::as_str));
            if text.is_some_and(|s| s.lines().next() == Some(marker)) {
                return Ok(Some((label, v["id"].as_str().map(String::from))));
            }
        }
    }
    Ok(None)
}
