//! Optional pinned transcript collection. Explicit-only mode never reads
//! history. A question/permission event is a notice and cannot authorize work.
use crate::{
    Result, callback,
    dot_source::{Mutex, id, load, now, save},
    receiver::Receiver,
    relay,
};
use chrono::{DateTime, TimeDelta};
use serde_json::{Value, json};
pub(crate) fn definitions(cfg: &Value, explicit: bool) -> Vec<Value> {
    let mut defs = vec![];
    if cfg["events"]["enabled"] != true {
        return defs;
    }
    let pins: Vec<_> = cfg["allowlist"]
        .as_array()
        .into_iter()
        .flatten()
        .map(|x| &x["sessionId"])
        .collect();
    let make = |name: &str, description: &str, input: Value, required: &[&str]| {
        let mut props = json!({});
        for &k in required {
            props[k] = match k {
                "explicit" => json!({"type":"boolean","const":true}),
                "hop" => json!({"type":"integer"}),
                _ => json!({"type":"string"}),
            }
        }
        if name.starts_with("session.") {
            props["finish"] = json!({"type":"string"});
            props["errorCode"] = json!({"type":"string"})
        }
        json!({"name":name,"description":description,"delivery":["webhook"],"inputSchema":input,"payloadSchema":{"type":"object","additionalProperties":false,"required":required,"properties":props}})
    };
    if explicit {
        defs.push(make("message.to_dot","Explicit bounded source message.",json!({"type":"object","additionalProperties":false,"required":["recipient"],"properties":{"recipient":{"const":"dot-main","type":"string"},"sessionId":{"type":"string"}}}),&["messageId","sessionId","recipient","correlationId","summary","artifactRef","explicit"]))
    }
    if !pins.is_empty()
        && cfg["events"]["collectionMode"]
            .as_str()
            .unwrap_or("transcript")
            == "transcript"
    {
        for name in ["session.completion", "session.question", "session.error"] {
            defs.push(make(name,"Bounded event from an allowlisted session.",json!({"type":"object","required":["sessionId"],"additionalProperties":false,"properties":{"sessionId":{"type":"string","enum":pins}}}),&["sessionId","messageId","kind","summary","readRef","correlationId","origin","hop"]))
        }
    }
    defs
}
fn classify(cfg: &Value, s: &str, m: &Value) -> Option<Value> {
    let i = m.get("info").unwrap_or(m);
    if i["role"] != "assistant" {
        return None;
    }
    let mid = i["id"].as_str().filter(|s| relay::token(s))?;
    let ps = m["parts"].as_array()?;
    let text = ps
        .iter()
        .filter(|p| p["type"] == "text")
        .filter_map(|p| p["text"].as_str())
        .collect::<Vec<_>>()
        .join(" ");
    if text.to_ascii_lowercase().contains("[dotbridge-out:") {
        return None;
    }
    let hop = if let Some((_, t)) = text.split_once("[dotbridge-in:") {
        t.split_once(']')?
            .0
            .split_whitespace()
            .find_map(|x| x.strip_prefix("hop:"))?
            .parse::<u64>()
            .ok()?
            .checked_add(1)?
    } else {
        1
    };
    if hop > cfg["policy"]["maxHops"].as_u64()?.min(10) {
        return None;
    }
    let mut summary = text.as_str();
    let mut kind = "completion";
    let mut extra = None;
    let mut time = i["time"]["created"].as_i64();
    if !i["error"].is_null() {
        kind = "error";
        if summary.is_empty() {
            summary = "Assistant reported an error."
        }
        extra = Some(("errorCode", i["error"]["name"].as_str().unwrap_or("error")))
    } else {
        let active: Vec<_> = ps
            .iter()
            .filter(|p| {
                p["type"] == "tool"
                    && matches!(
                        p["state"]["status"].as_str(),
                        Some("pending" | "running" | "awaiting" | "input-required")
                    )
            })
            .collect();
        if let Some(q) = active.iter().find(|p| {
            matches!(
                p["tool"].as_str(),
                Some("question" | "ask" | "askquestion" | "permission" | "elicitation")
            )
        }) {
            kind = "question";
            summary = ["question", "prompt", "message"]
                .into_iter()
                .find_map(|k| q["state"]["input"][k].as_str())
                .unwrap_or("Assistant is waiting for input.")
        } else {
            if !active.is_empty()
                || i["time"]["completed"].as_i64().unwrap_or(0) <= 0
                || !matches!(
                    i["finish"].as_str(),
                    Some("stop" | "length" | "content-filter")
                )
            {
                return None;
            }
            time = i["time"]["completed"].as_i64();
            extra = Some(("finish", i["finish"].as_str()?));
            if summary.is_empty() {
                summary = "Assistant turn completed."
            }
        }
    }
    let mut data = json!({"sessionId":s,"messageId":mid,"kind":kind,"summary":summary.split_whitespace().collect::<Vec<_>>().join(" ").chars().take(cfg["events"]["summaryMaxChars"].as_u64()?.min(1000) as usize).collect::<String>(),"readRef":format!("session:{s}/message:{mid}"),"correlationId":id("corr_",&format!("{s}|{mid}")),"origin":"opencode","hop":hop});
    if let Some((k, v)) = extra {
        data[k] = v.into()
    }
    Some(
        json!({"eventId":id("evt_",&format!("{s}|{mid}|{kind}")),"name":format!("session.{kind}"),"timestamp":time.and_then(DateTime::from_timestamp_millis).unwrap_or_else(now).to_rfc3339(),"data":data,"cursor":null}),
    )
}
pub(crate) fn poll(b: &Receiver) -> Result<Value> {
    let e = &b.cfg["events"];
    if e["enabled"] != true || e["collectionMode"] == "explicit" {
        return Ok(json!({"created":0,"skipped":0,"readSessions":0}));
    }
    if e["collectionMode"]
        .as_str()
        .is_some_and(|s| s != "transcript")
    {
        return Err("unknown event collection mode".into());
    }
    let limit = e["pollLimit"]
        .as_u64()
        .filter(|x| (1..=200).contains(x))
        .ok_or("invalid pollLimit")?;
    let days = e["retentionDays"]
        .as_i64()
        .filter(|x| (1..=365).contains(x))
        .ok_or("invalid retentionDays")?;
    let mut events = vec![];
    let mut unreadable = vec![];
    let mut read = 0;
    for p in b.cfg["allowlist"].as_array().unwrap() {
        let sid = p["sessionId"].as_str().ok_or("invalid pin")?;
        match b.pin(sid).and_then(|a| b.recent(&a, limit)) {
            Ok(rows) => {
                read += 1;
                events.extend(
                    rows.as_array()
                        .unwrap()
                        .iter()
                        .take(limit as usize)
                        .filter_map(|m| classify(&b.cfg, sid, m)),
                )
            }
            Err(_) => unreadable.push(sid),
        }
    }
    let _lock = Mutex::get(&b.root, "events")?;
    let file = b.root.join("seen-events.json");
    let mut seen = load(&file)?.unwrap_or(json!({}));
    let store = callback::store(&b.root)?;
    let mut made = 0;
    let mut skipped = 0;
    let ts = now();
    for event in events {
        let eid = event["eventId"].as_str().unwrap();
        if seen.get(eid).is_some() {
            skipped += 1;
            continue;
        }
        for s in store["subscriptions"].as_array().unwrap() {
            if s["active"] != true
                || s["name"] != event["name"]
                || s["arguments"]["sessionId"] != event["data"]["sessionId"]
                || !s["refreshBefore"]
                    .as_str()
                    .and_then(|x| DateTime::parse_from_rfc3339(x).ok())
                    .is_some_and(|x| x.timestamp() > ts.timestamp())
            {
                continue;
            }
            let sid = s["id"]
                .as_str()
                .filter(|x| relay::token(x))
                .ok_or("invalid subscription ID")?;
            let path = b.root.join("outbox").join(format!("{eid}__{sid}.json"));
            if load(&path)?.is_none() {
                save(
                    &path,
                    &json!({"schemaVersion":1,"eventId":eid,"subscriptionId":sid,"event":event,"state":"pending","attempts":0,"createdAt":ts.to_rfc3339(),"updatedAt":ts.to_rfc3339(),"nextAttemptAt":ts.to_rfc3339()}),
                )?;
                made += 1
            }
        }
        seen.as_object_mut().ok_or("invalid seen-event state")?.insert(eid.into(),json!({"firstSeen":ts.to_rfc3339(),"name":event["name"],"messageId":event["data"]["messageId"]}));
    }
    let cutoff = ts - TimeDelta::days(days);
    seen.as_object_mut()
        .ok_or("invalid seen-event state")?
        .retain(|_, v| {
            v["firstSeen"]
                .as_str()
                .and_then(|x| DateTime::parse_from_rfc3339(x).ok())
                .is_none_or(|x| x.timestamp() >= cutoff.timestamp())
        });
    save(&file, &seen)?;
    Ok(
        json!({"created":made,"skipped":skipped,"readSessions":read,"unavailableSessions":unreadable}),
    )
}
