//! Finite cooperative follow-up; a single cycle and the foreground loop have
//! identical semantics. State precedes the write, and uncertainty stops wakes.
use crate::{Address, Result, coord::Args, native_ops, phonebook, receive, relay};
use serde_json::{Value, json};
use std::{
    fs,
    path::Path,
    time::{Duration, SystemTime},
};
fn arg<'a>(o: &'a Args, k: &str) -> Result<&'a str> {
    o.get(k)
        .map(String::as_str)
        .filter(|s| !s.trim().is_empty())
        .ok_or_else(|| format!("supply {k}"))
}
fn now() -> i64 {
    chrono::DateTime::<chrono::Utc>::from(SystemTime::now()).timestamp()
}
fn stamp(s: &str) -> Result<i64> {
    chrono::DateTime::parse_from_rfc3339(s)
        .map(|x| x.timestamp())
        .map_err(|_| "invalid expiry".into())
}
fn cycle(s: &Path, op: &str, o: &Args) -> Result<Value> {
    let id = arg(o, "--id")?;
    if !relay::token(id) {
        return Err("invalid guard ID".into());
    }
    let d = s.join("rust-followups");
    fs::create_dir_all(&d).map_err(|_| "cannot create guard directory")?;
    let p = d.join(format!("{id}.json"));
    let mut opts = fs::OpenOptions::new();
    opts.read(true).write(true).create(true).truncate(false);
    #[cfg(windows)]
    {
        use std::os::windows::fs::OpenOptionsExt;
        opts.share_mode(0);
    }
    let lock = opts
        .open(p.with_extension("json.lock"))
        .map_err(|_| "guard busy")?;
    lock.try_lock().map_err(|_| "guard busy")?;
    if op == "arm" {
        if p.exists() {
            return Err("guard ID already reserved".into());
        }
        let exp = stamp(arg(o, "--until")?)?;
        let max: u32 = arg(o, "--max")?.parse().map_err(|_| "invalid wake count")?;
        if exp <= now() || exp > now() + 31 * 86400 || max == 0 || max > 100 {
            return Err("finite future expiry and 1-100 wakes required".into());
        }
        let parent = arg(o, "--parent")?;
        if !relay::token(parent) {
            return Err("invalid question ID".into());
        }
        let r = relay::lookup(s, parent)?;
        if !matches!(
            r["state"].as_str(),
            Some("accepted" | "accepted-reconciled")
        ) {
            return Err("question lacks native admission".into());
        }
        let book = phonebook::load(s)?;
        let to = phonebook::resolve(&book, arg(o, "--to")?)?;
        let from = arg(o, "--from")?;
        let src = phonebook::resolve(&book, from)?;
        if to.tool != "opencode" || r["target"] != json!(to) || r["replyTo"] != json!(src) {
            return Err("follow-up requires exact saved source, destination and observable OpenCode activity".into());
        }
        let root = r["correlationId"]
            .as_str()
            .filter(|s| !s.is_empty())
            .unwrap_or(parent);
        let g = json!({"schemaVersion":1,"id":id,"state":"active","questionId":parent,"root":root,"expires":exp,"max":max,"attempts":0,"next":now()+1800,
            "source":src,"from":from,"target":to,"text":arg(o,"--text")?,"lastId":null});
        relay::save(&p, &g)?;
        return Ok(g);
    }
    let mut g: Value = serde_json::from_slice(&fs::read(&p).map_err(|_| "guard not found")?)
        .map_err(|_| "invalid guard")?;
    if g["id"] != id {
        return Err("guard ID mismatch".into());
    }
    if op == "status" || g["state"] != "active" {
        return Ok(g);
    }
    if op == "stop" {
        g["state"] = "stopped".into()
    } else if op != "once" {
        return Err("unknown followup operation".into());
    } else if now() >= g["expires"].as_i64().ok_or("missing expiry")? {
        g["state"] = "expired".into()
    } else if now() >= g["next"].as_i64().ok_or("missing next check")? {
        let source: Address =
            serde_json::from_value(g["source"].clone()).map_err(|_| "invalid saved source")?;
        let dest: Address =
            serde_json::from_value(g["target"].clone()).map_err(|_| "invalid saved target")?;
        let n = g["attempts"].as_u64().ok_or("invalid wake count")?;
        let root = g["root"].as_str().ok_or("missing root")?.to_owned();
        g["next"] = (now() + 1800).into();
        relay::save(&p, &g)?;
        let receipts = receive::receive(s, &source)?;
        let answered = receipts.as_array().into_iter().flatten().any(|r| {
            r["replyTo"] == g["target"]
                && r["correlationId"] == g["root"]
                && (r["inReplyTo"] == g["questionId"]
                    || !g["lastId"].is_null() && r["inReplyTo"] == g["lastId"])
        });
        if answered {
            g["state"] = "reply-observed".into()
        } else if n >= g["max"].as_u64().ok_or("missing bound")? {
            g["state"] = "exhausted".into()
        } else if g["lastId"].as_str().is_some_and(|last| {
            relay::lookup(s, last).ok().is_none_or(|r| {
                !matches!(
                    r["state"].as_str(),
                    Some("accepted" | "accepted-reconciled")
                )
            })
        }) {
            g["state"] = "needs-reconciliation".into()
        } else if native_ops::run("status", &dest, s, "", "", false)?["safeToNudge"] == true {
            let id = format!("nudge_{}", relay::fingerprint(&json!([id, n + 1])));
            g["attempts"] = (n + 1).into();
            g["lastId"] = id.clone().into();
            relay::save(&p, &g)?;
            let r = relay::send(
                s,
                &dest,
                &relay::Message {
                    id: &id,
                    text: g["text"].as_str().ok_or("missing nudge")?,
                    from: g["from"].as_str().ok_or("missing sender")?,
                    from_address: Some(&source),
                    parent: g["questionId"].as_str().ok_or("missing question")?,
                    root: &root,
                    quiet: false,
                    wake: false,
                },
            )?;
            if !matches!(
                r["state"].as_str(),
                Some("accepted" | "accepted-reconciled")
            ) {
                g["state"] = "needs-reconciliation".into()
            }
        }
    }
    relay::save(&p, &g)?;
    Ok(g)
}
pub fn run(s: &Path, op: &str, o: &Args) -> Result<Value> {
    if op != "run" {
        return cycle(s, op, o);
    }
    loop {
        let v = cycle(s, "once", o)?;
        if v["state"] != "active" {
            return Ok(v);
        }
        let next = v["next"]
            .as_i64()
            .ok_or("missing deadline")?
            .min(v["expires"].as_i64().ok_or("missing expiry")?);
        std::thread::sleep(Duration::from_secs((next - now()).clamp(1, 30) as u64))
    }
}
