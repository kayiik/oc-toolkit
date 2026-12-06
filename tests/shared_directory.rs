//! Shared coordination-group directory & router regression tests.
//!
//! Covers:
//! 1. One-time registration of B on B's owning directory (`directory-serve` and
//!    `dot-http --state DIR`).
//! 2. Fresh client state for A (empty `--state` dir, no local `participants.json`,
//!    no copy of B's credentials) resolving B by name, sending into B's exact
//!    native conversation, and receiving B's contextual correlated reply.
//! 3. Strict credential isolation: B's `passwordEnv` / `sessionFile` / local
//!    paths never appear in `/v1/participants`, `/v1/resolve`, `/v1/send`,
//!    `/v1/receive`, or `/v1/messages/{id}` responses; unauthorized callers and
//!    browser `Origin` headers are refused.
//! 4. Capability-based receipts: repeat with same ID deduplicates without a
//!    second native POST; different payload with same ID fails closed.
use serde_json::{Value, json};
use std::{
    collections::HashMap,
    fs,
    io::{BufRead, BufReader, Read, Write},
    net::{TcpListener, TcpStream},
    path::PathBuf,
    process::{Child, Command, Stdio},
    sync::{
        Arc, Mutex,
        atomic::{AtomicBool, Ordering},
    },
    thread,
    time::Duration,
};

struct Temp(PathBuf);
impl Temp {
    fn new() -> Self {
        let p = std::env::temp_dir().join(oc_toolkit::relay::random_id().unwrap());
        fs::create_dir_all(&p).unwrap();
        Self(p)
    }
}
impl Drop for Temp {
    fn drop(&mut self) {
        let _ = fs::remove_dir_all(&self.0);
    }
}

struct Proc(Child);
impl Drop for Proc {
    fn drop(&mut self) {
        let _ = self.0.kill();
        let _ = self.0.wait();
    }
}

type Handler = dyn Fn(&str, &HashMap<String, String>, Value) -> (u16, Value) + Send + Sync;
struct MockHost {
    url: String,
    stop: Arc<AtomicBool>,
    thread: Option<thread::JoinHandle<()>>,
}
impl MockHost {
    fn new(
        f: impl Fn(&str, &HashMap<String, String>, Value) -> (u16, Value) + Send + Sync + 'static,
    ) -> Self {
        let l = TcpListener::bind("127.0.0.1:0").unwrap();
        let url = format!("http://{}", l.local_addr().unwrap());
        let stop = Arc::new(AtomicBool::new(false));
        let flag = stop.clone();
        let th = thread::spawn(move || {
            for sock in l.incoming() {
                if flag.load(Ordering::SeqCst) {
                    break;
                }
                if let Ok(s) = sock {
                    serve_one(s, &f);
                }
            }
        });
        Self {
            url,
            stop,
            thread: Some(th),
        }
    }
}
impl Drop for MockHost {
    fn drop(&mut self) {
        self.stop.store(true, Ordering::SeqCst);
        let _ = TcpStream::connect(self.url.trim_start_matches("http://"));
        if let Some(t) = self.thread.take() {
            let _ = t.join();
        }
    }
}
fn serve_one(mut s: TcpStream, f: &Handler) {
    let _ = s.set_read_timeout(Some(Duration::from_secs(3)));
    let mut buf = Vec::new();
    let mut b = [0u8; 1];
    while !buf.ends_with(b"\r\n\r\n") {
        if s.read_exact(&mut b).is_err() {
            return;
        }
        buf.push(b[0]);
    }
    let h = String::from_utf8(buf).unwrap();
    let mut it = h.lines();
    let first = it.next().unwrap();
    let mut headers = HashMap::new();
    for line in it {
        if let Some((k, v)) = line.split_once(':') {
            headers.insert(k.to_lowercase(), v.trim().to_owned());
        }
    }
    let n = headers
        .get("content-length")
        .and_then(|v| v.parse().ok())
        .unwrap_or(0);
    let mut body = vec![0u8; n];
    if n > 0 && s.read_exact(&mut body).is_err() {
        return;
    }
    let input = if n == 0 {
        Value::Null
    } else {
        serde_json::from_slice(&body).unwrap_or(Value::Null)
    };
    let (status, out) = f(first, &headers, input);
    let payload = out.to_string();
    let _ = write!(
        s,
        "HTTP/1.1 {status} OK\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{payload}",
        payload.len()
    );
}

