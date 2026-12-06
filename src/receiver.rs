//! Receiver MCP, separate from host-bound source tools. Management routes come
//! only from the allowlist. An explicit return uses the persisted source.
use crate::{
    Address, Native, Result, Submission, callback,
    coord::no_links,
    dot_source::{Mutex, id, load, now, record_status, save, valid},
    relay,
};
use serde_json::{Value, json};
use sha2::{Digest, Sha256};
use std::{
    io::{BufRead, Read, Write},
    path::{Path, PathBuf},
};
pub(crate) const STANDARD: &str = "2025-11-25";
pub(crate) const EVENTS: &str = "2026-07-28";
pub(crate) struct Receiver {
    profile: PathBuf,
    pub(crate) cfg: Value,
    pub(crate) root: PathBuf,
}
fn field<'a>(v: &'a Value, k: &str) -> Result<&'a str> {
    v[k].as_str()
        .filter(|s| !s.is_empty())
        .ok_or_else(|| format!("missing or invalid {k}"))
}
fn arg_bool(v: &Value, k: &str, default: bool) -> Result<bool> {
    v.get(k).map_or(Ok(default), |x| {
        x.as_bool().ok_or_else(|| format!("invalid {k}"))
    })
}
fn only(v: &Value, keys: &[&str]) -> Result<()> {
    if v.as_object()
        .is_some_and(|o| o.keys().all(|k| keys.contains(&k.as_str())))
    {
        Ok(())
    } else {
        Err("unexpected tool arguments".into())
    }
}
fn text_of(v: &Value) -> String {
    v["parts"]
        .as_array()
        .into_iter()
        .flatten()
        .filter(|p| p["type"] == "text")
        .filter_map(|p| p["text"].as_str())
        .collect::<Vec<_>>()
        .join("\n")
}
fn form(names: &[&str], required: &[&str]) -> Value {
    let mut p = json!({});
    for &k in names {
        p[k] = match k {
            "limit" => json!({"type":"integer","minimum":1,"maximum":100}),
            "quiet" | "wake" => json!({"type":"boolean"}),
            "messageId" => json!({"type":"string","pattern":"^dm_[a-f0-9]{32}$"}),
            "idempotencyKey" => json!({"type":"string","pattern":"^[A-Za-z0-9._:-]{8,128}$"}),
            _ => json!({"type":"string"}),
        }
    }
    json!({"type":"object","properties":p,"required":required,"additionalProperties":false})
}
fn tools(explicit: bool) -> Vec<Value> {
    let mut v = vec![];
    for (name, desc, args, required) in [
        (
            "sessions_list",
            "List pinned management sessions.",
            &[][..],
            &[][..],
        ),
        (
            "session_read",
            "Read bounded history from a management pin.",
            &["sessionId", "limit"],
            &["sessionId"],
        ),
        (
            "session_send",
            "Send once to a pinned session.",
            &[
                "sessionId",
                "text",
                "idempotencyKey",
                "quiet",
                "correlationId",
            ],
            &["sessionId", "text", "idempotencyKey"],
        ),
        (
            "session_reconcile",
            "Inspect native evidence without sending.",
            &["sessionId", "idempotencyKey"],
            &["sessionId", "idempotencyKey"],
        ),
        (
            "message_read",
            "Read an explicit message and its receipt.",
            &["messageId"],
            &["messageId"],
        ),
        (
            "message_reply",
            "Return to the saved origin of one explicit message.",
            &["messageId", "text", "idempotencyKey", "wake"],
            &["messageId", "text", "idempotencyKey"],
        ),
    ] {
        if explicit || !name.starts_with("message_") {
            v.push(json!({"name":name,"description":desc,"inputSchema":form(args,required)}))
        }
    }
    v
}
impl Receiver {
    pub(crate) fn open(path: &Path) -> Result<Self> {
        let path = std::path::absolute(path).map_err(|_| "invalid profile path")?;
        let cfg = load(&path)?.ok_or("missing receiver profile")?;
        if cfg["schemaVersion"] != 1 || !cfg["allowlist"].is_array() {
            return Err("invalid management profile".into());
        }
        let root = std::path::absolute(
            path.parent()
                .ok_or("missing profile directory")?
                .join(field(&cfg["events"], "stateDirectory")?),
        )
        .map_err(|_| "invalid connector root")?;
        no_links(&root)?;
        Ok(Self {
            profile: path,
            cfg,
            root,
        })
    }
    fn address(&self, s: &str, dir: &str) -> Result<Address> {
        if !crate::valid_session(s) || !Path::new(dir).is_absolute() {
            return Err("invalid native origin".into());
        }
        let oc = &self.cfg["opencode"];
        Ok(Address {
            tool: "opencode".into(),
            session: s.into(),
            route: json!({"server":field(oc,"url")?,"directory":dir,"username":field(oc,"username")?,"passwordEnv":field(oc,"passwordEnv")?}),
        })
    }
    pub(crate) fn pin(&self, s: &str) -> Result<Address> {
        let mut matches = self.cfg["allowlist"]
            .as_array()
            .unwrap()
            .iter()
            .filter(|v| v["sessionId"] == s);
        let v = matches
            .next()
            .ok_or("session outside management allowlist")?;
        if matches.next().is_some() {
            return Err("ambiguous management route".into());
        }
        self.address(s, field(v, "directory")?)
    }
    pub(crate) fn recent(&self, a: &Address, limit: u64) -> Result<Value> {
        let n = Native::pinned(a, 15)?;
        let mut u = n.url("message");
        u.query_pairs_mut()
            .append_pair("limit", &limit.to_string())
            .append_pair("order", "desc")
            .append_pair("directory", field(&a.route, "directory")?);
        let v = n.get(u)?;
        if !v.is_array() {
            return Err("invalid native history".into());
        }
        Ok(v)
    }
    fn dispatch(&self, a: &Address, key: &str, input: Option<(&str, bool, &str)>) -> Result<Value> {
        if !valid(key, 8, 128) {
            return Err("invalid idempotency key".into());
        }
        let rid = id("req_", &format!("{}|{key}", a.session));
        let file = self.root.join("dispatch").join(format!("{rid}.json"));
        let _lock = Mutex::get(&self.root, &format!("dispatch-{rid}"))?;
        let existing = load(&file)?;
        let repeated = existing.is_some();
        let hash = |s: &str| format!("{:x}", Sha256::digest(s.as_bytes()));
        let mut r = if let Some(mut r) = existing {
            if r["requestId"] != rid
                || r["sessionId"] != a.session
                || r["directory"] != a.route["directory"]
                || r["idempotencyKey"] != key
                || r.get("target").is_some_and(|x| x != &json!(a))
            {
                return Err("dispatch receipt origin changed".into());
            }
            if let Some((text, quiet, cor)) = input
                && (r["textSha256"] != hash(text)
                    || r["quiet"] != quiet
                    || r.get("correlationId").is_some_and(|c| c != cor))
            {
                return Err("idempotency key conflict".into());
            }
            if matches!(
                r["state"].as_str(),
                Some("prepared" | "attempted" | "unknown" | "not-observed")
            ) && crate::observe(a, field(&r, "marker")?)
                .ok()
                .flatten()
                .is_some()
            {
                r["state"] = "accepted-reconciled".into();
                r["reconciledAt"] = now().to_rfc3339().into();
                save(&file, &r)?
            }
            r
        } else {
            let (text, quiet, cor) =
                input.ok_or("no dispatch receipt for this management route")?;
            let max = self.cfg["policy"]["maxTextChars"]
                .as_u64()
                .unwrap_or(0)
                .min(20000);
            if text.trim().is_empty()
                || text.encode_utf16().count() as u64 > max
                || text.to_ascii_lowercase().contains("[dotbridge-out:")
                || !cor.is_empty() && !valid(cor, 1, 96)
            {
                return Err("invalid bounded text or correlation".into());
            }
            let mut root = if cor.is_empty() {
                relay::random_id()?
            } else {
                cor.into()
            };
            let mut hop = 1u64;
            if let Some((_, tail)) = text.split_once("[dotbridge-in:") {
                let mut words = tail
                    .split_once(']')
                    .ok_or("invalid inbound marker")?
                    .0
                    .split_whitespace();
                let _ = words.next();
                root = words
                    .next()
                    .and_then(|x| x.strip_prefix("root:"))
                    .filter(|x| valid(x, 1, 96))
                    .ok_or("invalid inbound root")?
                    .to_owned();
                hop = words
                    .next()
                    .and_then(|x| x.strip_prefix("hop:"))
                    .and_then(|s| s.parse::<u64>().ok())
                    .and_then(|v| v.checked_add(1))
                    .ok_or("invalid inbound hop")?;
                if words.next().is_some() {
                    return Err("invalid inbound marker".into());
                }
            }
            let max_hops = self.cfg["policy"]["maxHops"]
                .as_u64()
                .filter(|x| (1..=10).contains(x))
                .ok_or("invalid maxHops")?;
            if hop > max_hops
                || self
                    .recent(a, 100)?
                    .as_array()
                    .unwrap()
                    .iter()
                    .map(text_of)
                    .any(|s| {
                        s.split(&format!("root:{root} hop:")).skip(1).any(|x| {
                            x.split(']')
                                .next()
                                .and_then(|n| n.parse::<u64>().ok())
                                .is_some_and(|h| h >= max_hops)
                        })
                    })
            {
                return Err("bridge hop limit reached".into());
            }
            let marker = format!("[dotbridge-out:{rid} root:{root} hop:{hop}]");
            let mut r = json!({"schemaVersion":1,"requestId":rid,"sessionId":a.session,"idempotencyKey":key,"directory":a.route["directory"],"target":a,"receipt":file,"quiet":quiet,"rootId":root,"correlationId":cor,"hop":hop,"marker":marker,"textSha256":hash(text),"state":"attempted","attemptedAt":now().to_rfc3339()});
            save(&file, &r)?;
            let outcome = crate::submit(&Submission {
                target: a.clone(),
                text: format!("{marker}\n{text}"),
                quiet,
                queue: true,
                directory_query: true,
                timeout_seconds: 15,
            });
            r["state"] = outcome.state.into();
            r["nativeReference"] = json!(outcome.native_reference);
            r["detail"] = outcome.detail.into();
            save(&file, &r)?;
            r
        };
        r["deduplicated"] = repeated.into();
        r["accepted"] = matches!(
            r["state"].as_str(),
            Some("accepted" | "accepted-reconciled")
        )
        .into();
        r["retryAllowed"] = false.into();
        r.as_object_mut().unwrap().remove("target");
        Ok(r)
    }
    fn explicit(&self, name: &str, args: &Value) -> Result<Value> {
        if self.cfg["messaging"]["enabled"] != true
            || self.cfg["messaging"]["recipient"] != "dot-main"
        {
            return Err("receiver messaging disabled".into());
        }
        let mid = field(args, "messageId")?;
        if !mid.strip_prefix("dm_").is_some_and(|s| {
            s.len() == 32
                && s.bytes()
                    .all(|b| b.is_ascii_digit() || (b'a'..=b'f').contains(&b))
        }) {
            return Err("invalid messageId".into());
        }
        let _lock = Mutex::get(&self.root, &format!("reply-{mid}"))?;
        let path = self.root.join("messages").join(format!("{mid}.json"));
        let mut r = load(&path)?.ok_or("message not found")?;
        let sid = field(&r, "sessionId")?.to_owned();
        let dir = field(&r, "directory")?.to_owned();
        if r["messageId"] != mid || r["recipient"] != "dot-main" || !Path::new(&dir).is_absolute() {
            return Err("invalid source record".into());
        }
        let harness = r["harness"].as_str().unwrap_or("opencode").to_owned();
        let m = &self.cfg["messaging"];
        let pins: Vec<_> = match harness.as_str() {
            "codex" => vec![&m["codexSources"]],
            "opencode" => vec![&self.cfg["allowlist"], &m["sources"]],
            "copilot" => vec![&m["copilotSources"]],
            _ => return Err("unknown source harness".into()),
        }
        .into_iter()
        .filter_map(Value::as_array)
        .flatten()
        .filter(|v| v["sessionId"] == sid)
        .collect();
        if pins.len() > 1
            || pins.first().is_some_and(|p| p["directory"] != dir)
            || pins.is_empty()
                && !(harness == "opencode"
                    && m["sourcePolicy"] == "all-sessions"
                    && crate::valid_session(&sid))
        {
            return Err("source origin no longer enrolled".into());
        }
        if name == "message_read" {
            only(args, &["messageId"])?;
            let mut status = record_status(&self.root, &r)?;
            status["text"] = r["text"].clone();
            status["artifactRef"] = r["artifactRef"].clone();
            return Ok(status);
        }
        only(args, &["messageId", "text", "idempotencyKey", "wake"])?;
        let text = field(args, "text")?;
        let key = field(args, "idempotencyKey")?;
        let wake = arg_bool(args, "wake", false)?;
        if !valid(key, 8, 128)
            || text.trim().is_empty()
            || text.encode_utf16().count() as u64
                > self.cfg["policy"]["maxTextChars"]
                    .as_u64()
                    .unwrap_or(0)
                    .min(20000)
                    .saturating_sub(256)
        {
            return Err("invalid reply text or key".into());
        }
        if harness == "codex" && wake {
            return Err("unsupported source reply mode".into());
        }
        if r["reply"].is_null() {
            r["reply"] = json!({"text":text,"idempotencyKey":key,"wake":wake,"repliedAt":now().to_rfc3339(),"dispatchState":"prepared"});
            save(&path, &r)?
        } else if r["reply"]["text"] != text
            || r["reply"]["idempotencyKey"] != key
            || r["reply"]["wake"] != wake
        {
            return Err("reply conflicts with recorded return".into());
        }
        let rid = id("reply_", &format!("{mid}|{key}"));
        let d = if harness == "codex" {
            json!({"state":"available-passive","requestId":rid})
        } else if harness == "copilot" {
            let cor = field(&r, "correlationId")?;
            crate::copilot::reply(
                &self.profile,
                &self.root,
                &r,
                &rid,
                &format!("[dot reply message:{mid} correlation:{cor}]\n{text}"),
                wake,
            )?
        } else {
            let a = self.address(&sid, &dir)?;
            let cor = field(&r, "correlationId")?;
            self.dispatch(
                &a,
                &rid,
                Some((
                    &format!("[dot reply message:{mid} correlation:{cor}]\n{text}"),
                    !wake,
                    cor,
                )),
            )?
        };
        r["reply"]["dispatchState"] = d["state"].clone();
        r["reply"]["dispatchRequestId"] = d["requestId"].clone();
        save(&path, &r)?;
        record_status(&self.root, &r)
    }
    fn tool(&self, name: &str, v: &Value, events: bool) -> Result<Value> {
        if name == "sessions_list" {
            only(v, &[])?;
            let mut rows = vec![];
            for entry in self.cfg["allowlist"].as_array().unwrap() {
                let mut row = entry.clone();
                let res = self
                    .pin(field(entry, "sessionId")?)
                    .and_then(|a| Native::pinned(&a, 15));
                if let Err(e) = res {
                    row["error"] = e.into()
                }
                rows.push(row)
            }
            return Ok(json!({"allowlistOnly":true,"sessions":rows}));
        }
        if matches!(name, "message_read" | "message_reply") && events {
            return self.explicit(name, v);
        }
        let a = self.pin(field(v, "sessionId")?)?;
        match name {
            "session_send" => {
                only(
                    v,
                    &[
                        "sessionId",
                        "text",
                        "idempotencyKey",
                        "quiet",
                        "correlationId",
                    ],
                )?;
                self.dispatch(
                    &a,
                    field(v, "idempotencyKey")?,
                    Some((
                        field(v, "text")?,
                        arg_bool(v, "quiet", false)?,
                        v.get("correlationId")
                            .map_or(Ok(""), |x| x.as_str().ok_or("invalid correlationId"))?,
                    )),
                )
            }
            "session_reconcile" => {
                only(v, &["sessionId", "idempotencyKey"])?;
                self.dispatch(&a, field(v, "idempotencyKey")?, None)
            }
            "session_read" => {
                only(v, &["sessionId", "limit"])?;
                let max = self.cfg["policy"]["maxReadMessages"]
                    .as_u64()
                    .filter(|x| (1..=100).contains(x))
                    .ok_or("invalid maxReadMessages")?;
                let n = v
                    .get("limit")
                    .map_or(Ok(max), |x| x.as_u64().ok_or("invalid read limit"))?
                    .clamp(1, max);
                let limit = self.cfg["policy"]["maxReadChars"]
                    .as_u64()
                    .filter(|x| (1..=8000).contains(x))
                    .ok_or("invalid maxReadChars")?;
                let mut rows = vec![];
                let mut skipped = 0;
                for item in self
                    .recent(&a, n)?
                    .as_array()
                    .unwrap()
                    .iter()
                    .take(n as usize)
                {
                    let text = text_of(item);
                    if text.contains("[dotbridge-out:") {
                        skipped += 1;
                        continue;
                    }
                    let i = &item["info"];
                    rows.push(json!({"messageId":i["id"],"role":i["role"],"finish":i["finish"],"errorCode":i["error"]["name"],"text":text.chars().take(limit as usize).collect::<String>(),"tools":item["parts"].as_array().into_iter().flatten().filter(|p|p["type"]=="tool").map(|p|json!({"tool":p["tool"],"status":p["state"]["status"]})).collect::<Vec<_>>()}))
                }
                Ok(
                    json!({"sessionId":a.session,"count":rows.len(),"skippedOutbound":skipped,"messages":rows}),
                )
            }
            _ => Err("tool unavailable to receiver".into()),
        }
    }
}
#[derive(Default)]
pub(crate) struct Connection {
    version: Option<&'static str>,
    ready: bool,
}
fn error(id: &Value, code: i32, detail: &str) -> Value {
    json!({"jsonrpc":"2.0","id":id,"error":{"code":code,"message":detail}})
}
impl Connection {
    pub(crate) fn handle(&mut self, b: &Receiver, m: &Value, principal: &str) -> Option<Value> {
        let rid = &m["id"];
        let method = m["method"].as_str().unwrap_or("");
        let p = &m["params"];
        if !m.is_object() || m["jsonrpc"] != "2.0" {
            return Some(error(rid, -32600, "Expected one JSON-RPC 2.0 object"));
        }
        if rid.is_null() {
            if method == "notifications/initialized" && self.version.is_some() {
                self.ready = true
            }
            return None;
        }
        let standard = self.version == Some(STANDARD);
        let explicit =
            b.cfg["messaging"]["enabled"] == true && b.cfg["messaging"]["recipient"] == "dot-main";
        let server = json!({"name":"oc-toolkit","version":env!("CARGO_PKG_VERSION")});
        let result = match method {
            "initialize" => {
                if self.version.is_some() {
                    return Some(error(rid, -32600, "Already initialized"));
                }
                let std = p["protocolVersion"] == STANDARD;
                if std
                    && (!p["capabilities"].is_object()
                        || field(&p["clientInfo"], "name").is_err()
                        || field(&p["clientInfo"], "version").is_err())
                {
                    return Some(error(rid, -32602, "Invalid standard initialize"));
                }
                self.version = Some(if std { STANDARD } else { EVENTS });
                Ok(
                    json!({"protocolVersion":self.version,"capabilities":if std{json!({"tools":{}})}else{json!({"tools":{},"events":{}})},"serverInfo":server}),
                )
            }
            "ping" => Ok(json!({})),
            _ if standard && !self.ready => {
                return Some(error(rid, -32002, "Initialize the connection first"));
            }
            "tools/list" => Ok(json!({"tools":tools(!standard&&explicit)})),
            "tools/call" => {
                let name = p["name"].as_str().unwrap_or("");
                if !tools(!standard && explicit)
                    .iter()
                    .any(|t| t["name"] == name)
                {
                    return Some(error(rid, -32602, "Unknown receiver tool"));
                }
                Ok(
                    match b.tool(name, p.get("arguments").unwrap_or(&json!({})), !standard) {
                        Ok(v) => {
                            json!({"content":[{"type":"text","text":v.to_string()}],"structuredContent":v,"isError":false})
                        }
                        Err(e) => json!({"content":[{"type":"text","text":e}],"isError":true}),
                    },
                )
            }
            "resources/list" => Ok(json!({"resources":[]})),
            "prompts/list" => Ok(json!({"prompts":[]})),
            "server/discover" if !standard => Ok(
                json!({"resultType":"complete","supportedVersions":[EVENTS,STANDARD],"serverInfo":server,"capabilities":{"events":{},"tools":{}}}),
            ),
            "events/list" if !standard => {
                Ok(json!({"events":crate::events::definitions(&b.cfg,explicit)}))
            }
            "events/subscribe" | "events/unsubscribe" if !standard => callback::subscribe(
                &b.cfg,
                &b.root,
                principal,
                p,
                method == "events/unsubscribe",
            ),
            _ => return Some(error(rid, -32601, "Unsupported receiver method")),
        };
        Some(match result {
            Ok(v) => json!({"jsonrpc":"2.0","id":rid,"result":v}),
            Err(e) => error(rid, -32015, &e),
        })
    }
}
pub fn run(action: &str, path: &Path) -> Result<()> {
    let b = Receiver::open(path)?;
    if matches!(action, "dot-poll" | "dot-tick") {
        let poll = crate::events::poll(&b)?;
        println!(
            "{}",
            if action == "dot-poll" {
                poll
            } else {
                json!({"poll":poll,"delivery":callback::deliver(&b.cfg,&b.root)?})
            }
        );
        return Ok(());
    }
    if action == "dot-deliver" {
        println!("{}", callback::deliver(&b.cfg, &b.root)?);
        return Ok(());
    }
    let mut c = Connection::default();
    let mut input = std::io::stdin().lock();
    let mut out = std::io::stdout().lock();
    loop {
        let mut line = String::new();
        let n = (&mut input)
            .take(1048577)
            .read_line(&mut line)
            .map_err(|_| "unreadable MCP frame")?;
        if n == 0 {
            return Ok(());
        }
        if n > 1048576 {
            return Err("oversized MCP frame".into());
        }
        let response = match serde_json::from_str(&line) {
            Ok(v) => c.handle(&b, &v, "local-stdio"),
            Err(_) => Some(error(&Value::Null, -32700, "Parse error")),
        };
        if let Some(v) = response {
            writeln!(out, "{v}")
                .and_then(|_| out.flush())
                .map_err(|_| "receiver disconnected")?
        }
    }
}
