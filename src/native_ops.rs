//! Explicit native session actions; the Rust client never opens a terminal or
//! selects an arbitrary session. Creation uses a durable per-request receipt.
use crate::{Address, Native, Result, read_json, relay};
use serde_json::{Value, json};
use std::{fs, path::Path};
pub fn run(
    cmd: &str,
    a: &Address,
    state: &Path,
    id: &str,
    title: &str,
    yes: bool,
) -> Result<Value> {
    if a.tool != "opencode" {
        return Err("this native management action needs an exact OpenCode address".into());
    }
    let n = Native::pinned(a, 30)?;
    let mut list = n.base.clone();
    list.set_path("/api/session");
    match cmd {
        "read" => {
            let mut u = n.url("message");
            u.set_query(Some("limit=100&order=desc"));
            n.get(u)
        }
        "status" => status(&n, a),
        "attach" | "resume" => {
            let mut args = vec![
                "opencode",
                "--server",
                a.route["server"]
                    .as_str()
                    .unwrap()
                    .trim_end_matches('/')
                    .trim_end_matches("/api"),
                "--session",
                &a.session,
            ];
            if let Some(d) = &n.dir {
                args.push(d)
            }
            Ok(json!({"argv":args,"opened":false}))
        }
        "discover" => {
            if let Some(d) = &n.dir {
                list.query_pairs_mut().append_pair("directory", d);
            }
            n.get(list)
        }
        "interrupt" | "delete-session" => {
            if !yes {
                return Err("this native mutation requires explicit --yes".into());
            }
            let req = if cmd == "interrupt" {
                let mut u = n.url("interrupt");
                u.set_query(Some("resume=false"));
                n.client.post(u)
            } else {
                n.client.delete(n.base.clone())
            };
            let r = req
                .basic_auth(&n.user, Some(&n.password))
                .send()
                .map_err(|_| "unknown native mutation outcome; inspect before retry")?;
            if !r.status().is_success() {
                return Err(format!(
                    "unknown mutation outcome: HTTP {}; no retry",
                    r.status().as_u16()
                ));
            }
            Ok(json!({"target":a,"state":"accepted","registryChanged":false}))
        }
        "create" => {
            if !relay::token(id) {
                return Err("creation requires a stable --id".into());
            }
            let directory = n.dir.as_ref().ok_or("native directory required")?;
            let dir = state.join("creations");
            fs::create_dir_all(&dir).map_err(|_| "cannot open creation store")?;
            let path = dir.join(format!("{id}.json"));
            let mut opts = fs::OpenOptions::new();
            opts.read(true).write(true).create(true).truncate(false);
            #[cfg(windows)]
            {
                use std::os::windows::fs::OpenOptionsExt;
                opts.share_mode(0);
            }
            let lock = opts
                .open(path.with_extension("json.lock"))
                .map_err(|_| "creation receipt busy")?;
            lock.try_lock().map_err(|_| "creation receipt busy")?;
            let hash = relay::fingerprint(
                &json!({"server":a.route["server"],"directory":directory,"title":title}),
            );
            match fs::read(&path) {
                Ok(b) => {
                    let v: Value =
                        serde_json::from_slice(&b).map_err(|_| "invalid existing receipt")?;
                    if v["inputHash"] != hash {
                        return Err("creation key conflict".into());
                    }
                    return Ok(v);
                }
                Err(e) if e.kind() == std::io::ErrorKind::NotFound => {}
                Err(_) => return Err("cannot inspect creation receipt".into()),
            }
            let mut v = json!({"requestId":id,"state":"unknown","server":a.route["server"],"directory":directory,"title":title,"inputHash":hash,"receipt":path});
            relay::save(&path, &v)?;
            if let Ok(r) = n
                .client
                .post(list)
                .basic_auth(&n.user, Some(&n.password))
                .json(&json!({"title":title,"location":{"directory":directory}}))
                .send()
                && r.status().is_success()
                && let Ok(res) = read_json(r)
                && let Some(native) = res["id"].as_str().filter(|k| crate::valid_session(k))
            {
                let mut address = a.clone();
                address.session = native.into();
                v["address"] = json!(address);
                v["state"] = "created".into();
            }
            relay::save(&path, &v)?;
            Ok(v)
        }
        _ => Err("unsupported native operation".into()),
    }
}
fn status(n: &Native, a: &Address) -> Result<Value> {
    let session = n.get(n.base.clone())?;
    let mut u = n.url("message");
    u.set_query(Some("limit=50&order=desc"));
    let history = n.get(u)?;
    let mut pending = vec![];
    for row in history.as_array().ok_or("invalid native history")? {
        for part in row["parts"].as_array().into_iter().flatten() {
            if part["type"] == "tool"
                && matches!(
                    part["state"]["status"].as_str(),
                    Some(
                        "pending"
                            | "running"
                            | "streaming"
                            | "waiting"
                            | "permission"
                            | "ask"
                            | "awaiting"
                            | "input-required"
                    )
                )
            {
                pending.push(part["tool"].clone())
            }
        }
    }
    let state = session["state"]
        .as_str()
        .or(session.pointer("/state/type").and_then(Value::as_str))
        .or(session.pointer("/status/type").and_then(Value::as_str))
        .or_else(|| {
            let t = session["time"].as_object()?;
            if !["busy", "idle"]
                .iter()
                .any(|k| t.get(*k).and_then(Value::as_i64).is_some_and(|x| x > 0))
            {
                return None;
            }
            Some(
                if t.get("busy").and_then(Value::as_i64).unwrap_or(0)
                    > t.get("idle").and_then(Value::as_i64).unwrap_or(0)
                {
                    "busy"
                } else {
                    "idle"
                },
            )
        })
        .unwrap_or("unknown");
    Ok(
        json!({"sessionId":a.session,"directory":n.dir,"state":state,"pendingTools":pending,"safeToNudge":state=="idle"&&pending.is_empty()}),
    )
}
pub(crate) fn monitor(a: &Address, minutes: u64) -> Result<Value> {
    let n = Native::pinned(a, 15)?;
    let mut u = n.base.clone();
    u.set_path("/api/session");
    u.query_pairs_mut()
        .append_pair("parentID", &a.session)
        .append_pair(
            "directory",
            n.dir.as_deref().ok_or("missing lane directory")?,
        );
    let listed = n.get(u)?;
    let mut ids = vec![a.session.clone()];
    for row in listed
        .as_array()
        .ok_or("invalid helper listing")?
        .iter()
        .take(128)
    {
        if row["parentID"] == a.session
            && let Some(id) = row["id"].as_str().filter(|s| crate::valid_session(s))
            && !ids.iter().any(|s| s == id)
        {
            ids.push(id.to_owned())
        }
    }
    let mut rows = vec![];
    for id in ids {
        let mut target = a.clone();
        target.session = id.clone();
        let context = Native::pinned(&target, 10)?;
        let native = context.get(context.base.clone())?;
        if id != a.session && native["parentID"] != a.session {
            continue;
        }
        let mut u = context.url("message");
        u.set_query(Some("limit=10&order=desc"));
        let history = context.get(u)?;
        let history = history.as_array().ok_or("invalid native history")?;
        let mut flags = vec![];
        if let Some(m) = history.iter().find(|m| m["info"]["role"] == "assistant") {
            if m["info"]["finish"] == "length" {
                flags.push("finish=length".into())
            }
            if let Some(e) = m["info"]["error"]["name"].as_str() {
                flags.push(format!("error={e}"))
            }
        }
        let ms =
            chrono::DateTime::<chrono::Utc>::from(std::time::SystemTime::now()).timestamp_millis();
        for part in history
            .iter()
            .flat_map(|m| m["parts"].as_array().into_iter().flatten())
        {
            if part["type"] == "tool"
                && part["state"]["status"] == "running"
                && let Some(start) = part["state"]["time"]["start"]
                    .as_i64()
                    .filter(|s| *s > 0 && *s <= ms)
            {
                let elapsed = (ms - start) / 60000;
                if elapsed >= minutes.clamp(1, 10080) as i64 {
                    flags.push(format!(
                        "{}-running-{elapsed}m",
                        part["tool"].as_str().unwrap_or("tool")
                    ))
                }
            }
        }
        rows.push(json!({"session":id,"kind":if id==a.session{"lane"}else{"helper"},"state":native["state"].as_str().or(native["state"]["type"].as_str()).or(native["status"]["type"].as_str()).unwrap_or("unknown"),"flags":flags}))
    }
    Ok(json!(rows))
}
