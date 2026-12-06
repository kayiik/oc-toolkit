//! One-shot backend of the reviewed PostToolUse hook. Native identity is
//! verified by the host hook, never taken from the model's tool arguments.
use crate::{
    Address, Result, Submission,
    coord::no_links,
    dot_source::{load, now, save, valid},
};
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};
use sha2::{Digest, Sha256};
use std::{
    fs,
    io::Read,
    path::{Path, PathBuf},
};
#[derive(Serialize, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
struct Request {
    target: String,
    message_id: String,
    correlation_id: String,
    kind: String,
    body: String,
    reply_to: Option<String>,
}
#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
struct Source<'a> {
    harness: &'static str,
    session_id: &'a str,
    workspace: &'a str,
}
#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
struct Key<'a> {
    source: Source<'a>,
    message_id: &'a str,
}
fn hash(v: &impl Serialize) -> Result<String> {
    Ok(format!(
        "{:x}",
        Sha256::digest(serde_json::to_vec(v).map_err(|_| "cannot encode peer identity")?)
    ))
}
fn field<'a>(v: &'a Value, k: &str) -> Result<&'a str> {
    v[k].as_str().ok_or_else(|| format!("missing {k}"))
}
struct Lock(PathBuf, Option<fs::File>);
impl Drop for Lock {
    fn drop(&mut self) {
        drop(self.1.take());
        let _ = fs::remove_file(&self.0);
    }
}
pub fn run() -> Result<Value> {
    let mut b = vec![];
    std::io::stdin()
        .take(131073)
        .read_to_end(&mut b)
        .map_err(|_| "invalid native peer envelope")?;
    if b.len() > 131072 {
        return Err("oversized peer request".into());
    }
    let v: Value = serde_json::from_slice(&b).map_err(|_| "invalid native peer envelope")?;
    bound(v)
}
pub(crate) fn bound(v: Value) -> Result<Value> {
    let r: Request = serde_json::from_value(v["request"].clone())
        .map_err(|_| "invalid prepared tool arguments")?;
    let source = &v["source"];
    let s = field(source, "sessionId")?;
    let dir = field(source, "workspace")?;
    let turn = field(source, "turnId")?;
    let call = field(source, "toolCallId")?;
    if source["harness"] != "codex"
        || !valid(s, 8, 128)
        || !Path::new(dir).is_absolute()
        || ![turn, call, &r.message_id, &r.correlation_id]
            .iter()
            .all(|x| valid(x, 8, 128))
        || r.reply_to.as_ref().is_some_and(|x| !valid(x, 8, 128))
        || !matches!(r.kind.as_str(), "ask" | "answer")
        || r.kind == "answer" && r.reply_to.is_none()
        || r.body.trim().is_empty()
        || r.body.encode_utf16().count() > 4000
    {
        return Err("invalid native peer binding or bounded request".into());
    }
    let peer = &v["recipient"];
    let sid = field(peer, "sessionId")?;
    let target = field(peer, "workspace")?;
    let endpoint = field(peer, "endpoint")?;
    if peer["alias"] != r.target
        || peer["harness"] != "opencode"
        || !Path::new(target).is_absolute()
    {
        return Err("wrong native peer route".into());
    }
    let a = Address {
        tool: "opencode".into(),
        session: sid.into(),
        route: json!({"server":endpoint,"directory":target,"username":peer["username"].as_str().unwrap_or("opencode"),"passwordEnv":field(peer,"passwordEnv")?}),
    };
    crate::phonebook::validate(&a)?;
    let k = Key {
        source: Source {
            harness: "codex",
            session_id: s,
            workspace: dir,
        },
        message_id: &r.message_id,
    };
    let key = hash(&k)?;
    let payload = hash(&r)?;
    let marker = format!("[hcoord-peer:{key}]");
    let identity = json!({"source":k.source,"target":{"sessionId":sid,"workspace":target,"endpoint":endpoint},"messageId":r.message_id});
    let state = Path::new(field(&v, "stateDirectory")?);
    if !state.is_absolute() {
        return Err("invalid hook receipt directory".into());
    }
    no_links(state)?;
    fs::create_dir_all(state).map_err(|_| "cannot create hook receipts")?;
    let file = state.join(format!("{key}.json"));
    let lock = file.with_extension("json.lock");
    no_links(&lock)?;
    let handle = fs::OpenOptions::new()
        .create_new(true)
        .write(true)
        .open(&lock)
        .map_err(|_| "peer reservation exists; inspect before recovery")?;
    let _lock = Lock(lock, Some(handle));
    let old = load(&file)?;
    let repeated = old.is_some();
    let mut rec = if let Some(x) = old {
        if x["identity"] != identity || x["payloadHash"] != payload || x["marker"] != marker {
            return Err("peer ID conflicts with saved route or payload".into());
        }
        x
    } else {
        crate::Native::pinned(&a, 10)?;
        let mut x = json!({"schemaVersion":1,"identity":identity,"payloadHash":payload,"sourceTurnId":turn,"sourceToolCallId":call,"marker":marker,"state":"unknown","preparedAt":now().to_rfc3339(),"attemptedAt":now().to_rfc3339(),"acceptedAt":null});
        save(&file, &x)?;
        let parent = r
            .reply_to
            .as_ref()
            .map(|s| format!(" reply_to={s}"))
            .unwrap_or_default();
        let text = format!(
            "{marker}\n[hcoord/v0.2 message_id={} correlation_id={} kind={} from=codex:{s}{parent}]\n{}",
            r.message_id, r.correlation_id, r.kind, r.body
        );
        let res = crate::submit(&Submission {
            target: a.clone(),
            text,
            queue: true,
            quiet: false,
            directory_query: true,
            timeout_seconds: 10,
        });
        x["state"] = res.state.into();
        if x["state"] == "accepted" {
            x["acceptedAt"] = now().to_rfc3339().into()
        }
        save(&file, &x)?;
        x
    };
    if matches!(
        rec["state"].as_str(),
        Some("attempted" | "unknown" | "prepared")
    ) && crate::observe(&a, &marker).ok().flatten().is_some()
    {
        rec["state"] = "accepted-reconciled".into();
        rec["acceptedAt"] = now().to_rfc3339().into();
        save(&file, &rec)?
    }
    rec["repeated"] = repeated.into();
    Ok(rec)
}

