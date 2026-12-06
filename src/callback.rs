//! A verified subscription binds a principal, URL, event and selector. Re-resolve and
//! validate the complete DNS answer at each POST; connect only to those addresses.
use crate::{
    Result,
    coord::no_links,
    dot_source::{Mutex, id, load, now, save, valid},
    relay,
};
use base64::{Engine, engine::general_purpose::STANDARD};
use chrono::{DateTime, TimeDelta};
use hmac::{Hmac, Mac};
use reqwest::{Url, blocking::Client};
use serde_json::{Value, json};
use sha2::Sha256;
use std::{
    fs,
    io::Read,
    net::{IpAddr, ToSocketAddrs},
    path::Path,
    time::Duration,
};
use subtle::ConstantTimeEq;
use zeroize::Zeroizing;

fn public(ip: IpAddr) -> bool {
    match ip {
        IpAddr::V4(v) => {
            let [a, b, c, _] = v.octets();
            !(matches!(a, 0 | 10 | 127 | 224..=255)
                || a == 100 && (64..=127).contains(&b)
                || a == 169 && b == 254
                || a == 172 && (16..=31).contains(&b)
                || a == 192 && (b == 168 || b == 0 && matches!(c, 0 | 2) || b == 88 && c == 99)
                || a == 198 && (matches!(b, 18 | 19) || b == 51 && c == 100)
                || a == 203 && b == 0 && c == 113)
        }
        IpAddr::V6(v) => {
            let s = v.segments();
            (s[0] & 0xe000) == 0x2000
                && s[0] != 0x2002
                && !(s[0] == 0x2001 && (s[1] <= 0x1ff || s[1] == 0xdb8))
                && s[0] != 0x3fff
        }
    }
}
fn key(s: &str) -> Result<Zeroizing<Vec<u8>>> {
    let k = Zeroizing::new(
        STANDARD
            .decode(
                s.strip_prefix("whsec_")
                    .ok_or("invalid callback signing key")?,
            )
            .map_err(|_| "invalid callback signing key")?,
    );
    if !(24..=64).contains(&k.len()) {
        return Err("invalid callback signing key".into());
    }
    Ok(k)
}
#[cfg(windows)]
fn protect(s: &str) -> Result<String> {
    use windows_sys::Win32::{
        Foundation::LocalFree,
        Security::Cryptography::{CRYPT_INTEGER_BLOB, CRYPTPROTECT_UI_FORBIDDEN, CryptProtectData},
    };
    let mut b = Zeroizing::new(
        s.encode_utf16()
            .flat_map(u16::to_le_bytes)
            .collect::<Vec<_>>(),
    );
    let input = CRYPT_INTEGER_BLOB {
        cbData: b.len() as u32,
        pbData: b.as_mut_ptr(),
    };
    let mut output = CRYPT_INTEGER_BLOB {
        cbData: 0,
        pbData: std::ptr::null_mut(),
    };
    unsafe {
        if CryptProtectData(
            &input,
            std::ptr::null(),
            std::ptr::null(),
            std::ptr::null_mut(),
            std::ptr::null_mut(),
            CRYPTPROTECT_UI_FORBIDDEN,
            &mut output,
        ) == 0
        {
            return Err("cannot protect callback signing key".into());
        }
        let encoded = std::slice::from_raw_parts(output.pbData, output.cbData as usize)
            .iter()
            .map(|x| format!("{x:02x}"))
            .collect();
        LocalFree(output.pbData.cast());
        Ok(encoded)
    }
}
#[cfg(not(windows))]
fn protect(_: &str) -> Result<String> {
    Err("subscription storage requires Windows current-user DPAPI".into())
}
fn transport(cfg: &Value, url: &str) -> Result<(Client, Url)> {
    let e = &cfg["events"];
    if e["enabled"] != true {
        return Err("events disabled".into());
    }
    let u = Url::parse(url).map_err(|_| "invalid callback URL")?;
    if u.fragment().is_some()
        || !u.username().is_empty()
        || u.password().is_some()
        || url.len() > 4096
    {
        return Err("invalid callback URL".into());
    }
    let host = u
        .host_str()
        .ok_or("missing callback host")?
        .trim_matches(['[', ']']);
    let port = u.port_or_known_default().ok_or("missing callback port")?;
    let mock = e["callbackMode"] == "mock" && e["allowLoopbackCallbacks"] == true;
    if mock {
        if !matches!(u.scheme(), "http" | "https")
            || !matches!(host, "localhost" | "127.0.0.1" | "::1")
        {
            return Err("mock callback requires loopback".into());
        }
    } else if e["callbackMode"] != "https" || u.scheme() != "https" {
        return Err("public HTTPS callbacks not enabled".into());
    }
    let addresses: Vec<_> = (host, port)
        .to_socket_addrs()
        .map_err(|_| "callback resolution failed")?
        .take(65)
        .collect();
    if addresses.is_empty()
        || addresses.len() > 64
        || addresses.iter().any(|a| {
            if mock {
                !a.ip().is_loopback()
            } else {
                !public(a.ip())
            }
        })
    {
        return Err("callback address outside policy".into());
    }
    let c = Client::builder()
        .no_proxy()
        .resolve_to_addrs(host, &addresses)
        .redirect(reqwest::redirect::Policy::none())
        .retry(reqwest::retry::never())
        .timeout(Duration::from_secs(
            e["deliveryTimeoutSeconds"]
                .as_u64()
                .unwrap_or(10)
                .clamp(1, 60),
        ))
        .build()
        .map_err(|_| "callback transport unavailable")?;
    Ok((c, u))
}
fn post(
    c: Client,
    u: Url,
    sid: &str,
    eid: &str,
    secret: &str,
    body: &Value,
) -> Result<(u16, Vec<u8>)> {
    let body = body.to_string();
    if body.len() > 256 * 1024 {
        return Err("callback payload too large".into());
    }
    let time = now().timestamp().to_string();
    let k = key(secret)?;
    let mut mac = Hmac::<Sha256>::new_from_slice(&k).map_err(|_| "invalid callback signing key")?;
    for s in [eid, ".", &time, ".", &body] {
        mac.update(s.as_bytes())
    }
    let response = c
        .post(u)
        .header("content-type", "application/json")
        .header("webhook-id", eid)
        .header("webhook-timestamp", time)
        .header(
            "webhook-signature",
            format!("v1,{}", STANDARD.encode(mac.finalize().into_bytes())),
        )
        .header("X-MCP-Subscription-Id", sid)
        .body(body)
        .send()
        .map_err(|_| "callback outcome unknown")?;
    let status = response.status().as_u16();
    let mut bytes = Vec::new();
    response
        .take(65537)
        .read_to_end(&mut bytes)
        .map_err(|_| "incomplete callback response")?;
    if bytes.len() > 65536 {
        return Err("callback response too large".into());
    }
    Ok((status, bytes))
}
pub(crate) fn store(root: &Path) -> Result<Value> {
    let v = load(&root.join("subscriptions.json"))?
        .unwrap_or(json!({"schemaVersion":1,"subscriptions":[]}));
    if v["schemaVersion"] != 1 || !v["subscriptions"].is_array() {
        return Err("invalid subscription store".into());
    }
    Ok(v)
}
pub(crate) fn subscribe(
    cfg: &Value,
    root: &Path,
    principal: &str,
    p: &Value,
    remove: bool,
) -> Result<Value> {
    let args = &p["arguments"];
    let d = &p["delivery"];
    let url = d["url"].as_str().ok_or("missing callback URL")?;
    let name = p["name"].as_str().ok_or("missing event name")?;
    if name != "message.to_dot" {
        if !matches!(
            name,
            "session.completion" | "session.question" | "session.error"
        ) || cfg["events"]["collectionMode"]
            .as_str()
            .unwrap_or("transcript")
            != "transcript"
            || args.as_object().is_none_or(|x| x.len() != 1)
            || args["sessionId"].as_str().is_none_or(|s| {
                !crate::valid_session(s)
                    || cfg["allowlist"]
                        .as_array()
                        .into_iter()
                        .flatten()
                        .filter(|v| v["sessionId"] == s)
                        .count()
                        != 1
            })
        {
            return Err("invalid pinned transcript event selector".into());
        }
    } else {
        if cfg["messaging"]["enabled"] != true
            || cfg["messaging"]["recipient"] != "dot-main"
            || p["name"] != "message.to_dot"
            || args["recipient"] != "dot-main"
            || !args.as_object().is_some_and(|v| {
                v.keys()
                    .all(|k| matches!(k.as_str(), "recipient" | "sessionId"))
            })
        {
            return Err("invalid explicit event selector".into());
        }
        if let Some(s) = args.get("sessionId") {
            let s = s
                .as_str()
                .filter(|x| valid(x, 8, 132))
                .ok_or("invalid source selector")?;
            let pin = [
                &cfg["allowlist"],
                &cfg["messaging"]["sources"],
                &cfg["messaging"]["codexSources"],
                &cfg["messaging"]["copilotSources"],
            ]
            .into_iter()
            .filter_map(Value::as_array)
            .flatten()
            .any(|v| v["sessionId"] == s);
            if !(pin
                || cfg["messaging"]["sourcePolicy"] == "all-sessions" && crate::valid_session(s))
            {
                return Err("unregistered source selector".into());
            }
        }
    }
    let sid = id("sub_", &format!("{principal}|{url}|{name}|{args}"));
    let _lock = Mutex::get(root, "events")?;
    let mut v = store(root)?;
    let subs = v["subscriptions"].as_array_mut().unwrap();
    let pos = subs.iter().position(|s| s["id"] == sid);
    if remove {
        if let Some(i) = pos {
            subs[i]["active"] = false.into();
            subs[i]["updatedAt"] = now().to_rfc3339().into();
            save(&root.join("subscriptions.json"), &v)?
        }
        return Ok(json!({}));
    }
    if d["mode"] != "webhook" {
        return Err("webhook delivery required".into());
    }
    let secret = d["secret"].as_str().ok_or("missing callback signing key")?;
    key(secret)?;
    let e = &cfg["events"];
    let max = e["maxTtlSeconds"]
        .as_u64()
        .filter(|x| (60..=604800).contains(x))
        .ok_or("invalid subscription upper bound")?;
    let ttl = match p.get("ttlMs") {
        Some(x) => x.as_u64().ok_or("invalid ttlMs")? / 1000,
        None => e["defaultTtlSeconds"]
            .as_u64()
            .ok_or("missing default TTL")?,
    }
    .clamp(60, max);
    let (c, u) = transport(cfg, url)?;
    let ts = now();
    let expires = (ts + TimeDelta::seconds(ttl as i64)).to_rfc3339();
    let old = pos.map(|i| &subs[i]);
    let cached = old
        .filter(|v| v["active"] == true && v["verificationUrl"] == url)
        .is_some_and(|s| {
            s["verifiedAt"]
                .as_str()
                .and_then(|x| DateTime::parse_from_rfc3339(x).ok())
                .is_some_and(|x| {
                    (0..e["verificationCacheSeconds"]
                        .as_i64()
                        .unwrap_or(0)
                        .clamp(0, 86400))
                        .contains(&(ts.timestamp() - x.timestamp()))
                })
                && s["secretProtected"]
                    .as_str()
                    .and_then(|x| crate::providers::unlock(x).ok())
                    .map(Zeroizing::new)
                    .is_some_and(|k| bool::from(k.as_bytes().ct_eq(secret.as_bytes())))
        });
    if !cached {
        let challenge = format!("ch_{}", relay::random_id()?);
        let eid = format!("msg_verification_{}", relay::random_id()?);
        let (status, b) = post(
            c,
            u,
            &sid,
            &eid,
            secret,
            &json!({"type":"verification","challenge":challenge}),
        )?;
        if !(200..300).contains(&status)
            || serde_json::from_slice::<Value>(&b)
                .ok()
                .is_none_or(|x| x["challenge"] != challenge)
        {
            return Err("callback endpoint did not verify".into());
        }
    }
    let row = json!({"id":sid,"principal":principal,"name":name,"arguments":args,"url":url,"secretProtected":protect(secret)?,"active":true,"createdAt":old.and_then(|x|x["createdAt"].as_str()).unwrap_or(&ts.to_rfc3339()),"updatedAt":ts.to_rfc3339(),"refreshBefore":expires,"verifiedAt":if cached{old.unwrap()["verifiedAt"].clone()}else{ts.to_rfc3339().into()},"verificationUrl":url});
    if let Some(i) = pos {
        subs[i] = row
    } else {
        subs.push(row)
    }
    save(&root.join("subscriptions.json"), &v)?;
    Ok(json!({"id":sid,"refreshBefore":expires,"cursor":null,"truncated":false}))
}
pub(crate) fn deliver(cfg: &Value, root: &Path) -> Result<Value> {
    let _lock = Mutex::get(root, "events")?;
    let subs = store(root)?;
    let dir = root.join("outbox");
    no_links(&dir)?;
    let mut rows = vec![];
    if !dir.try_exists().map_err(|_| "cannot inspect outbox")? {
        return Ok(json!({"results":rows}));
    }
    for entry in fs::read_dir(dir).map_err(|_| "cannot list outbox")? {
        let path = entry.map_err(|_| "cannot inspect outbox")?.path();
        if !path.extension().is_some_and(|x| x == "json") {
            continue;
        }
        let mut r = load(&path)?.ok_or("missing outbox row")?;
        if !matches!(r["state"].as_str(), Some("pending" | "retry")) {
            continue;
        }
        let eid = r["eventId"]
            .as_str()
            .filter(|x| relay::token(x))
            .ok_or("bad event ID")?
            .to_owned();
        let sid = r["subscriptionId"]
            .as_str()
            .filter(|x| relay::token(x))
            .ok_or("bad subscription ID")?
            .to_owned();
        if r["event"]["eventId"] != eid
            || path.file_stem().and_then(|x| x.to_str()) != Some(&format!("{eid}__{sid}"))
        {
            return Err("invalid outbox binding".into());
        }
        let ts = now();
        if let Some(d) = r["nextAttemptAt"].as_str()
            && DateTime::parse_from_rfc3339(d)
                .map_err(|_| "invalid delivery schedule")?
                .timestamp()
                > ts.timestamp()
        {
            continue;
        }
        let sub = subs["subscriptions"].as_array().unwrap().iter().find(|s| {
            s["id"] == sid
                && s["active"] == true
                && s["refreshBefore"]
                    .as_str()
                    .and_then(|x| DateTime::parse_from_rfc3339(x).ok())
                    .is_some_and(|x| x.timestamp() > ts.timestamp())
        });
        if let Some(s) = sub {
            let attempts = r["attempts"]
                .as_u64()
                .filter(|x| *x <= 20)
                .ok_or("invalid delivery attempt count")?;
            let max = cfg["events"]["maxAttempts"]
                .as_u64()
                .filter(|x| (1..=20).contains(x))
                .ok_or("invalid callback attempt bound")?;
            let event = &r["event"];
            let body = event.clone();
            let url = s["url"].as_str().ok_or("missing callback URL")?;
            if s["verificationUrl"] != url
                || s["verifiedAt"].as_str().is_none_or(str::is_empty)
                || event["name"] != s["name"]
                || s["arguments"]
                    .as_object()
                    .is_none_or(|a| a.iter().any(|(k, v)| event["data"][k] != *v))
            {
                r["state"] = "cancelled".into()
            } else if attempts >= max {
                r["state"] = "failed".into()
            } else {
                let preparation = (|| {
                    let (c, u) = transport(cfg, url)?;
                    let k = Zeroizing::new(crate::providers::unlock(
                        s["secretProtected"]
                            .as_str()
                            .ok_or("missing protected key")?,
                    )?);
                    key(&k)?;
                    Ok::<_, String>((c, u, k))
                })();
                match preparation {
                    Err(_) => {
                        r["state"] = "failed".into();
                        r["lastReason"] = "callback policy or credential unavailable".into()
                    }
                    Ok((c, u, k)) => {
                        r["attempts"] = (attempts + 1).into();
                        r["state"] = "attempted".into();
                        r["updatedAt"] = ts.to_rfc3339().into();
                        save(&path, &r)?;
                        match post(c, u, &sid, &eid, &k, &body) {
                            Ok((status, _)) => {
                                r["lastStatus"] = status.into();
                                match status {
                                    200..300 => {
                                        r["state"] = "delivered".into();
                                        r["deliveredAt"] = now().to_rfc3339().into()
                                    }
                                    429 if attempts + 1 < max => {
                                        r["state"] = "retry".into();
                                        r["nextAttemptAt"] = (ts
                                            + TimeDelta::seconds(
                                                (10i64 << attempts.min(5)).min(300),
                                            ))
                                        .to_rfc3339()
                                        .into()
                                    }
                                    408 | 500..600 => r["state"] = "unknown".into(),
                                    _ => r["state"] = "failed".into(),
                                }
                            }
                            Err(_) => r["state"] = "unknown".into(),
                        }
                    }
                }
            }
        } else {
            r["state"] = "cancelled".into()
        }
        r["updatedAt"] = now().to_rfc3339().into();
        save(&path, &r)?;
        rows.push(json!({"eventId":eid,"subscriptionId":sid,"state":r["state"]}));
    }
    Ok(json!({"results":rows}))
}