fn cli(args: &[&str], env_pairs: &[(&str, &str)], expect_ok: bool) -> Value {
    let mut cmd = Command::new(env!("CARGO_BIN_EXE_oc-toolkit"));
    cmd.args(args)
        .env_remove("OC_TOOLKIT_DIRECTORY_URL")
        .env_remove("OC_TOOLKIT_DIRECTORY_TOKEN")
        .env_remove("OWNING_SIDE_ONLY_PW");
    for (k, v) in env_pairs {
        cmd.env(k, v);
    }
    let out = cmd.output().unwrap();
    assert_eq!(
        out.status.success(),
        expect_ok,
        "args={args:?}\nstdout={}\nstderr={}",
        String::from_utf8_lossy(&out.stdout),
        String::from_utf8_lossy(&out.stderr)
    );
    if out.stdout.is_empty() {
        Value::Null
    } else {
        serde_json::from_slice(&out.stdout).unwrap()
    }
}

#[test]
fn fresh_host_resolves_once_registered_peer_sends_into_native_session_and_gets_reply_without_credentials()
 {
    let tmp = Temp::new();
    let router_state = tmp.0.join("router-state");
    let fresh_a_state = tmp.0.join("fresh-host-a");
    fs::create_dir_all(&fresh_a_state).unwrap();

    // Two distinct native OpenCode conversations: A (ses_hostA0001) and B (ses_hostB0002)
    let dir_a = tmp.0.join("work-a").to_str().unwrap().to_owned();
    let dir_b = tmp.0.join("work-b").to_str().unwrap().to_owned();
    let inbox_a = Arc::new(Mutex::new(Vec::<Value>::new()));
    let inbox_b = Arc::new(Mutex::new(Vec::<Value>::new()));
    let posts_b = Arc::new(Mutex::new(0u32));

    let ia = inbox_a.clone();
    let ib = inbox_b.clone();
    let pb = posts_b.clone();
    let da = dir_a.clone();
    let db = dir_b.clone();

    let native = MockHost::new(move |line, headers, body| {
        // Owning-side router must present B's native Basic credential; fresh client never has it.
        assert!(
            headers
                .get("authorization")
                .is_some_and(|a| a.starts_with("Basic "))
        );
        let mut parts = line.split_whitespace();
        let method = parts.next().unwrap();
        let path = parts.next().unwrap();
        let segs: Vec<&str> = path.split('?').next().unwrap().split('/').collect();
        let sid = segs.get(3).copied().unwrap_or("");
        let leaf = segs.get(4).copied().unwrap_or("");
        let (dir, box_ref) = if sid == "ses_hostA0001" {
            (&da, &ia)
        } else if sid == "ses_hostB0002" {
            (&db, &ib)
        } else {
            return (404, json!({"error": "unknown session"}));
        };
        match (method, leaf) {
            ("GET", "") => (200, json!({"data": {"id": sid, "directory": dir}})),
            ("GET", "message") => (200, json!({"data": box_ref.lock().unwrap().clone()})),
            ("GET", "inbox") => (200, json!({"data": []})),
            ("POST", "prompt") => {
                if sid == "ses_hostB0002" {
                    *pb.lock().unwrap() += 1;
                }
                let id = format!("msg_{}_{}", sid, box_ref.lock().unwrap().len() + 1);
                box_ref.lock().unwrap().push(json!({
                    "info": {"id": id, "role": "user"},
                    "parts": [{"type": "text", "text": body["text"]}]
                }));
                (200, json!({"id": id, "sessionID": sid}))
            }
            _ => (404, json!({"error": "unsupported"})),
        }
    });

    // Register A and B ONCE on the owning directory side (simulating B registering on its own host).
    let addr_a = tmp.0.join("a.json");
    let addr_b = tmp.0.join("b.json");
    fs::write(
        &addr_a,
        json!({
            "tool": "opencode",
            "session": "ses_hostA0001",
            "route": {
                "server": native.url,
                "directory": dir_a,
                "username": "opencode",
                "passwordEnv": "OWNING_SIDE_ONLY_PW"
            }
        })
        .to_string(),
    )
    .unwrap();
    fs::write(
        &addr_b,
        json!({
            "tool": "opencode",
            "session": "ses_hostB0002",
            "route": {
                "server": native.url,
                "directory": dir_b,
                "username": "opencode",
                "passwordEnv": "OWNING_SIDE_ONLY_PW"
            }
        })
        .to_string(),
    )
    .unwrap();
    let rs = router_state.to_str().unwrap();
    cli(
        &[
            "announce",
            "--state",
            rs,
            "--to",
            "host-a",
            "--address",
            addr_a.to_str().unwrap(),
        ],
        &[],
        true,
    );
    cli(
        &[
            "announce",
            "--state",
            rs,
            "--to",
            "host-b",
            "--address",
            addr_b.to_str().unwrap(),
        ],
        &[],
        true,
    );

    // Start the shared directory/router on owning host (holding OWNING_SIDE_ONLY_PW).
    let dir_token = "dir-bearer-".to_owned() + &oc_toolkit::relay::random_id().unwrap();
    let mut server = Proc(
        Command::new(env!("CARGO_BIN_EXE_oc-toolkit"))
            .args(["directory-serve", "--state", rs, "--port", "0"])
            .env("OC_TOOLKIT_DIRECTORY_TOKEN", &dir_token)
            .env("OWNING_SIDE_ONLY_PW", "secret-stays-on-owner")
            .stdout(Stdio::piped())
            .stderr(Stdio::piped())
            .spawn()
            .unwrap(),
    );
    let mut line = String::new();
    BufReader::new(server.0.stdout.take().unwrap())
        .read_line(&mut line)
        .unwrap();
    let listen: Value = serde_json::from_str(&line).unwrap();
    let dir_url = listen["listen"].as_str().unwrap();

    // Fresh host A points to the ONE configured directory address — no local participants.json,
    // and NO OWNING_SIDE_ONLY_PW in its environment!
    let fa = fresh_a_state.to_str().unwrap();
    assert!(!fresh_a_state.join("participants.json").exists());
    cli(
        &["directory-use", "--state", fa, "--directory-url", dir_url],
        &[],
        true,
    );
    let client_env = [("OC_TOOLKIT_DIRECTORY_TOKEN", dir_token.as_str())];

    // 1. Resolve B by name from fresh client state: must NOT expose OWNING_SIDE_ONLY_PW or host path
    let resolved = cli(
        &["resolve", "--state", fa, "--to", "host-b"],
        &client_env,
        true,
    );
    assert_eq!(resolved["label"], "host-b");
    assert_eq!(resolved["session"], "ses_hostB0002");
    assert_eq!(resolved["adapter"], "rust-opencode");
    assert_eq!(resolved["capabilities"]["send"], true);
    let serialized = resolved.to_string();
    assert!(!serialized.contains("OWNING_SIDE_ONLY_PW"));
    assert!(!serialized.contains("secret-stays-on-owner"));
    assert!(!serialized.contains("work-b"));

    // 2. Unauthorized client & Origin header refused
    cli(&["list", "--state", fa], &[], false);
    let http_client = reqwest::blocking::Client::builder()
        .no_proxy()
        .timeout(Duration::from_secs(5))
        .build()
        .unwrap();
    assert_eq!(
        http_client
            .get(format!("{dir_url}/v1/participants"))
            .bearer_auth(&dir_token)
            .header("origin", "https://evil.example")
            .send()
            .unwrap()
            .status(),
        403
    );

    // 3. Fresh A sends to B by name -> admitted into B's exact existing native conversation
    let sent = cli(
        &[
            "send",
            "--state",
            fa,
            "--to",
            "host-b",
            "--from",
            "host-a",
            "--id",
            "shared-msg-1",
            "--root",
            "topic-shared",
            "--text",
            "What is the shared value?",
        ],
        &client_env,
        true,
    );
    assert_eq!(sent["state"], "accepted");
    assert_eq!(sent["nativeReference"], "msg_ses_hostB0002_1");
    assert!(!sent.to_string().contains("OWNING_SIDE_ONLY_PW"));
    assert_eq!(*posts_b.lock().unwrap(), 1);

    // 4. Repeat same ID deduplicates without a second native POST; conflicting payload fails closed
    let dup = cli(
        &[
            "send",
            "--state",
            fa,
            "--to",
            "host-b",
            "--from",
            "host-a",
            "--id",
            "shared-msg-1",
            "--root",
            "topic-shared",
            "--text",
            "What is the shared value?",
        ],
        &client_env,
        true,
    );
    assert_eq!(dup["repeated"], true);
    assert_eq!(*posts_b.lock().unwrap(), 1);
    cli(
        &[
            "send",
            "--state",
            fa,
            "--to",
            "host-b",
            "--from",
            "host-a",
            "--id",
            "shared-msg-1",
            "--root",
            "topic-shared",
            "--text",
            "Different text",
        ],
        &client_env,
        false,
    );

    // 5. B receives and sends a correlated contextual reply back through the same shared directory
    let received_b = cli(
        &["receive", "--state", fa, "--to", "host-b"],
        &client_env,
        true,
    );
    let rows_b = received_b.as_array().unwrap();
    assert_eq!(rows_b.len(), 1);
    assert_eq!(rows_b[0]["messageId"], "shared-msg-1");
    assert_eq!(rows_b[0]["body"], "What is the shared value?");

    let rep = cli(
        &[
            "reply",
            "--state",
            fa,
            "--from",
            "host-b",
            "--parent",
            "shared-msg-1",
            "--id",
            "shared-rep-1",
            "--text",
            "Contextual value: 42",
        ],
        &client_env,
        true,
    );
    assert_eq!(rep["state"], "accepted");
    assert_eq!(rep["inReplyTo"], "shared-msg-1");
    assert_eq!(rep["correlationId"], "topic-shared");

    // 6. Fresh A receives B's correlated reply and can reconcile original send
    let received_a = cli(
        &["receive", "--state", fa, "--to", "host-a"],
        &client_env,
        true,
    );
    let rows_a = received_a.as_array().unwrap();
    assert_eq!(rows_a.len(), 1);
    assert_eq!(rows_a[0]["messageId"], "shared-rep-1");
    assert_eq!(rows_a[0]["inReplyTo"], "shared-msg-1");
    assert_eq!(rows_a[0]["body"], "Contextual value: 42");

    let rec = cli(
        &["reconcile", "--state", fa, "--id", "shared-msg-1"],
        &client_env,
        true,
    );
    assert_eq!(rec["state"], "accepted");
    assert!(!rec.to_string().contains("OWNING_SIDE_ONLY_PW"));
    assert!(!fresh_a_state.join("participants.json").exists());
}

