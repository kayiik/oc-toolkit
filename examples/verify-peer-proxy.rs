//! Offline acceptance fixture: run `cargo run --example verify-peer-proxy --
//! ABSOLUTE_OC_TOOLKIT_EXE`. This executable doubles as the synthetic native
//! Codex child, so the test exercises actual bidirectional stdio on Windows.
use serde_json::{Value, json};
use std::{
    fs,
    io::{self, Read, Write},
    path::{Path, PathBuf},
    process::{Command, Stdio},
};
use tungstenite::Message;
struct Duplex;
impl Read for Duplex {
    fn read(&mut self, b: &mut [u8]) -> io::Result<usize> {
        io::stdin().read(b)
    }
}
impl Write for Duplex {
    fn write(&mut self, b: &[u8]) -> io::Result<usize> {
        io::stdout().write(b)
    }
    fn flush(&mut self) -> io::Result<()> {
        io::stdout().flush()
    }
}
fn native() {
    let cwd = std::env::current_dir().unwrap();
    let mut ws = tungstenite::accept(Duplex).unwrap();
    while let Ok(msg) = ws.read() {
        if !msg.is_text() {
            continue;
        }
        let v: Value = serde_json::from_str(msg.to_text().unwrap()).unwrap();
        let params = &v["params"];
        let res = match v["method"].as_str().unwrap() {
            "initialized" => continue,
            "initialize" => {
                assert_eq!(params["capabilities"]["experimentalApi"], true);
                json!({})
            }
            "thread/read" => {
                json!({"thread":{"id":params["threadId"],"cwd":cwd,"status":{"type":"idle"}}})
            }
            "thread/queue/list" => {
                json!({"data":[serde_json::from_slice::<Value>(&fs::read("queue.json").unwrap()).unwrap()]})
            }
            "thread/queue/add" => {
                let q = json!({"id":"queue-item-1","clientUserMessageId":params["clientUserMessageId"],"input":params["input"]});
                let mut f = fs::OpenOptions::new()
                    .write(true)
                    .create_new(true)
                    .open("queue.json")
                    .expect("repeated native submission");
                f.write_all(q.to_string().as_bytes()).unwrap();
                f.sync_all().unwrap();
                if !cwd.join("ack").exists() {
                    return;
                }
                json!({"queuedSubmission":q})
            }
            unexpected => panic!("unexpected native method {unexpected}"),
        };
        ws.send(Message::text(
            json!({"id":v["id"],"result":res}).to_string(),
        ))
        .unwrap();
    }
}
struct Temp(PathBuf);
impl Drop for Temp {
    fn drop(&mut self) {
        let _ = fs::remove_dir_all(&self.0);
    }
}
fn scenario(bin: &Path, ack: bool) {
    let tmp = Temp(std::env::temp_dir().join(oc_toolkit::relay::random_id().unwrap()));
    fs::create_dir_all(&tmp.0).unwrap();
    let p = tmp.0.join("profile.json");
    let target = "12345678-9999-0000-0000-000000000001";
    let source = "ses_fixtureworker0003";
    if ack {
        fs::write(tmp.0.join("ack"), "ok").unwrap()
    }
    fs::write(&p,json!({"schemaVersion":1,"enabled":true,"workspace":tmp.0,"sourceSessionIds":[source],"stateDirectory":tmp.0.join("state"),"codexPath":std::env::current_exe().unwrap(),"recipient":{"harness":"codex","alias":"review","workspace":tmp.0,"threadId":target}}).to_string()).unwrap();
    let invoke = |mode: &str, v: &Value, ok| {
        let mut child = Command::new(bin)
            .args(["opencode-peer-worker", mode, "--profile"])
            .arg(&p)
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .stderr(Stdio::piped())
            .spawn()
            .unwrap();
        writeln!(child.stdin.take().unwrap(), "{v}").unwrap();
        let o = child.wait_with_output().unwrap();
        assert_eq!(
            o.status.success(),
            ok,
            "{}",
            String::from_utf8_lossy(&o.stderr)
        );
        if ok {
            serde_json::from_slice(&o.stdout).unwrap()
        } else {
            Value::Null
        }
    };
    let mut req = json!({"origin":{"sessionId":source,"directory":tmp.0},"args":{"target":"review","messageId":"peer-msg-0001","correlationId":"topic-001","kind":"ask","body":"Fixture message"}});
    let pre = invoke("inspect", &req, true);
    assert_eq!(pre["threadId"], target);
    invoke("send", &req, false);
    assert!(!tmp.0.join("queue.json").exists());
    req["permissionBinding"] = pre["permissionBinding"].clone();
    let sent = invoke("send", &req, true);
    assert_eq!(sent["state"], if ack { "accepted" } else { "unknown" });
    let repeat = invoke("send", &req, true);
    assert_eq!(
        repeat["state"],
        if ack {
            "accepted"
        } else {
            "accepted-reconciled"
        }
    );
    assert_eq!(repeat["nativeQueueId"], "queue-item-1");
    assert_eq!(repeat["repeated"], true);
    req["args"]["body"] = "changed".into();
    invoke("send", &req, false);
}
fn main() {
    let args: Vec<_> = std::env::args_os().skip(1).collect();
    if args.len() == 2 && args[0] == "app-server" && args[1] == "proxy" {
        native();
        return;
    }
    assert_eq!(args.len(), 1);
    for ack in [true, false] {
        scenario(Path::new(&args[0]), ack)
    }
    println!("PASS native stdio queue admission and durable duplicate");
    println!("PASS lost native reply reconciles original queue entry without another add");
}
