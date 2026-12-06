//! Compatibility with the standalone relay's existing messages/<ID>.json
//! reservation. A durable intent and exclusive lock precede the only POST.
use crate::{Address, Result, Submission, binding, observe, submit};
use serde_json::{Value, json};
use sha2::{Digest, Sha256};
use std::{
    fs::{self, OpenOptions},
    io::Write,
    path::Path,
};

pub fn random_id() -> Result<String> {
    let mut b = [0; 16];
    getrandom::fill(&mut b).map_err(|_| "random ID unavailable")?;
    Ok(format!("msg_{:032x}", u128::from_be_bytes(b)))
}
pub(crate) fn token(v: &str) -> bool {
    !v.is_empty()
        && v.len() <= 96
        && v.as_bytes()[0].is_ascii_alphanumeric()
        && v.bytes()
            .all(|b| b.is_ascii_alphanumeric() || b"._-".contains(&b))
}
// Same canonical object key order as relay-envelope.ps1's Sort-Object;
// these schema keys are ASCII, and PowerShell serializes compact UTF-8.
fn canonical(v: &Value) -> String {
    match v {
        Value::Object(o) => {
            let mut entries = o.iter().collect::<Vec<_>>();
            entries.sort_by_key(|(k, _)| k.to_ascii_lowercase());
            format!(
                "{{{}}}",
                entries
                    .into_iter()
                    .map(|(k, v)| format!("{}:{}", json!(k), canonical(v)))
                    .collect::<Vec<_>>()
                    .join(",")
            )
        }
        Value::Array(a) => format!(
            "[{}]",
            a.iter().map(canonical).collect::<Vec<_>>().join(",")
        ),
        _ => v.to_string(),
    }
}
pub(crate) fn fingerprint(v: &Value) -> String {
    // System.Text.Json/Newtonsoft default string escaping used on the wire by
    // the PowerShell compatibility ledger; divergent hashes fail closed.
    let s = canonical(v)
        .replace('\u{0085}', "\\u0085")
        .replace('\u{2028}', "\\u2028")
        .replace('\u{2029}', "\\u2029");
    format!("{:x}", Sha256::digest(s.as_bytes()))
}
pub(crate) fn save(path: &Path, record: &Value) -> Result<()> {
    let tmp = path.with_extension(format!("{}.tmp", random_id()?));
    let result = (|| {
        let mut f = OpenOptions::new()
            .write(true)
            .create_new(true)
            .open(&tmp)
            .map_err(|_| "cannot create receipt")?;
        f.write_all(record.to_string().as_bytes())
            .and_then(|_| f.sync_all())
            .map_err(|_| "cannot persist receipt")?;
        drop(f);
        fs::rename(&tmp, path).map_err(|_| "cannot replace receipt")?;
        #[cfg(unix)]
        std::fs::File::open(path.parent().unwrap())
            .and_then(|d| d.sync_all())
            .map_err(|_| "cannot flush receipt directory")?;
        Ok(())
    })();
    if result.is_err() {
        let _ = fs::remove_file(tmp);
    }
    result
}
pub struct Message<'a> {
    pub id: &'a str,
    pub text: &'a str,
    pub from: &'a str,
    pub from_address: Option<&'a Address>,
    pub parent: &'a str,
    pub root: &'a str,
    pub quiet: bool,
    pub wake: bool,
}
fn reconcile(record: &mut Value, a: &Address, marker: &str) {
    if matches!(
        record["state"].as_str(),
        Some("unknown" | "prepared" | "attempted")
    ) && let Ok(Some((where_, native))) = observe(a, marker)
    {
        record["state"] = "accepted-reconciled".into();
        record["observedIn"] = where_.into();
        if let Some(id) = native {
            record["nativeReference"] = id.into()
        }
    }
}
pub fn send(state: &Path, a: &Address, m: &Message) -> Result<Value> {
    crate::phonebook::validate(a)?;
    if m.wake && (a.tool != "codex" || m.quiet) {
        return Err("explicit wake is only a native active Codex queue option".into());
    }
    if let Some(src) = m.from_address {
        crate::phonebook::validate(src)?
    }
    if !token(m.id)
        || (!m.parent.is_empty() && !token(m.parent))
        || (!m.root.is_empty() && !token(m.root))
        || m.from.contains(['\n', '\r'])
        || m.text.trim().is_empty()
        || m.text.len() > 128 * 1024
    {
        return Err("invalid message ID, header or body".into());
    }
    if !binding(a).starts_with("rust-") {
        let o = submit(&Submission {
            target: a.clone(),
            text: m.text.into(),
            quiet: m.quiet,
            queue: true,
            directory_query: false,
            timeout_seconds: 30,
        });
        let mut r = json!({"target":a,"messageId":m.id,"state":o.state,"submitted":false,"detail":o.detail});
        if a.tool == "dot" && a.session == "dot-main" {
            r["nativeTool"] = "shared-message_send_message_to_dot".into();
            r["recipient"] = a.session.clone().into();
        }
        return Ok(r);
    }
    let mut sender = json!({});
    if !m.from.is_empty() {
        sender["label"] = m.from.into()
    }
    if let Some(s) = m.from_address {
        sender["address"] = json!(s)
    }
    let delivery = if m.quiet { "context" } else { "active" };
    let mut payload = json!({"target":a,"body":m.text,"sender":sender,"replyTo":m.from_address,"inReplyTo":m.parent,"context":"","delivery":delivery,"wake":m.wake});
    if !m.root.is_empty() {
        payload["correlationId"] = m.root.into()
    }
    let hash = fingerprint(&payload);
    let marker = format!("[relay:{}]", m.id);
    let mut wire = marker.clone();
    if !m.from.is_empty() {
        wire.push_str(&format!("\nfrom: {}", m.from))
    }
    if let Some(s) = m.from_address {
        wire.push_str(&format!("\nreply-to: {}", json!(s)))
    }
    if !m.parent.is_empty() {
        wire.push_str(&format!("\nin-reply-to: {}", m.parent))
    }
    if !m.root.is_empty() {
        wire.push_str(&format!("\ncorrelation-id: {}", m.root))
    }
    wire.push_str("\n\n");
    wire.push_str(m.text);
    let dir = state.join("messages");
    fs::create_dir_all(&dir).map_err(|_| "cannot open receipt store")?;
    let path = dir.join(format!("{}.json", m.id));
    let mut opts = OpenOptions::new();
    opts.create(true).truncate(false).read(true).write(true);
    #[cfg(windows)]
    {
        use std::os::windows::fs::OpenOptionsExt;
        opts.share_mode(0);
    }
    let lock = opts
        .open(path.with_extension("json.lock"))
        .map_err(|_| "receipt busy or inaccessible; no submission")?;
    lock.try_lock().map_err(|_| "receipt busy; no submission")?;
    match fs::read(&path) {
        Ok(b) => {
            let mut r: Value = serde_json::from_slice(&b)
                .map_err(|_| "invalid existing receipt; no submission")?;
            if r["payloadHash"] != hash {
                return Err(
                    "ID already reserved for different payload or destination; no submission"
                        .into(),
                );
            }
            reconcile(&mut r, a, &marker);
            r["repeated"] = true.into();
            save(&path, &r)?;
            return Ok(r);
        }
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => {}
        Err(_) => return Err("cannot read existing receipt; no submission".into()),
    }
    let now = chrono::DateTime::<chrono::Utc>::from(std::time::SystemTime::now()).to_rfc3339();
    let mut r = json!({"schemaVersion":1,"messageId":m.id,"target":a,"sender":sender,"replyTo":m.from_address,"createdAt":now,"attemptedAt":now,
        "inReplyTo":m.parent,"body":m.text,"delivery":delivery,"payloadHash":hash,"marker":marker,
        "state":"unknown","receipt":path,"nativeReference":null,"detail":"Reserved before native submission.",
        "transport":binding(a)});
    if !m.root.is_empty() {
        r["correlationId"] = m.root.into()
    }
    save(&path, &r)?;
    let mut request = Submission {
        target: a.clone(),
        text: wire,
        quiet: m.quiet,
        queue: true,
        directory_query: false,
        timeout_seconds: 30,
    };
    let o = if a.tool == "opencode" {
        submit(&request)
    } else {
        crate::providers::deliver(&mut request, m, &hash)
    };
    r["state"] = json!(o.state);
    r["nativeReference"] = json!(o.native_reference);
    r["detail"] = json!(o.detail);
    reconcile(&mut r, a, &marker);
    save(&path, &r)?;
    Ok(r)
}
pub fn lookup(state: &Path, id: &str) -> Result<Value> {
    if !token(id) {
        return Err("invalid receipt ID".into());
    }
    let p = state.join("messages").join(format!("{id}.json"));
    let mut opts = OpenOptions::new();
    opts.read(true).write(true).create(true).truncate(false);
    #[cfg(windows)]
    {
        use std::os::windows::fs::OpenOptionsExt;
        opts.share_mode(0);
    }
    let lock = opts
        .open(p.with_extension("json.lock"))
        .map_err(|_| "receipt unavailable")?;
    lock.try_lock().map_err(|_| "receipt busy")?;
    let mut r: Value = serde_json::from_slice(&fs::read(&p).map_err(|_| "unknown receipt")?)
        .map_err(|_| "invalid receipt")?;
    if r["messageId"] != id {
        return Err("receipt ID mismatch".into());
    }
    let a: Address =
        serde_json::from_value(r["target"].clone()).map_err(|_| "invalid receipt target")?;
    reconcile(&mut r, &a, &format!("[relay:{id}]"));
    save(&p, &r)?;
    Ok(r)
}
