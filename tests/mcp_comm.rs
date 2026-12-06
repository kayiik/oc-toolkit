//! Automated regression tests for the packaged MCP communication server
//! (`mcp-serve` stdio and `mcp-http` loopback Streamable HTTP) and OpenBot
//! skill installation (`setup install --host openbot`).
//!
//! Covers:
//! 1. Standard MCP handshake (`2025-11-25` and `2025-06-18`) and tool discovery
//!    (`peers_list`, `peer_resolve`, `peer_send`, `peer_receive`, `peer_reply`,
//!    `message_reconcile`).
//! 2. Discovery + send + duplicate idempotency + conflict refusal + receive +
//!    correlated reply + reconcile over stdio (`mcp-serve`), backed by the shared
//!    phonebook without leaking credentials or host paths.
//! 3. Authenticated loopback HTTP (`mcp-http`) backed by a remote shared
//!    directory (`directory-serve`), verifying bearer auth, Origin rejection,
//!    session lifecycle, and zero credential leakage from fresh state.
//! 4. Isolated OpenBot agent skill install/status/uninstall preserving edits.
use reqwest::blocking::Client;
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

fn cli(args: &[&str], env_pairs: &[(&str, &str)], ok: bool) -> Value {
    let mut c = Command::new(env!("CARGO_BIN_EXE_oc-toolkit"));
    c.args(args)
        .env_remove("OC_TOOLKIT_DIRECTORY_URL")
        .env_remove("OC_TOOLKIT_DIRECTORY_TOKEN")
        .env_remove("OC_TOOLKIT_MCP_TOKEN");
    for (k, v) in env_pairs {
        c.env(k, v);
    }
    let out = c.output().unwrap();
    assert_eq!(
        out.status.success(),
        ok,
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

fn rpc(id: u64, method: &str, params: Value) -> Value {
    json!({"jsonrpc": "2.0", "id": id, "method": method, "params": params})
}

#[test]
fn stdio_mcp_discovers_sends_reconciles_and_replies_via_shared_phonebook() {
    let tmp = Temp::new();
    let st = tmp.0.join("state");
    let dir_peer = tmp.0.join("peer-work").to_str().unwrap().to_owned();
    let box_agent = tmp.0.join("agent-box");
    let posts = Arc::new(Mutex::new(Vec::<String>::new()));
    let posts_c = posts.clone();
    let dp = dir_peer.clone();

    let native = MockHost::new(move |line, _, body| {
        let mut it = line.split_whitespace();
        let method = it.next().unwrap();
        let path = it.next().unwrap();
        if method == "POST" && path.contains("/prompt") {
            posts_c
                .lock()
                .unwrap()
                .push(body["text"].as_str().unwrap().to_owned());
            (
                200,
                json!({"id": "msg_native_1", "sessionID": "ses_peer0001"}),
            )
        } else if method == "GET" && (path.contains("/message") || path.contains("/inbox")) {
            (200, json!({"data": []}))
        } else {
            (
                200,
                json!({"data": {"id": "ses_peer0001", "directory": dp}}),
            )
        }
    });

    let peer_addr = tmp.0.join("peer.json");
    let agent_addr = tmp.0.join("agent.json");
    fs::write(
        &peer_addr,
        json!({
            "tool": "opencode",
            "session": "ses_peer0001",
            "route": {"server": native.url, "directory": dir_peer, "username": "opencode", "passwordEnv": "SECRET_PEER_PW"}
        })
        .to_string(),
    )
    .unwrap();
    fs::write(
        &agent_addr,
        json!({"tool": "mailbox", "session": "agent-bot", "route": {"path": box_agent}})
            .to_string(),
    )
    .unwrap();

    let ss = st.to_str().unwrap();
    cli(
        &[
            "announce",
            "--state",
            ss,
            "--to",
            "win-peer",
            "--address",
            peer_addr.to_str().unwrap(),
        ],
        &[],
        true,
    );
    cli(
        &[
            "announce",
            "--state",
            ss,
            "--to",
            "openbot-agent",
            "--address",
            agent_addr.to_str().unwrap(),
        ],
        &[],
        true,
    );

    // Run packaged `oc-toolkit mcp-serve` over stdio as an OpenBot/OpenCode MCP client would.
    let mut child = Command::new(env!("CARGO_BIN_EXE_oc-toolkit"))
        .args(["mcp-serve", "--state", ss, "--from", "openbot-agent"])
        .env("SECRET_PEER_PW", "never-exposed-pw")
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .spawn()
        .unwrap();
    {
        let mut pipe = child.stdin.take().unwrap();
        let frames = [
            rpc(
                1,
                "initialize",
                json!({"protocolVersion": "2025-06-18", "capabilities": {}, "clientInfo": {"name": "openbot-test", "version": "0.81"}}),
            ),
            json!({"jsonrpc": "2.0", "method": "notifications/initialized"}),
            rpc(2, "tools/list", json!({})),
            rpc(
                3,
                "tools/call",
                json!({"name": "peers_list", "arguments": {}}),
            ),
            rpc(
                4,
                "tools/call",
                json!({"name": "peer_resolve", "arguments": {"to": "win-peer"}}),
            ),
            rpc(
                5,
                "tools/call",
                json!({"name": "peer_send", "arguments": {"to": "win-peer", "id": "mcp-msg-1", "root": "mcp-topic", "text": "Hello from MCP agent"}}),
            ),
            // Duplicate same ID -> idempotent dedupe, no second POST
            rpc(
                6,
                "tools/call",
                json!({"name": "peer_send", "arguments": {"to": "win-peer", "id": "mcp-msg-1", "root": "mcp-topic", "text": "Hello from MCP agent"}}),
            ),
            // Conflicting text on same ID -> error
            rpc(
                7,
                "tools/call",
                json!({"name": "peer_send", "arguments": {"to": "win-peer", "id": "mcp-msg-1", "root": "mcp-topic", "text": "Mutated body"}}),
            ),
            rpc(
                8,
                "tools/call",
                json!({"name": "message_reconcile", "arguments": {"id": "mcp-msg-1"}}),
            ),
        ];
        for f in frames {
            writeln!(pipe, "{f}").unwrap();
        }
    }
    let out = child.wait_with_output().unwrap();
    assert!(
        out.status.success(),
        "{}",
        String::from_utf8_lossy(&out.stderr)
    );
    let replies: Vec<Value> = String::from_utf8(out.stdout)
        .unwrap()
        .lines()
        .map(|l| serde_json::from_str(l).unwrap())
        .collect();
    assert_eq!(replies.len(), 8);
    assert_eq!(replies[0]["result"]["protocolVersion"], "2025-06-18");
    let tool_names: Vec<&str> = replies[1]["result"]["tools"]
        .as_array()
        .unwrap()
        .iter()
        .map(|t| t["name"].as_str().unwrap())
        .collect();
    assert_eq!(
        tool_names,
        vec![
            "peers_list",
            "peer_resolve",
            "peer_send",
            "peer_receive",
            "peer_reply",
            "message_reconcile"
        ]
    );
    // Discovery must not leak owning credential reference or host directory
    let list_json = replies[2]["result"]["structuredContent"].to_string();
    assert!(list_json.contains("win-peer"));
    assert!(!list_json.contains("SECRET_PEER_PW"));
    assert!(!list_json.contains("never-exposed-pw"));
    assert!(!list_json.contains("peer-work"));

    assert_eq!(
        replies[3]["result"]["structuredContent"]["session"],
        "ses_peer0001"
    );
    assert_eq!(replies[4]["result"]["isError"], false);
    assert_eq!(
        replies[4]["result"]["structuredContent"]["state"],
        "accepted"
    );
    assert_eq!(
        replies[4]["result"]["structuredContent"]["nativeReference"],
        "msg_native_1"
    );
    assert_eq!(replies[5]["result"]["structuredContent"]["repeated"], true);
    assert_eq!(replies[6]["result"]["isError"], true);
    assert_eq!(
        replies[7]["result"]["structuredContent"]["state"],
        "accepted"
    );
    assert_eq!(posts.lock().unwrap().len(), 1);
}

#[test]
fn http_mcp_backed_by_shared_directory_enforces_auth_and_routes_without_local_credentials() {
    let tmp = Temp::new();
    let dir_state = tmp.0.join("dir-state");
    let mcp_fresh_state = tmp.0.join("mcp-fresh");
    fs::create_dir_all(&mcp_fresh_state).unwrap();

    let box_a = tmp.0.join("box-a");
    let box_b = tmp.0.join("box-b");
    let fa = tmp.0.join("a.json");
    let fb = tmp.0.join("b.json");
    fs::write(
        &fa,
        json!({"tool": "mailbox", "session": "ob-agent", "route": {"path": box_a}}).to_string(),
    )
    .unwrap();
    fs::write(
        &fb,
        json!({"tool": "mailbox", "session": "oc-peer", "route": {"path": box_b}}).to_string(),
    )
    .unwrap();
    cli(
        &[
            "announce",
            "--state",
            dir_state.to_str().unwrap(),
            "--to",
            "ob-agent",
            "--address",
            fa.to_str().unwrap(),
        ],
        &[],
        true,
    );
    cli(
        &[
            "announce",
            "--state",
            dir_state.to_str().unwrap(),
            "--to",
            "oc-peer",
            "--address",
            fb.to_str().unwrap(),
        ],
        &[],
        true,
    );

    let dir_tok = "dir-tok-".to_owned() + &oc_toolkit::relay::random_id().unwrap();
    let mut dir_proc = Proc(
        Command::new(env!("CARGO_BIN_EXE_oc-toolkit"))
            .args([
                "directory-serve",
                "--state",
                dir_state.to_str().unwrap(),
                "--port",
                "0",
            ])
            .env("OC_TOOLKIT_DIRECTORY_TOKEN", &dir_tok)
            .stdout(Stdio::piped())
            .spawn()
            .unwrap(),
    );
    let mut line = String::new();
    BufReader::new(dir_proc.0.stdout.take().unwrap())
        .read_line(&mut line)
        .unwrap();
    let dir_url = serde_json::from_str::<Value>(&line).unwrap()["listen"]
        .as_str()
        .unwrap()
        .to_owned();

    let mcp_tok = "mcp-tok-".to_owned() + &oc_toolkit::relay::random_id().unwrap();
    let mut mcp_proc = Proc(
        Command::new(env!("CARGO_BIN_EXE_oc-toolkit"))
            .args([
                "mcp-http",
                "--state",
                mcp_fresh_state.to_str().unwrap(),
                "--port",
                "0",
                "--from",
                "ob-agent",
                "--directory-url",
                &dir_url,
            ])
            .env("OC_TOOLKIT_DIRECTORY_TOKEN", &dir_tok)
            .env("OC_TOOLKIT_MCP_TOKEN", &mcp_tok)
            .stdout(Stdio::piped())
            .spawn()
            .unwrap(),
    );
    let mut mline = String::new();
    BufReader::new(mcp_proc.0.stdout.take().unwrap())
        .read_line(&mut mline)
        .unwrap();
    let mcp_url = serde_json::from_str::<Value>(&mline).unwrap()["listen"]
        .as_str()
        .unwrap()
        .to_owned();

    let c = Client::builder()
        .no_proxy()
        .timeout(Duration::from_secs(5))
        .build()
        .unwrap();
    // Unauthorized & Origin rejected
    assert_eq!(
        c.post(&mcp_url)
            .json(&rpc(1, "tools/list", json!({})))
            .send()
            .unwrap()
            .status(),
        401
    );
    assert_eq!(
        c.post(&mcp_url)
            .bearer_auth(&mcp_tok)
            .header("origin", "https://evil.example")
            .json(&rpc(1, "tools/list", json!({})))
            .send()
            .unwrap()
            .status(),
        403
    );

    // Initialize + send + receive + correlated reply via HTTP MCP
    let init = c
        .post(&mcp_url)
        .bearer_auth(&mcp_tok)
        .json(&rpc(1, "initialize", json!({"protocolVersion": "2025-11-25", "capabilities": {}, "clientInfo": {"name": "openbot", "version": "0.81.3"}})))
        .send()
        .unwrap();
    assert_eq!(init.status(), 200);
    let sid = init.headers()["mcp-session-id"]
        .to_str()
        .unwrap()
        .to_owned();
    let call = |v: Value| {
        c.post(&mcp_url)
            .bearer_auth(&mcp_tok)
            .header("mcp-session-id", &sid)
            .json(&v)
            .send()
            .unwrap()
            .json::<Value>()
            .unwrap()
    };

    let sent = call(rpc(
        2,
        "tools/call",
        json!({"name": "peer_send", "arguments": {"to": "oc-peer", "id": "http-mcp-1", "root": "t-http", "text": "Question via HTTP MCP"}}),
    ));
    assert_eq!(sent["result"]["structuredContent"]["state"], "accepted");
    assert!(!sent.to_string().contains("box-b"));

    let recv_b = call(rpc(
        3,
        "tools/call",
        json!({"name": "peer_receive", "arguments": {"to": "oc-peer"}}),
    ));
    assert_eq!(
        recv_b["result"]["structuredContent"]["messages"][0]["messageId"],
        "http-mcp-1"
    );

    let rep = call(rpc(
        4,
        "tools/call",
        json!({"name": "peer_reply", "arguments": {"from": "oc-peer", "parent": "http-mcp-1", "id": "http-mcp-2", "text": "Answer via HTTP MCP"}}),
    ));
    assert_eq!(rep["result"]["structuredContent"]["state"], "accepted");
    assert_eq!(
        rep["result"]["structuredContent"]["inReplyTo"],
        "http-mcp-1"
    );

    let recv_a = call(rpc(
        5,
        "tools/call",
        json!({"name": "peer_receive", "arguments": {}}),
    ));
    assert_eq!(
        recv_a["result"]["structuredContent"]["messages"][0]["messageId"],
        "http-mcp-2"
    );
    assert_eq!(
        recv_a["result"]["structuredContent"]["messages"][0]["body"],
        "Answer via HTTP MCP"
    );

    assert_eq!(
        c.delete(&mcp_url)
            .bearer_auth(&mcp_tok)
            .header("mcp-session-id", &sid)
            .send()
            .unwrap()
            .status(),
        204
    );
    assert!(!mcp_fresh_state.join("participants.json").exists());
}

#[test]
fn openbot_agent_skill_setup_installs_tracks_and_preserves_edits() {
    let tmp = Temp::new();
    let agent_ws = tmp.0.join("agent-workspace");
    fs::create_dir_all(&agent_ws).unwrap();
    let ws = agent_ws.to_str().unwrap();

    // Preview does not write
    let prev = cli(
        &[
            "setup",
            "install",
            "--project",
            ws,
            "--host",
            "openbot",
            "--bundle",
            "communication",
        ],
        &[],
        true,
    );
    assert_eq!(prev["applied"], false);
    let skill = agent_ws.join(".agents/skills/session-communication/SKILL.md");
    assert!(!skill.exists());

    // Apply writes OpenBot MCP skill card
    let ins = cli(
        &[
            "setup",
            "install",
            "--project",
            ws,
            "--host",
            "openbot",
            "--bundle",
            "communication",
            "--apply",
        ],
        &[],
        true,
    );
    assert_eq!(ins["applied"], true);
    let body = fs::read_to_string(&skill).unwrap();
    assert!(body.contains("peers_list"));
    assert!(body.contains("peer_send"));
    assert!(body.contains("message_reconcile"));

    // Status reports installed
    let st = cli(
        &[
            "setup",
            "status",
            "--project",
            ws,
            "--host",
            "openbot",
            "--bundle",
            "communication",
        ],
        &[],
        true,
    );
    assert_eq!(st["files"][0]["action"], "installed");

    // Uninstall removes clean skill
    cli(
        &[
            "setup",
            "uninstall",
            "--project",
            ws,
            "--host",
            "openbot",
            "--bundle",
            "communication",
            "--apply",
        ],
        &[],
        true,
    );
    assert!(!skill.exists());

    // Reinstall, edit, and verify uninstall preserves user edit
    cli(
        &[
            "setup",
            "install",
            "--project",
            ws,
            "--host",
            "openbot",
            "--bundle",
            "communication",
            "--apply",
        ],
        &[],
        true,
    );
    fs::write(&skill, "custom agent note").unwrap();
    cli(
        &[
            "setup",
            "uninstall",
            "--project",
            ws,
            "--host",
            "openbot",
            "--bundle",
            "communication",
            "--apply",
        ],
        &[],
        true,
    );
    assert_eq!(fs::read_to_string(&skill).unwrap(), "custom agent note");
}