#[test]
fn dot_http_bridge_can_also_mount_the_shared_directory_on_the_same_loopback_port() {
    let tmp = Temp::new();
    let cfg = tmp.0.join("bridge.json");
    let state = tmp.0.join("bridge-state");
    let dir_state = tmp.0.join("shared-dir");
    fs::write(
        &cfg,
        json!({
            "schemaVersion": 1,
            "allowlist": [],
            "events": {"stateDirectory": state, "enabled": true, "callbackMode": "disabled"},
            "policy": {"maxTextChars": 4000, "maxHops": 2},
            "messaging": {"enabled": false, "recipient": "dot-main"}
        })
        .to_string(),
    )
    .unwrap();
    // Announce one local mailbox peer in shared-dir
    let box_dir = tmp.0.join("peer-box");
    let addr = tmp.0.join("peer.json");
    fs::write(
        &addr,
        json!({"tool": "mailbox", "session": "peer-1", "route": {"path": box_dir}}).to_string(),
    )
    .unwrap();
    cli(
        &[
            "announce",
            "--state",
            dir_state.to_str().unwrap(),
            "--to",
            "peer-1",
            "--address",
            addr.to_str().unwrap(),
        ],
        &[],
        true,
    );

    let tok = "bridge-tok-".to_owned() + &oc_toolkit::relay::random_id().unwrap();
    let mut server = Proc(
        Command::new(env!("CARGO_BIN_EXE_oc-toolkit"))
            .args([
                "dot-http",
                "--profile",
                cfg.to_str().unwrap(),
                "--port",
                "0",
                "--state",
                dir_state.to_str().unwrap(),
            ])
            .env("DOTBRIDGE_LOCAL_TOKEN", &tok)
            .stdout(Stdio::piped())
            .stderr(Stdio::piped())
            .spawn()
            .unwrap(),
    );
    let mut line = String::new();
    BufReader::new(server.0.stdout.take().unwrap())
        .read_line(&mut line)
        .unwrap();
    let listen: Value = serde_json::from_str(&line).unwrap();
    let dir_url = listen["directory"].as_str().unwrap();

    let fresh_dir = tmp.0.join("fresh-client");
    fs::create_dir_all(&fresh_dir).unwrap();
    let found = cli(
        &[
            "resolve",
            "--state",
            fresh_dir.to_str().unwrap(),
            "--directory-url",
            dir_url,
            "--to",
            "peer-1",
        ],
        &[("OC_TOOLKIT_DIRECTORY_TOKEN", &tok)],
        true,
    );
    assert_eq!(found["label"], "peer-1");
    assert_eq!(found["adapter"], "rust-mailbox");
    assert!(!found.to_string().contains("peer-box"));
}
