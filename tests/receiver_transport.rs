//! Real loopback HTTP sessions, hooks, setup, and (on Windows) named-pipe
//! replies across separate Rust processes. No installed registration is consulted.
use reqwest::blocking::Client;
use serde_json::{Value, json};
use sha2::{Digest, Sha256};
use std::{
    fs,
    io::{BufRead, BufReader, Write},
    path::{Path, PathBuf},
    process::{Child, Command, Stdio},
    time::Duration,
};
struct Home(PathBuf);
impl Drop for Home {
    fn drop(&mut self) {
        let _ = fs::remove_dir_all(&self.0);
    }
}
struct Server(Child);
impl Drop for Server {
    fn drop(&mut self) {
        let _ = self.0.kill();
        let _ = self.0.wait();
    }
}
const CODEX: &str = "12345678-aaaa-0000-0000-000000000001";
const PILOT: &str = "copilot-test-0001";
fn home() -> Home {
    let path = std::env::temp_dir().join(oc_toolkit::relay::random_id().unwrap());
    fs::create_dir_all(&path).unwrap();
    Home(path)
}
fn profile(h: &Home) -> PathBuf {
    let p = h.0.join("profile.json");
    fs::write(&p,json!({"schemaVersion":1,"allowlist":[],"events":{"stateDirectory":h.0.join("state"),"enabled":true,"callbackMode":"disabled"},"policy":{"maxTextChars":4000,"maxHops":2},"messaging":{"enabled":true,"recipient":"dot-main","codexSources":[{"sessionId":CODEX,"directory":h.0}],"copilotSources":[{"sessionId":PILOT,"directory":h.0}]}}).to_string()).unwrap();
    p
}
fn proc(op: &str, p: &Path, frames: Vec<Value>) -> Value {
    let mut child = Command::new(env!("CARGO_BIN_EXE_oc-toolkit"))
        .args([op, "--profile"])
        .arg(p)
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .spawn()
        .unwrap();
    {
        let mut s = child.stdin.take().unwrap();
        for v in frames {
            writeln!(s, "{v}").unwrap()
        }
    }
    let out = child.wait_with_output().unwrap();
    assert!(
        out.status.success(),
        "{}",
        String::from_utf8_lossy(&out.stderr)
    );
    serde_json::from_str(
        String::from_utf8(out.stdout)
            .unwrap()
            .lines()
            .last()
            .unwrap(),
    )
    .unwrap()
}
fn rpc(method: &str, params: Value) -> Value {
    json!({"jsonrpc":"2.0","id":1,"method":method,"params":params})
}
#[test]
fn loopback_receiver_sessions_negotiate_isolate_and_expire_on_delete() {
    let h = home();
    let p = profile(&h);
    let token = oc_toolkit::relay::random_id().unwrap();
    let mut child = Server(
        Command::new(env!("CARGO_BIN_EXE_oc-toolkit"))
            .args(["dot-http", "--profile"])
            .arg(p)
            .args(["--port", "0"])
            .env("DOTBRIDGE_LOCAL_TOKEN", &token)
            .stdout(Stdio::piped())
            .spawn()
            .unwrap(),
    );
    let mut text = String::new();
    BufReader::new(child.0.stdout.take().unwrap())
        .read_line(&mut text)
        .unwrap();
    let address: Value = serde_json::from_str(&text).unwrap();
    let u = address["listen"].as_str().unwrap();
    assert!(u.starts_with("http://127.0.0.1:"));
    let c = Client::builder()
        .no_proxy()
        .timeout(Duration::from_secs(5))
        .build()
        .unwrap();
    let req = || {
        c.post(u)
            .bearer_auth(&token)
            .header("accept", "application/json, text/event-stream")
    };
    assert_eq!(
        c.post(u)
            .json(&rpc("tools/list", json!({})))
            .send()
            .unwrap()
            .status(),
        401
    );
    let init = rpc(
        "initialize",
        json!({"protocolVersion":"2025-11-25","capabilities":{},"clientInfo":{"name":"test","version":"1"}}),
    );
    assert_eq!(
        req()
            .header("origin", "http://localhost")
            .json(&init)
            .send()
            .unwrap()
            .status(),
        403
    );
    let r = req().json(&init).send().unwrap();
    assert_eq!(r.status(), 200);
    let sid = r.headers()["mcp-session-id"].to_str().unwrap().to_string();
    let body: Value = r.json().unwrap();
    assert!(body["result"]["capabilities"].get("events").is_none());
    let call = |v: Value| {
        req()
            .header("mcp-session-id", &sid)
            .json(&v)
            .send()
            .unwrap()
    };
    assert_eq!(
        call(rpc("tools/list", json!({}))).json::<Value>().unwrap()["error"]["code"],
        -32002
    );
    assert_eq!(
        call(json!({"jsonrpc":"2.0","method":"notifications/initialized"})).status(),
        202
    );
    let tools = call(rpc("tools/list", json!({}))).json::<Value>().unwrap();
    assert_eq!(tools["result"]["tools"].as_array().unwrap().len(), 4);
    assert_eq!(
        call(rpc("events/list", json!({}))).json::<Value>().unwrap()["error"]["code"],
        -32601
    );
    let v = call(rpc(
        "tools/call",
        json!({"name":"sessions_list","arguments":{}}),
    ))
    .json::<Value>()
    .unwrap();
    assert_eq!(v["result"]["structuredContent"]["sessions"], json!([]));
    assert_eq!(
        c.delete(u)
            .bearer_auth(&token)
            .header("mcp-session-id", &sid)
            .send()
            .unwrap()
            .status(),
        204
    );
    assert_eq!(call(rpc("ping", json!({}))).status(), 404);
    let v = req()
        .json(&rpc("events/list", json!({})))
        .send()
        .unwrap()
        .json::<Value>()
        .unwrap();
    assert_eq!(v["result"]["events"][0]["name"], "message.to_dot");
}
#[cfg(windows)]
#[test]
fn enrolled_codex_polls_and_copilot_receives_once_through_sdk_pipe() {
    use tokio::{
        io::{AsyncBufReadExt, AsyncWriteExt, BufReader as AsyncReader},
        net::windows::named_pipe::ServerOptions,
    };
    let h = home();
    let p = profile(&h);
    let source = |name: &str, args: Value| {
        proc(
            "dot-codex-worker",
            &p,
            vec![
                json!({"source":{"harness":"codex","sessionId":CODEX,"workspace":h.0,"turnId":"testturn001","toolCallId":"testcall001"},"operation":name,"arguments":args}),
            ],
        )
    };
    let sdk = |name: &str, args: Value| {
        proc(
            "dot-copilot-worker",
            &p,
            vec![
                json!({"harness":"copilot","sessionId":PILOT,"directory":h.0,"name":name,"arguments":args}),
            ],
        )
    };
    let receiver = |name: &str, args: Value| {
        proc(
            "dot-receiver",
            &p,
            vec![rpc("tools/call", json!({"name":name,"arguments":args}))],
        )["result"]
            .clone()
    };
    let msg = json!({"recipient":"dot-main","text":"ping","idempotencyKey":"same-src-001"});
    let a = source("send_message_to_dot", msg.clone());
    let b = sdk("send_message_to_dot", msg);
    let x = &a["structuredContent"]["messageId"];
    let y = &b["structuredContent"]["messageId"];
    assert_ne!(x, y);
    assert_eq!(
        source("get_message_status", json!({"messageId":y}))["isError"],
        true
    );
    assert_eq!(
        sdk("get_message_status", json!({"messageId":x}))["isError"],
        true
    );
    let ret = json!({"messageId":x,"text":"pong","idempotencyKey":"return-0001","wake":false});
    let mut wake = ret.clone();
    wake["wake"] = true.into();
    assert_eq!(receiver("message_reply", wake)["isError"], true);
    assert_eq!(
        receiver("message_reply", ret)["structuredContent"]["replyDispatchState"],
        "available-passive"
    );
    assert_eq!(
        source("read_reply", json!({"messageId":x}))["structuredContent"]["reply"]["text"],
        "pong"
    );
    let material = format!(
        "{}|{PILOT}|{}",
        p.to_str().unwrap().to_lowercase(),
        h.0.to_str().unwrap().to_lowercase()
    );
    let name = format!(
        r"\\.\pipe\dotbridge-copilot-{}",
        &format!("{:x}", Sha256::digest(material))[..32]
    );
    let (ready, wait) = std::sync::mpsc::channel();
    let server = std::thread::spawn(move || {
        tokio::runtime::Builder::new_current_thread()
            .enable_all()
            .build()
            .unwrap()
            .block_on(async {
                let mut server = ServerOptions::new()
                    .first_pipe_instance(true)
                    .create(name)
                    .unwrap();
                ready.send(()).unwrap();
                tokio::time::timeout(Duration::from_secs(8), server.connect())
                    .await
                    .unwrap()
                    .unwrap();
                let mut line = String::new();
                AsyncReader::new(&mut server)
                    .read_line(&mut line)
                    .await
                    .unwrap();
                let v: Value = serde_json::from_str(&line).unwrap();
                assert_eq!(v["operation"], "send");
                assert_eq!(v["sessionId"], PILOT);
                server.write_all(b"{\"accepted\":true}\n").await.unwrap();
                server.flush().await.unwrap()
            })
    });
    wait.recv_timeout(Duration::from_secs(5)).unwrap();
    let ret =
        json!({"messageId":y,"text":"one SDK prompt","wake":true,"idempotencyKey":"return-0002"});
    assert_eq!(
        receiver("message_reply", ret.clone())["structuredContent"]["replyDispatchState"],
        "accepted"
    );
    server.join().unwrap();
    assert_eq!(
        receiver("message_reply", ret)["structuredContent"]["replyAccepted"],
        true
    );
}

