use crate::{Address, Result, providers, relay};
use serde_json::{Value, json};
use std::{
    collections::{BTreeMap, HashSet},
    fs,
    path::Path,
};

fn wire(s: &str) -> Option<Value> {
    let (line, mut rest) = s.split_once('\n')?;
    let id = line
        .trim_end_matches('\r')
        .strip_prefix("[relay:")?
        .strip_suffix(']')?;
    if !relay::token(id) {
        return None;
    }
    let mut v = json!({"id":id});
    let mut seen = HashSet::new();
    loop {
        let (l, r) = rest.split_once('\n')?;
        rest = r;
        let l = l.trim_end_matches('\r');
        if l.is_empty() {
            break;
        }
        let (k, value) = l.split_once(": ")?;
        if !seen.insert(k) {
            return None;
        }
        match k {
            "from" => v["from"] = value.into(),
            "in-reply-to" => v["inReplyTo"] = value.into(),
            "correlation-id" => v["correlationId"] = value.into(),
            "reply-to" => {
                let a: Address = serde_json::from_str(value).ok()?;
                v["replyTo"] = json!(a)
            }
            "context" => {}
            _ => return None,
        }
    }
    if rest.trim().is_empty() {
        return None;
    }
    v["text"] = rest.into();
    Some(v)
}
pub fn receive(state: &Path, target: &Address) -> Result<Value> {
    let mut rows = Vec::new();
    if target.tool == "opencode" {
        let n = crate::Native::pinned(target, 30)?;
        let mut u = n.url("message");
        u.set_query(Some("limit=100&order=desc"));
        for (where_, v) in [
            ("history", n.get(u)?),
            ("native-inbox", n.get(n.url("inbox"))?),
        ] {
            for r in v.as_array().into_iter().flatten() {
                rows.push((where_, r.clone()))
            }
        }
    } else {
        let v = providers::inbox(target)?;
        for r in v.as_array().into_iter().flatten() {
            rows.push((
                if target.tool == "mailbox" {
                    "mailbox"
                } else {
                    "native-thread"
                },
                r.clone(),
            ))
        }
    }
    let mut result = BTreeMap::new();
    for (where_, row) in rows {
        let v = if target.tool == "mailbox" {
            row.clone()
        } else {
            let role = row
                .get("author")
                .or(row.get("type"))
                .or(row.pointer("/info/role"))
                .and_then(Value::as_str);
            if !matches!(role, Some("user" | "synthetic")) {
                continue;
            }
            let text = row["text"]
                .as_str()
                .or(row.pointer("/payload/text").and_then(Value::as_str))
                .or(row.pointer("/parts/0/text").and_then(Value::as_str));
            let Some(m) = text.and_then(wire) else {
                continue;
            };
            m
        };
        let Some(id) = v["id"].as_str().filter(|s| relay::token(s)) else {
            continue;
        };
        let from = v["from"].as_str().unwrap_or("");
        let parent = v["inReplyTo"].as_str().unwrap_or("");
        let root = v["correlationId"].as_str().unwrap_or("");
        let addr = &v["replyTo"];
        let source = if addr.is_null() {
            json!({"label":from})
        } else {
            json!({"address":addr})
        };
        let hash = relay::fingerprint(
            &json!({"target":target,"sender":from,"replyTo":addr,"body":v["text"],"inReplyTo":parent,"correlationId":root}),
        );
        let dir = state
            .join("incoming")
            .join(relay::fingerprint(&json!(target)))
            .join(relay::fingerprint(&source));
        fs::create_dir_all(&dir).map_err(|_| "cannot create incoming directory")?;
        let path = dir.join(format!("{id}.json"));
        let mut opt = fs::OpenOptions::new();
        opt.read(true).write(true).create(true).truncate(false);
        #[cfg(windows)]
        {
            use std::os::windows::fs::OpenOptionsExt;
            opt.share_mode(0);
        }
        let lock = opt
            .open(path.with_extension("json.lock"))
            .map_err(|_| "incoming receipt busy")?;
        lock.try_lock().map_err(|_| "incoming receipt busy")?;
        let rec = match fs::read(&path) {
            Ok(bytes) => {
                let r: Value =
                    serde_json::from_slice(&bytes).map_err(|_| "invalid saved receipt")?;
                if r["payloadHash"] != hash {
                    return Err("incoming ID conflicts with an observed payload".into());
                }
                r
            }
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => {
                let native = row.get("id").or(row.pointer("/info/id"));
                let r = json!({"schemaVersion":1,"direction":"incoming","messageId":id,"target":target,"sender":{"label":from,"address":addr,"attested":false},
                    "replyTo":addr,"inReplyTo":parent,"correlationId":root,"body":v["text"],"state":"received","payloadHash":hash,"receipt":path,"observedIn":where_,"nativeReference":native,
                    "receivedAt":chrono::DateTime::<chrono::Utc>::from(std::time::SystemTime::now()).to_rfc3339()});
                relay::save(&path, &r)?;
                r
            }
            Err(_) => return Err("cannot read incoming receipt".into()),
        };
        result.insert(path, rec);
    }
    Ok(json!(result.into_values().collect::<Vec<_>>()))
}
