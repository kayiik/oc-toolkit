//! Read the existing announce/forget registry. Do not create a parallel book.
use crate::{Address, Result};
use serde::Deserialize;
use serde_json::{Value, json};
use std::{fs, path::Path};

#[derive(Deserialize)]
pub struct Participant {
    pub id: String,
    #[serde(default)]
    pub label: String,
    pub address: Address,
}
pub fn validate(a: &Address) -> Result<()> {
    if a.session.is_empty() || a.session.len() > 512 || a.session.chars().any(char::is_control) {
        return Err("invalid native destination".into());
    }
    let fields: &[&str] = match crate::binding(a) {
        "rust-mailbox" => &["path"],
        "rust-webhook" => &["url", "tokenEnv"],
        "rust-opencode" => &["server", "directory", "username", "passwordEnv"],
        "rust-openbot-team" => &[
            "kind",
            "transport",
            "server",
            "serverId",
            "agentId",
            "threadId",
            "sessionFile",
            "tokenEnv",
        ],
        "rust-openbot-local" => &["kind", "transport", "automationDir"],
        "rust-codex" => &[
            "codexPath",
            "codexHome",
            "directory",
            "remote",
            "remoteAuthTokenEnv",
            "nativeRead",
            "experimentalQueue",
        ],
        "native-context-required" => &[],
        _ => return Err("unrecognized registered destination type".into()),
    };
    let r = a.route.as_object().ok_or("route must be an object")?;
    for (k, v) in r {
        if !fields.contains(&k.as_str())
            || !(v.is_boolean() || v.as_str().is_some_and(|s| !s.chars().any(char::is_control)))
        {
            return Err("invalid route field; use credential references only".into());
        }
        if ["server", "url", "remote"].contains(&k.as_str()) {
            let u = reqwest::Url::parse(v.as_str().ok_or("invalid endpoint")?)
                .map_err(|_| "invalid endpoint")?;
            if !u.username().is_empty()
                || u.password().is_some()
                || u.query().is_some()
                || u.fragment().is_some()
            {
                return Err("credential-free endpoint required".into());
            }
        }
    }
    Ok(())
}
pub fn rows(state: &Path) -> Result<Vec<Value>> {
    match fs::read(state.join("participants.json")) {
        Ok(b) => serde_json::from_slice(&b).map_err(|_| "invalid participant registry".into()),
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => Ok(vec![]),
        Err(_) => Err("cannot read participant registry".into()),
    }
}
pub fn update(state: &Path, selector: &str, address: Option<Address>) -> Result<Value> {
    fs::create_dir_all(state).map_err(|_| "cannot create participant directory")?;
    let mut opts = fs::OpenOptions::new();
    opts.write(true).read(true).create(true).truncate(false);
    #[cfg(windows)]
    {
        use std::os::windows::fs::OpenOptionsExt;
        opts.share_mode(0);
    }
    let lock = opts
        .open(state.join("participants.lock"))
        .map_err(|_| "phonebook is busy")?;
    lock.try_lock().map_err(|_| "phonebook is busy")?;
    let mut rows = rows(state)?;
    let result = if let Some(a) = address {
        validate(&a)?;
        if a.session.trim().is_empty()
            || a.tool.is_empty()
            || !a.route.is_object()
            || selector.contains(['\r', '\n'])
        {
            return Err("invalid address or label".into());
        }
        let id = format!("p_{}", &crate::relay::fingerprint(&json!(a))[..20]);
        let pos = rows.iter().position(|r| r["id"] == id);
        let mut row = pos.map(|i| rows.remove(i)).unwrap_or_else(|| json!({}));
        row["id"] = id.into();
        row["address"] = json!(a);
        if !selector.is_empty() {
            row["label"] = selector.into()
        }
        row["lastSeen"] = chrono::DateTime::<chrono::Utc>::from(std::time::SystemTime::now())
            .to_rfc3339()
            .into();
        rows.push(row.clone());
        row
    } else {
        let book = load(state)?;
        let dest = resolve(&book, selector)?;
        let id = &book
            .iter()
            .find(|x| &x.address == dest)
            .ok_or("missing participant")?
            .id;
        rows.retain(|r| r["id"] != *id);
        json!({"removed":id,"nativeSessionStopped":false})
    };
    crate::relay::save(&state.join("participants.json"), &json!(rows))?;
    Ok(result)
}
pub fn load(state: &Path) -> Result<Vec<Participant>> {
    let data = fs::read(state.join("participants.json"))
        .map_err(|_| "participant registry unavailable; use the existing announce command")?;
    serde_json::from_slice(&data).map_err(|_| "invalid participant registry".into())
}
pub fn resolve<'a>(book: &'a [Participant], key: &str) -> Result<&'a Address> {
    if key.trim().is_empty() {
        return Err("empty participant selector".into());
    }
    let mut it = book
        .iter()
        .filter(|p| p.id == key || p.label == key || p.address.session == key);
    let a = it.next().ok_or("unknown participant")?;
    if it.next().is_some() {
        return Err("ambiguous participant; use its unique registration ID".into());
    }
    Ok(&a.address)
}