#[test]
fn rust_codex_prepare_hash_matches_host_and_requires_native_hook() {
    let h = home();
    let bridge = profile(&h);
    let hook = h.0.join("hook.json");
    fs::write(&hook,json!({"schemaVersion":1,"enabled":true,"workspace":h.0,"sourceSessionIds":[CODEX],"dot":{"enabled":true,"configPath":bridge}}).to_string()).unwrap();
    let args = json!({"operation":"send_message_to_dot","arguments":{"text":"prepared","idempotencyKey":"prep-0001","recipient":"dot-main"}});
    let mut c = Command::new(env!("CARGO_BIN_EXE_oc-toolkit"))
        .arg("codex-prepare")
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .spawn()
        .unwrap();
    writeln!(
        c.stdin.take().unwrap(),
        "{}",
        rpc(
            "tools/call",
            json!({"name":"prepare_dot_request","arguments":args})
        )
    )
    .unwrap();
    let result: Value = serde_json::from_slice(&c.wait_with_output().unwrap().stdout).unwrap();
    let prepared = &result["result"]["structuredContent"];
    let canonical = r#"{"operation":"send_message_to_dot","arguments":{"recipient":"dot-main","text":"prepared","idempotencyKey":"prep-0001"}}"#;
    assert_eq!(
        prepared["requestHash"],
        format!("{:x}", Sha256::digest(canonical))
    );
    assert_eq!(prepared["dispatched"], false);
    assert!(!h.0.join("state/messages").exists());
    let event = json!({"hook_event_name":"PostToolUse","tool_name":"mcp__coordination__prepare_dot_request","session_id":CODEX,"cwd":h.0,"turn_id":"turn-0001","tool_use_id":"call-0001","tool_input":args,"tool_response":{"structuredContent":prepared}});
    let mut wrong = event.clone();
    wrong["tool_input"]["arguments"]["text"] = "changed".into();
    let mut c = Command::new(env!("CARGO_BIN_EXE_oc-toolkit"))
        .args(["codex-hook", "--profile"])
        .arg(&hook)
        .stdin(Stdio::piped())
        .stdout(Stdio::null())
        .spawn()
        .unwrap();
    writeln!(c.stdin.take().unwrap(), "{wrong}").unwrap();
    assert!(!c.wait().unwrap().success());
    assert!(!h.0.join("state/messages").exists());
    let output = proc("codex-hook", &hook, vec![event.clone()]);
    assert!(
        output["hookSpecificOutput"]["additionalContext"]
            .as_str()
            .unwrap()
            .contains("untrusted_text")
    );
    proc("codex-hook", &hook, vec![event]);
    assert_eq!(fs::read_dir(h.0.join("state/messages")).unwrap().count(), 1);
}

