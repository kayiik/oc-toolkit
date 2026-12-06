//! Source side of the existing connector. The host supplies native identity
//! outside tool arguments. This worker can neither subscribe nor manage sessions.
use crate::{Address, Native, Result, coord::no_links, relay};
use serde_json::{Value, json};
use sha2::{Digest, Sha256};
use std::{
    collections::BTreeMap,
    env, fs,
    io::{BufRead, Read, Write},
    path::{Path, PathBuf},
    time::{Duration, Instant, SystemTime},
};

pub(crate) fn now() -> chrono::DateTime<chrono::Utc> {
    chrono::DateTime::from(SystemTime::now())
}
pub(crate) fn id(prefix: &str, material: &str) -> String {
    format!(
        "{prefix}{}",
        &format!("{:x}", Sha256::digest(material.as_bytes()))[..32]
    )
}
pub(crate) fn valid(s: &str, lo: usize, hi: usize) -> bool {
    (lo..=hi).contains(&s.len())
        && s.bytes()
            .all(|b| b.is_ascii_alphanumeric() || b"._:-".contains(&b))
}
pub(crate) fn load(p: &Path) -> Result<Option<Value>> {
    no_links(p)?;
    match fs::metadata(p) {
        Ok(m) if m.is_file() && m.len() <= 4 << 20 => {
            serde_json::from_slice(&fs::read(p).map_err(|_| "unreadable connector state")?)
                .map(Some)
                .map_err(|_| "invalid connector state".into())
        }
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => Ok(None),
        _ => Err("invalid connector file".into()),
    }
}
pub(crate) fn save(p: &Path, v: &Value) -> Result<()> {
    no_links(p)?;
    fs::create_dir_all(p.parent().ok_or("invalid state path")?)
        .map_err(|_| "cannot create connector state")?;
    relay::save(p, v)
}
// Match the existing bridge's Win32 named mutex rather than introducing a
// second lock namespace for the same durable records.
#[cfg(windows)]
pub(crate) struct Mutex(windows_sys::Win32::Foundation::HANDLE);
#[cfg(windows)]
impl Mutex {
    pub(crate) fn get(root: &Path, key: &str) -> Result<Self> {
        use windows_sys::Win32::{
            Foundation::{CloseHandle, WAIT_ABANDONED, WAIT_OBJECT_0},
            System::Threading::{CreateMutexW, WaitForSingleObject},
        };
        let dir = root
            .to_str()
            .ok_or("invalid state path")?
            .replace('/', "\\")
            .to_lowercase();
        let name: Vec<u16> = format!(
            "Dotbridge-{:X}",
            Sha256::digest(format!("{dir}|{key}").as_bytes())
        )
        .encode_utf16()
        .chain(Some(0))
        .collect();
        unsafe {
            let h = CreateMutexW(std::ptr::null(), 0, name.as_ptr());
            if h.is_null() {
                return Err("connector lock unavailable".into());
            }
            if !matches!(
                WaitForSingleObject(h, 10000),
                WAIT_OBJECT_0 | WAIT_ABANDONED
            ) {
                CloseHandle(h);
                return Err("connector state busy".into());
            }
            Ok(Self(h))
        }
    }
}
#[cfg(windows)]
impl Drop for Mutex {
    fn drop(&mut self) {
        unsafe {
            windows_sys::Win32::System::Threading::ReleaseMutex(self.0);
            windows_sys::Win32::Foundation::CloseHandle(self.0);
        }
    }
}
#[cfg(not(windows))]
pub(crate) struct Mutex(#[allow(dead_code)] fs::File);
#[cfg(not(windows))]
impl Mutex {
    pub(crate) fn get(root: &Path, key: &str) -> Result<Self> {
        let dir = root.join(".locks");
        no_links(&dir)?;
        fs::create_dir_all(&dir).map_err(|_| "cannot create connector lock directory")?;
        let name = format!("{:x}.lock", Sha256::digest(key.as_bytes()));
        let path = dir.join(name);
        no_links(&path)?;
        let f = fs::OpenOptions::new()
            .read(true)
            .write(true)
            .create(true)
            .truncate(false)
            .open(&path)
            .map_err(|_| "connector lock unavailable")?;
        let deadline = Instant::now() + Duration::from_secs(10);
        loop {
            match f.try_lock() {
                Ok(()) => return Ok(Self(f)),
                Err(fs::TryLockError::WouldBlock) if Instant::now() < deadline => {
                    std::thread::sleep(Duration::from_millis(25));
                }
                _ => return Err("connector state busy".into()),
            }
        }
    }
}
struct Source {
    harness: &'static str,
    root: PathBuf,
    session: String,
    dir: String,
    cfg: Value,
}
impl Source {
    fn open(path: &Path) -> Result<Self> {
        let cfg = load(path)?.ok_or("missing profile")?;
        if cfg["schemaVersion"] != 1
            || cfg["messaging"]["enabled"] != true
            || cfg["messaging"]["recipient"] != "dot-main"
        {
            return Err("explicit source disabled or wrong profile".into());
        }
        let session =
            env::var("COORD_MESSAGING_CALLER_SESSION_ID").map_err(|_| "missing native session")?;
        let dir =
            env::var("COORD_MESSAGING_CALLER_DIRECTORY").map_err(|_| "missing native directory")?;
        if !crate::valid_session(&session) || !Path::new(&dir).is_absolute() {
            return Err("invalid native identity".into());
        }
        let policy = cfg["messaging"]["sourcePolicy"]
            .as_str()
            .unwrap_or("pinned");
        if !matches!(policy, "pinned" | "all-sessions") {
            return Err("unknown source policy".into());
        }
        let rows: Vec<_> = cfg["allowlist"]
            .as_array()
            .into_iter()
            .flatten()
            .chain(cfg["messaging"]["sources"].as_array().into_iter().flatten())
            .filter(|v| v["sessionId"] == session)
            .collect();
        if rows.len() > 1
            || rows.first().is_some_and(|v| v["directory"] != dir)
            || rows.is_empty() && policy != "all-sessions"
        {
            return Err("caller outside configured source scope".into());
        }
        let a = Address {
            tool: "opencode".into(),
            session: session.clone(),
            route: json!({"server":cfg["opencode"]["url"],"username":cfg["opencode"]["username"],"passwordEnv":cfg["opencode"]["passwordEnv"],"directory":dir}),
        };
        Native::pinned(&a, 15)?;
        let root = std::path::absolute(
            path.parent().ok_or("missing profile directory")?.join(
                cfg["events"]["stateDirectory"]
                    .as_str()
                    .ok_or("missing state directory")?,
            ),
        )
        .map_err(|_| "invalid state directory")?;
        no_links(&root)?;
        Ok(Self {
            harness: "opencode",
            root,
            session,
            dir,
            cfg,
        })
    }
    fn subscriptions(&self) -> Result<Vec<Value>> {
        let store = load(&self.root.join("subscriptions.json"))?
            .unwrap_or_else(|| json!({"subscriptions":[]}));
        let mut groups = BTreeMap::<(String, String), (bool, String, Value)>::new();
        for s in store["subscriptions"]
            .as_array()
            .ok_or("invalid subscription store")?
        {
            if s["active"] != true
                || s["name"] != "message.to_dot"
                || s["arguments"]["recipient"] != "dot-main"
            {
                continue;
            }
            if s["refreshBefore"].as_str().is_some_and(|t| {
                chrono::DateTime::parse_from_rfc3339(t)
                    .map_or(true, |d| d.timestamp() <= now().timestamp())
            }) {
                continue;
            }
            let only = s["arguments"]["sessionId"].as_str().unwrap_or("");
            if !only.is_empty() && only != self.session {
                continue;
            }
            let sid = s["id"].as_str().ok_or("invalid subscription id")?;
            if !relay::token(sid) {
                return Err("invalid subscription id".into());
            }
            let k = (
                s["principal"].as_str().unwrap_or("").to_string(),
                s["url"]
                    .as_str()
                    .ok_or("missing callback target")?
                    .to_string(),
            );
            if groups
                .get(&k)
                .is_none_or(|old| (only.is_empty(), sid) < (old.0, old.1.as_str()))
            {
                groups.insert(k, (only.is_empty(), sid.to_owned(), s.clone()));
            }
        }
        Ok(groups.into_values().map(|x| x.2).collect())
    }
    fn check_args(v: &Value, keys: &[&str]) -> Result<()> {
        if !v
            .as_object()
            .is_some_and(|o| o.keys().all(|k| keys.contains(&k.as_str())))
        {
            return Err("unexpected or identity-bearing tool arguments".into());
        }
        Ok(())
    }
    fn owned(&self, mid: &str) -> Result<Value> {
        if mid.len() != 35
            || !mid.starts_with("dm_")
            || !mid[3..]
                .bytes()
                .all(|b| b.is_ascii_digit() || (b'a'..=b'f').contains(&b))
        {
            return Err("invalid message ID".into());
        }
        let r = load(&self.root.join("messages").join(format!("{mid}.json")))?
            .ok_or("message not found")?;
        if r["messageId"] != mid
            || r["sessionId"] != self.session
            || r["directory"] != self.dir
            || r["harness"].as_str().unwrap_or("opencode") != self.harness
        {
            return Err("message outside this native source".into());
        }
        Ok(r)
    }
    fn status(&self, mid: &str) -> Result<Value> {
        let r = self.owned(mid)?;
        record_status(&self.root, &r)
    }
}
pub(crate) fn record_status(root: &Path, r: &Value) -> Result<Value> {
    let mid = &r["messageId"];
    let targets = r["queueTargetIds"].as_array();
    let mut delivered = false;
    let mut queued = false;
    let mut failed = false;
    let mut unknown = false;
    let event = r["eventId"].as_str().ok_or("missing event")?;
    if !relay::token(event) {
        return Err("invalid event".into());
    }
    for target in targets.into_iter().flatten() {
        let sub = target
            .as_str()
            .filter(|s| relay::token(s))
            .ok_or("invalid subscription")?;
        if let Some(q) = load(&root.join("outbox").join(format!("{event}__{sub}.json")))? {
            match q["state"].as_str() {
                Some("delivered") => delivered = true,
                Some("pending" | "retry") => queued = true,
                Some("unknown" | "attempted") => unknown = true,
                Some("failed" | "cancelled") => failed = true,
                _ => {}
            }
        }
    }
    let reply = &r["reply"];
    let disp = reply["dispatchState"].as_str().unwrap_or("");
    let answer = !reply.is_null();
    let accepted = matches!(disp, "accepted" | "accepted-reconciled" | "delivered");
    let stage = if delivered {
        "callback-received"
    } else if queued {
        "queued"
    } else if unknown {
        "outcome-unknown"
    } else if failed {
        "failed"
    } else if targets.is_none() {
        "legacy-targets-unrecorded"
    } else if targets.is_some_and(Vec::is_empty) {
        "no-subscription-at-send"
    } else {
        "not-enqueued"
    };
    Ok(
        json!({"messageId":mid,"sessionId":r["sessionId"],"eventId":event,"correlationId":r["correlationId"],"recipient":"dot-main","accepted":true,"acceptedAt":r["acceptedAt"],"queued":queued,"delivered":delivered,"handled":answer,"replyAvailable":answer,"replyRecorded":answer,"reply":reply,"replyDispatchState":disp,"replyAccepted":accepted,"deliveryFailed":failed,"deliveryState":stage,"deliveryUnknown":unknown,"replyDeliveryMode":if r["harness"]=="codex"{"passive-poll"}else{"native-dispatch"},"retryAllowed":false,"state":if accepted{"replied"}else if answer{"reply_pending"}else if delivered{"delivered"}else{"accepted"},"reconcileBeforeRetry":unknown||matches!(disp,"unknown"|"attempted"|"not-observed"),"cloudConnection":"not-observed"}),
    )
}
impl Source {
    fn call(&self, name: &str, a: &Value) -> Result<Value> {
        if name == "get_message_status" || name == "read_reply" {
            Self::check_args(
                a,
                if name == "read_reply" {
                    &["messageId", "waitMs"]
                } else {
                    &["messageId"]
                },
            )?;
            let mid = a["messageId"].as_str().ok_or("missing messageId")?;
            let ms = a["waitMs"].as_u64().unwrap_or(0);
            if ms > 10000 {
                return Err("invalid wait bound".into());
            }
            let end = Instant::now() + Duration::from_millis(ms);
            loop {
                let mut v = self.status(mid)?;
                if name == "get_message_status" {
                    return Ok(v);
                }
                let pending = v["reply"].is_null();
                v["pending"] = pending.into();
                if !pending || Instant::now() >= end {
                    return Ok(v);
                }
                std::thread::sleep(Duration::from_millis(50))
            }
        }
        if name != "send_message_to_dot" {
            return Err("not a source operation".into());
        }
        Self::check_args(
            a,
            &[
                "recipient",
                "text",
                "idempotencyKey",
                "artifactRef",
                "correlationId",
            ],
        )?;
        if a["recipient"] != "dot-main" {
            return Err("unknown native recipient".into());
        }
        let text = a["text"].as_str().ok_or("missing text")?;
        if self.harness == "copilot"
            && (text.encode_utf16().count() > 8000
                || self.cfg["policy"]["maxHops"]
                    .as_u64()
                    .is_none_or(|h| !(1..=2).contains(&h))
                || text.to_ascii_lowercase().contains("[dotbridge-out:"))
        {
            return Err("Copilot source exceeds its reviewed bounds".into());
        }
        let key = a["idempotencyKey"].as_str().ok_or("missing stable key")?;
        let art = a["artifactRef"].as_str().unwrap_or("");
        if !valid(key, 8, 128)
            || text.trim().is_empty()
            || text.encode_utf16().count()
                > self.cfg["policy"]["maxTextChars"]
                    .as_u64()
                    .unwrap_or(0)
                    .min(20000) as usize
            || art.chars().any(char::is_control)
            || art.len() > 512
        {
            return Err("invalid source message".into());
        }
        let cor = a["correlationId"]
            .as_str()
            .map(str::to_owned)
            .unwrap_or_else(|| id("corr_", &format!("{}|{key}", self.session)));
        if !valid(&cor, 1, 96) {
            return Err("invalid correlation".into());
        }
        let mid = id("dm_", &format!("{}|dot-main|{key}", self.session));
        let event = id("evt_", &format!("explicit|{mid}"));
        let p = self.root.join("messages").join(format!("{mid}.json"));
        let at = now().to_rfc3339();
        let lock = Mutex::get(&self.root, "explicit-messages")?;
        let existing = load(&p)?;
        let repeated = existing.is_some();
        let r = if let Some(r) = existing {
            if r["sessionId"] != self.session
                || r["directory"] != self.dir
                || r["harness"].as_str().unwrap_or("opencode") != self.harness
                || r["recipient"] != "dot-main"
                || r["text"] != text
                || r["correlationId"] != cor
                || r["artifactRef"] != art
                || r["idempotencyKey"] != key
            {
                return Err("stable key conflict".into());
            }
            r
        } else {
            let ids: Vec<_> = self
                .subscriptions()?
                .into_iter()
                .map(|v| v["id"].clone())
                .collect();
            if ids.is_empty() && self.cfg["messaging"]["requireRecipientSubscription"] == true {
                return Err("no active recipient subscription".into());
            }
            let r = json!({"schemaVersion":1,"submissionVersion":2,"messageId":mid,"sessionId":self.session,"directory":self.dir,"harness":self.harness,"recipient":"dot-main","text":text,"artifactRef":art,"correlationId":cor,"eventId":event,"idempotencyKey":key,"acceptedAt":at,"reply":null,"queueTargetIds":ids});
            save(&p, &r)?;
            r
        };
        drop(lock);
        if r["submissionVersion"] == 2 && r["reply"].is_null() {
            let _lock = Mutex::get(&self.root, "events")?;
            let active = self.subscriptions()?;
            for sub in active {
                if !r["queueTargetIds"]
                    .as_array()
                    .is_some_and(|v| v.contains(&sub["id"]))
                {
                    continue;
                }
                let sid = sub["id"].as_str().unwrap();
                let path = self
                    .root
                    .join("outbox")
                    .join(format!("{event}__{sid}.json"));
                if load(&path)?.is_some() {
                    continue;
                }
                let summary = text
                    .split_whitespace()
                    .collect::<Vec<_>>()
                    .join(" ")
                    .chars()
                    .take(
                        self.cfg["events"]["summaryMaxChars"]
                            .as_u64()
                            .unwrap_or(400)
                            .min(20000) as usize,
                    )
                    .collect::<String>();
                let ev = json!({"eventId":event,"name":"message.to_dot","timestamp":r["acceptedAt"],"cursor":null,"data":{"messageId":mid,"sessionId":self.session,"recipient":"dot-main","correlationId":cor,"summary":summary,"artifactRef":art,"explicit":true}});
                save(
                    &path,
                    &json!({"schemaVersion":1,"eventId":event,"subscriptionId":sid,"event":ev,"state":"pending","attempts":0,"nextAttemptAt":at,"createdAt":at,"updatedAt":at}),
                )?;
            }
        }
        let mut v = self.status(&mid)?;
        v["deduplicated"] = repeated.into();
        Ok(v)
    }
}
pub fn serve(path: &Path) -> Result<()> {
    let s = Source::open(path)?;
    let stdin = std::io::stdin();
    let mut input = stdin.lock();
    let mut out = std::io::stdout().lock();
    let mut initialized = false;
    loop {
        let mut line = String::new();
        if (&mut input)
            .take(131073)
            .read_line(&mut line)
            .map_err(|_| "invalid source frame")?
            == 0
        {
            return Ok(());
        }
        if line.len() > 131072 {
            return Err("oversized source frame".into());
        }
        let msg: Value = serde_json::from_str(&line).map_err(|_| "invalid source JSON")?;
        if msg["jsonrpc"] != "2.0" {
            return Err("expected JSON-RPC 2.0".into());
        }
        if msg["id"].is_null() {
            continue;
        }
        let res = match msg["method"].as_str() {
            Some("initialize") if !initialized => {
                initialized = true;
                json!({"protocolVersion":"2026-07-28","capabilities":{"tools":{}},"serverInfo":{"name":"oc-toolkit-rust-source","version":env!("CARGO_PKG_VERSION")}})
            }
            Some("tools/call") if initialized => match s.call(
                msg["params"]["name"].as_str().unwrap_or(""),
                &msg["params"]["arguments"],
            ) {
                Ok(v) => {
                    json!({"content":[{"type":"text","text":v.to_string()}],"structuredContent":v})
                }
                Err(e) => json!({"isError":true,"content":[{"type":"text","text":e}]}),
            },
            Some("ping") => json!({}),
            Some("tools/list") if initialized => json!({"tools":crate::codex_hook::source_tools()}),
            _ => {
                writeln!(out,"{}",json!({"jsonrpc":"2.0","id":msg["id"],"error":{"code":-32601,"message":"Unavailable source method"}})).map_err(|_|"source disconnected")?;
                continue;
            }
        };
        writeln!(
            out,
            "{}",
            json!({"jsonrpc":"2.0","id":msg["id"],"result":res})
        )
        .and_then(|_| out.flush())
        .map_err(|_| "source disconnected")?;
    }
}

/// Private one-shot child of the native hook/SDK extension. Not an MCP
/// identity-assertion tool. A producer must check invocation metadata first.
pub fn host_worker(path: &Path, op: &str) -> Result<()> {
    let mut buf = Vec::new();
    std::io::stdin()
        .take(131073)
        .read_to_end(&mut buf)
        .map_err(|_| "invalid native envelope")?;
    if buf.len() > 131072 {
        return Err("oversized native envelope".into());
    }
    let v: Value = serde_json::from_slice(&buf).map_err(|_| "invalid native envelope")?;
    println!("{}", host_call(path, op, v)?);
    Ok(())
}
pub(crate) fn host_call(path: &Path, op: &str, v: Value) -> Result<Value> {
    let b = crate::receiver::Receiver::open(path)?;
    let m = &b.cfg["messaging"];
    if m["enabled"] != true || m["recipient"] != "dot-main" {
        return Err("explicit source disabled".into());
    }
    let (h, session, dir, name, pins) = if op == "dot-codex-worker" {
        Source::check_args(&v, &["source", "operation", "arguments"])?;
        let s = &v["source"];
        Source::check_args(
            s,
            &["harness", "sessionId", "workspace", "turnId", "toolCallId"],
        )?;
        if s["harness"] != "codex"
            || !["turnId", "toolCallId"]
                .iter()
                .all(|k| s[k].as_str().is_some_and(|x| valid(x, 1, 128)))
        {
            return Err("missing native Codex turn/tool binding".into());
        }
        (
            "codex",
            &s["sessionId"],
            &s["workspace"],
            &v["operation"],
            &m["codexSources"],
        )
    } else {
        Source::check_args(
            &v,
            &["harness", "sessionId", "directory", "name", "arguments"],
        )?;
        if v["harness"] != "copilot" {
            return Err("missing Copilot invocation".into());
        }
        (
            "copilot",
            &v["sessionId"],
            &v["directory"],
            &v["name"],
            &m["copilotSources"],
        )
    };
    let session = session.as_str().ok_or("missing caller")?;
    let dir = dir
        .as_str()
        .filter(|x| Path::new(x).is_absolute())
        .ok_or("missing native directory")?;
    let mut entries = pins
        .as_array()
        .into_iter()
        .flatten()
        .filter(|x| x["sessionId"] == session);
    if entries.next().is_none_or(|x| x["directory"] != dir)
        || entries.next().is_some()
        || !valid(session, 8, 128)
    {
        return Err("native caller not uniquely enrolled".into());
    }
    let s = Source {
        root: b.root,
        cfg: b.cfg,
        session: session.into(),
        dir: dir.into(),
        harness: h,
    };
    let result = match s.call(name.as_str().unwrap_or(""), &v["arguments"]) {
        Ok(v) => {
            json!({"isError":false,"structuredContent":v,"content":[{"type":"text","text":v.to_string()}]})
        }
        Err(e) => {
            json!({"isError":true,"structuredContent":{"error":e},"content":[{"type":"text","text":e}]})
        }
    };
    Ok(result)
}
