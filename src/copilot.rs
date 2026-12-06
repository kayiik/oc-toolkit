//! Return through the enrolled extension's native SDK pipe. Only the extension
//! owns the live session object. A missing acknowledgement never permits replay.
use crate::{
    Result,
    dot_source::{Mutex, id, load, now, save, valid},
};
use serde_json::{Value, json};
use std::path::Path;
#[cfg(windows)]
fn pipe(path: &str, request: &Value) -> Result<Value> {
    use tokio::{
        io::{AsyncBufReadExt, AsyncReadExt, AsyncWriteExt, BufReader},
        net::windows::named_pipe::ClientOptions,
    };
    std::thread::scope(|scope| {
        scope
            .spawn(|| {
                tokio::runtime::Builder::new_current_thread()
                    .enable_all()
                    .build()
                    .map_err(|_| "SDK pipe runtime unavailable")?
                    .block_on(async {
                        tokio::time::timeout(std::time::Duration::from_millis(3700), async {
                            let mut p = ClientOptions::new()
                                .open(path)
                                .map_err(|_| "SDK return pipe unavailable")?;
                            let mut b =
                                serde_json::to_vec(request).map_err(|_| "invalid SDK request")?;
                            b.push(b'\n');
                            p.write_all(&b)
                                .await
                                .map_err(|_| "SDK acknowledgement unknown")?;
                            let mut reply = String::new();
                            BufReader::new(p.take(16385))
                                .read_line(&mut reply)
                                .await
                                .map_err(|_| "SDK acknowledgement unknown")?;
                            if reply.len() > 16384 || !reply.ends_with('\n') {
                                return Err("invalid SDK response".into());
                            }
                            serde_json::from_str(&reply).map_err(|_| "invalid SDK response".into())
                        })
                        .await
                        .map_err(|_| "SDK acknowledgement unknown")?
                    })
            })
            .join()
            .map_err(|_| "SDK worker interrupted")?
    })
}
#[cfg(not(windows))]
fn pipe(_: &str, _: &Value) -> Result<Value> {
    Err("Copilot SDK return requires the Windows profile".into())
}
pub(crate) fn reply(
    profile: &Path,
    root: &Path,
    r: &Value,
    key: &str,
    text: &str,
    wake: bool,
) -> Result<Value> {
    let sid = r["sessionId"].as_str().ok_or("missing Copilot source")?;
    let dir = r["directory"].as_str().ok_or("missing Copilot directory")?;
    let cor = r["correlationId"]
        .as_str()
        .filter(|x| valid(x, 1, 96))
        .ok_or("invalid correlation")?;
    if text.encode_utf16().count() > 8000 {
        return Err("reply exceeds native SDK bound".into());
    }
    let norm = |x: &str| x.replace('/', "\\").to_lowercase();
    let material = format!(
        "{}|{sid}|{}",
        norm(profile.to_str().ok_or("invalid profile path")?),
        norm(dir)
    );
    let channel = format!(r"\\.\pipe\{}", id("dotbridge-copilot-", &material));
    let rid = id("req_", &format!("{sid}|{key}"));
    let marker = format!("[dotbridge-out:{rid} root:{cor} hop:1]");
    let file = root.join("dispatch").join(format!("{rid}.json"));
    let _lock = Mutex::get(root, &format!("dispatch-{rid}"))?;
    let hash = id("sha_", text);
    let mut rec = if let Some(v) = load(&file)? {
        if v["requestId"] != rid
            || v["harness"] != "copilot"
            || v["sessionId"] != sid
            || v["directory"] != dir
            || v["marker"] != marker
            || v["wake"] != wake
            || v["textSha256"] != hash
        {
            return Err("Copilot dispatch conflicts with saved return".into());
        }
        v
    } else {
        let mut v = json!({"schemaVersion":1,"requestId":rid,"harness":"copilot","idempotencyKey":key,"sessionId":sid,"directory":dir,"marker":marker,"textSha256":hash,"wake":wake,"state":if wake{"attempted"}else{"rejected"},"receipt":file,"preparedAt":now().to_rfc3339()});
        save(&file, &v)?;
        if wake {
            let ack = pipe(
                &channel,
                &json!({"operation":"send","sessionId":sid,"directory":dir,"marker":marker,"text":text}),
            );
            v["state"] = if ack.is_ok_and(|x| x["accepted"] == true) {
                "accepted"
            } else {
                "unknown"
            }
            .into()
        }
        v
    };
    if matches!(
        rec["state"].as_str(),
        Some("attempted" | "unknown" | "prepared")
    ) {
        rec["state"] = if pipe(&channel, &json!({"operation":"find","marker":marker}))
            .is_ok_and(|x| x["found"] == true)
        {
            "accepted-reconciled"
        } else {
            "unknown"
        }
        .into()
    }
    rec["updatedAt"] = now().to_rfc3339().into();
    save(&file, &rec)?;
    Ok(rec)
}