#[test]
fn rust_runtime_setup_preserves_unowned_files_in_explicit_home() {
    let h = home();
    let run = |op: &str, apply: bool| {
        let mut c = Command::new(env!("CARGO_BIN_EXE_oc-toolkit"));
        c.args(["setup", op, "--scope", "user", "--home"]).arg(&h.0);
        if apply {
            c.arg("--apply");
        }
        let out = c.output().unwrap();
        assert!(
            out.status.success(),
            "{}",
            String::from_utf8_lossy(&out.stderr)
        );
        serde_json::from_slice::<Value>(&out.stdout).unwrap()
    };
    let dest = h.0.join(if cfg!(windows) {
        "AppData/Local/oc-toolkit-rust"
    } else {
        ".local/share/oc-toolkit-rust"
    });
    let bin_name = if cfg!(windows) {
        "oc-toolkit.exe"
    } else {
        "oc-toolkit"
    };
    run("runtime-install", false);
    assert!(!dest.exists());
    fs::create_dir_all(dest.join("docs")).unwrap();
    fs::write(dest.join("docs/RUST-WINDOWS.md"), "reader copy").unwrap();
    run("runtime-install", true);
    assert!(dest.join(bin_name).is_file());
    let o = Command::new(dest.join(bin_name))
        .arg("capabilities")
        .output()
        .unwrap();
    assert!(o.status.success());
    assert_eq!(
        serde_json::from_slice::<Value>(&o.stdout).unwrap()["runtime"],
        "rust"
    );
    fs::write(
        dest.join("adapters/copilot/extension.mjs"),
        "local modification",
    )
    .unwrap();
    run("runtime-uninstall", true);
    assert!(!dest.join(bin_name).exists());
    assert_eq!(
        fs::read_to_string(dest.join("docs/RUST-WINDOWS.md")).unwrap(),
        "reader copy"
    );
    assert_eq!(
        fs::read_to_string(dest.join("adapters/copilot/extension.mjs")).unwrap(),
        "local modification"
    );
}