fn match_queue(q: &Value, r: &Value) -> bool {
    #[derive(Serialize)]
    struct Text<'a> {
        r#type: &'static str,
        text: &'a str,
    }
    let Some(xs) = q["input"].as_array() else {
        return false;
    };
    if xs.len() != 1
        || xs[0]["type"] != "text"
        || xs[0]
            .get("text_elements")
            .is_some_and(|e| !e.as_array().is_some_and(Vec::is_empty))
    {
        return false;
    }
    q["clientUserMessageId"] == r["clientUserMessageId"]
        && q["id"].as_str().is_some_and(|s| !s.is_empty())
        && xs[0]["text"]
            .as_str()
            .and_then(|t| {
                hash(&[Text {
                    r#type: "text",
                    text: t,
                }])
                .ok()
            })
            .is_some_and(|s| r["inputHash"] == s)
}
pub fn to_codex(mode: &str, profile: &Path) -> Result<Value> {
    let p = load(profile)?.ok_or("missing enrolled peer profile")?;
    let mut buf = vec![];
    std::io::stdin()
        .take(131073)
        .read_to_end(&mut buf)
        .map_err(|_| "invalid host envelope")?;
    if buf.len() > 131072 {
        return Err("oversized host envelope".into());
    }
    let env: Value = serde_json::from_slice(&buf).map_err(|_| "invalid peer envelope")?;
    let orig = &env["origin"];
    let s = field(orig, "sessionId")?;
    let dir = field(orig, "directory")?;
    let peer = &p["recipient"];
    let dest = field(peer, "threadId")?;
    let cwd = field(peer, "workspace")?;
    let exe = Path::new(field(&p, "codexPath")?);
    let state = Path::new(field(&p, "stateDirectory")?);
    let args = &env["args"];
    let mid = field(args, "messageId")?;
    if p["schemaVersion"] != 1
        || p["enabled"] != true
        || !crate::valid_session(s)
        || !Path::new(dir).is_absolute()
        || !Path::new(cwd).is_absolute()
        || p["workspace"] != dir
        || !p["sourceSessionIds"]
            .as_array()
            .is_some_and(|x| x.iter().any(|v| v == s))
        || !state.is_absolute()
        || !exe.is_absolute()
        || peer["harness"] != "codex"
        || !valid(mid, 8, 128)
        || !valid(dest, 8, 128)
    {
        return Err("source or recipient outside enrolled peer binding".into());
    }
    let request = if mode == "status" {
        if args.as_object().is_none_or(|o| o.len() != 1) {
            return Err("status takes only messageId".into());
        }
        None
    } else {
        let r: Request =
            serde_json::from_value(args.clone()).map_err(|_| "invalid peer tool arguments")?;
        if !matches!(r.kind.as_str(), "ask" | "answer")
            || r.kind == "answer" && r.reply_to.is_none()
            || r.reply_to.as_ref().is_some_and(|x| !valid(x, 8, 128))
            || !valid(&r.correlation_id, 8, 128)
            || r.body.trim().is_empty()
            || r.body.encode_utf16().count() > 4000
            || peer["alias"] != r.target
        {
            return Err("invalid bounded message or recipient alias".into());
        }
        Some(r)
    };
    let k = Key {
        source: Source {
            harness: "opencode",
            session_id: s,
            workspace: dir,
        },
        message_id: mid,
    };
    let key = hash(&k)?;
    let identity = json!({"source":k.source,"messageId":mid,"target":{"harness":"codex","threadId":dest,"workspace":cwd,"alias":peer["alias"],"codexPath":exe}});
    no_links(state)?;
    fs::create_dir_all(state).map_err(|_| "cannot open peer state")?;
    let file = state.join(format!("{key}.json"));
    let lp = file.with_extension("json.lock");
    no_links(&lp)?;
    let f = fs::OpenOptions::new()
        .write(true)
        .create_new(true)
        .open(&lp)
        .map_err(|_| "peer receipt busy; inspect before recovery")?;
    let _lock = Lock(lp, Some(f));
    let old = load(&file)?;
    let output = |r: &Value, repeated: bool| json!({"schemaVersion":1,"messageId":mid,"target":identity["target"],"state":r["state"],"nativeQueueId":r["nativeQueueId"],"repeated":repeated,"retryAllowed":false});
    let verify = |rpc: &mut crate::codex_proxy::Rpc<crate::codex_proxy::Pipes>| -> Result<String> {
        let v = rpc.call("thread/read", json!({"threadId":dest,"includeTurns":false}))?;
        let t = &v["thread"];
        if t["id"] != dest
            || t["cwd"] != cwd
            || !matches!(t["status"]["type"].as_str(), Some("idle" | "active"))
            || t["status"]["type"] == "active"
                && !t["status"]["activeFlags"]
                    .as_array()
                    .is_some_and(Vec::is_empty)
        {
            return Err(
                "Codex thread is not loaded, has pending approval/input, or its identity changed"
                    .into(),
            );
        }
        Ok(t["status"]["type"].as_str().unwrap().into())
    };
    if let Some(mut r) = old {
        if r["identity"] != identity
            || request
                .as_ref()
                .map(hash)
                .transpose()?
                .is_some_and(|x| r["payloadHash"] != x)
        {
            return Err("peer key conflicts with saved route or payload".into());
        }
        if matches!(
            r["state"].as_str(),
            Some("unknown" | "attempted" | "prepared")
        ) {
            let result = crate::codex_proxy::with(exe, Path::new(cwd), |rpc| {
                verify(rpc)?;
                let mut params = json!({"threadId":dest,"limit":100});
                for _ in 0..5 {
                    let page = rpc.call("thread/queue/list", params.clone())?;
                    if let Some(q) = page["data"]
                        .as_array()
                        .ok_or("bad native queue")?
                        .iter()
                        .find(|q| q["clientUserMessageId"] == r["clientUserMessageId"])
                    {
                        if match_queue(q, &r) {
                            return Ok(Some(q["id"].clone()));
                        }
                        break;
                    }
                    if let Some(cursor) = page["nextCursor"].as_str() {
                        params["cursor"] = cursor.into()
                    } else {
                        break;
                    }
                }
                Ok(None)
            });
            if let Ok(Some(id)) = result {
                r["state"] = "accepted-reconciled".into();
                r["nativeQueueId"] = id;
                r["acceptedAt"] = now().to_rfc3339().into();
                save(&file, &r)?
            }
        }
        return Ok(output(&r, true));
    }
    if mode == "status" {
        return Ok(json!({"messageId":mid,"state":"not-found"}));
    }
    let proof = hash(&(identity.clone(), &request, state))?;
    if mode == "inspect" {
        crate::codex_proxy::with(exe, Path::new(cwd), verify)?;
        return Ok(
            json!({"needsPermission":true,"target":peer["alias"],"threadId":dest,"workspace":cwd,"permissionBinding":proof}),
        );
    }
    if mode != "send" {
        return Err("unsupported native peer operation".into());
    }
    if env["permissionBinding"] != proof {
        return Err("peer mapping or payload changed since native permission check".into());
    }
    let r = request.unwrap();
    let parent = r
        .reply_to
        .as_ref()
        .map(|s| format!(" reply_to={s}"))
        .unwrap_or_default();
    let text = format!(
        "[hcoord-peer:{key}]\n[hcoord/v0.2 message_id={mid} correlation_id={} kind={} from=opencode:{s}{parent}]\n{}",
        r.correlation_id, r.kind, r.body
    );
    #[derive(Serialize)]
    struct Text<'a> {
        r#type: &'static str,
        text: &'a str,
    }
    let hash_input = hash(&[Text {
        r#type: "text",
        text: &text,
    }])?;
    let qid = format!(
        "{}-{}-5{}-a{}-{}",
        &key[..8],
        &key[8..12],
        &key[13..16],
        &key[17..20],
        &key[20..32]
    );
    let mut rec = json!({"schemaVersion":1,"identity":identity,"payloadHash":hash(&r)?,"inputHash":hash_input,"clientUserMessageId":qid,"state":"prepared","preparedAt":now().to_rfc3339(),"acceptedAt":null});
    let result = crate::codex_proxy::with(exe, Path::new(cwd), |rpc| {
        rec["recipientState"] = verify(rpc)?.into();
        rec["state"] = "unknown".into();
        rec["attemptedAt"] = now().to_rfc3339().into();
        save(&file, &rec)?;
        let ack=rpc.call("thread/queue/add",json!({"threadId":dest,"clientUserMessageId":qid,"input":[{"type":"text","text":text,"text_elements":[]}]}))?;
        let q = &ack["queuedSubmission"];
        if match_queue(q, &rec) {
            rec["state"] = "accepted".into();
            rec["nativeQueueId"] = q["id"].clone();
            rec["acceptedAt"] = now().to_rfc3339().into();
            save(&file, &rec)?
        }
        Ok(())
    });
    if let Err(e) = result
        && load(&file)?.is_none()
    {
        return Err(e);
    }
    Ok(output(&rec, false))
}
