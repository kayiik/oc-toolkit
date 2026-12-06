//! Black-box tests: the only toolkit process launched is the Rust binary.
use serde_json::{Value, json};
use std::{
    collections::HashMap,
    fs,
    io::{Read, Write},
    net::{TcpListener, TcpStream},
    path::{Path, PathBuf},
    process::Command,
    sync::{
        Arc, Mutex,
        atomic::{AtomicBool, Ordering},
    },
    thread,
    time::Duration,
};
struct Home(PathBuf);
impl Home {
    fn new() -> Self {
        let p = std::env::temp_dir().join(oc_toolkit::relay::random_id().unwrap());
        fs::create_dir(&p).unwrap();
        Self(p)
    }
}
impl Drop for Home {
    fn drop(&mut self) {
        let _ = fs::remove_dir_all(&self.0);
    }
}
fn call(state: &Path, args: &[&str], ok: bool) -> Value {
    let out = Command::new(env!("CARGO_BIN_EXE_oc-toolkit"))
        .args(args)
        .args(["--state", state.to_str().unwrap()])
        .env("OC_TOOLKIT_LEGACY_RELAY", state.join("must-not-run.ps1"))
        .env("OC_FIXTURE_TOKEN", "fixture-only")
        .env("OC_FIXTURE_PASSWORD", "fixture-only")
        .output()
        .unwrap();
    assert_eq!(
        out.status.success(),
        ok,
        "{args:?}: {} {}",
        String::from_utf8_lossy(&out.stderr),
        String::from_utf8_lossy(&out.stdout)
    );
    if out.stdout.is_empty() {
        Value::Null
    } else {
        serde_json::from_slice(&out.stdout).unwrap()
    }
}
fn announce(root: &Path, state: &Path, name: &str, a: Value) -> Value {
    let f = root.join(format!("{name}.json"));
    fs::write(&f, a.to_string()).unwrap();
    call(
        state,
        &["announce", "--to", name, "--address", f.to_str().unwrap()],
        true,
    )
}
type Handler = dyn Fn(&str, &HashMap<String, String>, Value) -> (u16, Value) + Send + Sync;
struct Host {
    url: String,
    stop: Arc<AtomicBool>,
    thread: Option<thread::JoinHandle<()>>,
}
impl Host {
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
                answer(sock.unwrap(), &f)
            }
        });
        Self {
            url,
            stop,
            thread: Some(th),
        }
    }
}
impl Drop for Host {
    fn drop(&mut self) {
        self.stop.store(true, Ordering::SeqCst);
        let _ = TcpStream::connect(self.url.trim_start_matches("http://"));
        self.thread.take().unwrap().join().unwrap();
    }
}
fn answer(mut s: TcpStream, f: &Handler) {
    s.set_read_timeout(Some(Duration::from_secs(3))).unwrap();
    let mut buf = Vec::new();
    let mut b = [0; 1];
    while !buf.ends_with(b"\r\n\r\n") {
        if s.read_exact(&mut b).is_err() {
            return;
        }
        buf.push(b[0]);
        assert!(buf.len() < 16384);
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
        .and_then(|s| s.parse().ok())
        .unwrap_or(0);
    assert!(n < 1 << 20);
    let mut b = vec![0; n];
    s.read_exact(&mut b).unwrap();
    let input = if n == 0 {
        Value::Null
    } else {
        serde_json::from_slice(&b).unwrap()
    };
    let (code, v) = f(first, &headers, input);
    let o = v.to_string();
    write!(s,"HTTP/1.1 {code} Result\r\nConnection: close\r\nContent-Type: application/json\r\nContent-Length: {}\r\n\r\n{o}",o.len()).unwrap();
}
#[test]
fn mailbox_webhook_fanout_and_return_with_independent_results() {
    let h = Home::new();
    let state = h.0.join("a");
    let receiver = h.0.join("b");
    let calls = Arc::new(Mutex::new(Vec::new()));
    let c = calls.clone();
    let webhook = Host::new(move |line, headers, v| {
        assert_eq!(line, "POST /notify HTTP/1.1");
        assert_eq!(headers["authorization"], "Bearer fixture-only");
        c.lock().unwrap().push(v);
        (202, json!({}))
    });
    for name in ["alice", "bob"] {
        let a = json!({"tool":"mailbox","session":name,"route":{"path":h.0.join(name)}});
        for st in [&state, &receiver] {
            announce(&h.0, st, name, a.clone());
        }
    }
    announce(
        &h.0,
        &state,
        "hook",
        json!({"tool":"webhook","session":"notify","route":{"url":format!("{}/notify",webhook.url),"tokenEnv":"OC_FIXTURE_TOKEN"}}),
    );
    let args = [
        "send", "--to", "missing", "--to", "bob", "--to", "hook", "--from", "alice", "--id",
        "fan1", "--text", "Hello",
    ];
    let one = call(&state, &args, false);
    let two = call(&state, &args, false);
    assert_eq!(one["results"][0]["outcome"]["state"], "refused");
    assert_eq!(two["results"][2]["outcome"]["repeated"], true);
    assert_eq!(calls.lock().unwrap().len(), 1);
    let rows = call(&receiver, &["receive", "--to", "bob"], true);
    assert_eq!(rows.as_array().unwrap().len(), 1);
    let rec = &rows[0];
    assert_eq!(rec["body"], "Hello");
    call(
        &receiver,
        &[
            "reply",
            "--from",
            "bob",
            "--receipt",
            rec["receipt"].as_str().unwrap(),
            "--id",
            "answer",
            "--text",
            "Received",
        ],
        true,
    );
    let ans = call(&state, &["receive", "--to", "alice"], true);
    assert_eq!(ans[0]["inReplyTo"], rec["messageId"]);
    assert_eq!(ans[0]["correlationId"], "fan1");
}
fn bot(id: &'static str) -> (Host, Arc<Mutex<Vec<Value>>>) {
    let store = Arc::new(Mutex::new(Vec::new()));
    let s = store.clone();
    let h = Host::new(move |line, headers, v| {
        assert_eq!(headers["authorization"], "Bearer fixture-only");
        assert_eq!(headers["openbot-protocol-version"], "9");
        let res = match line.split_whitespace().nth(1).unwrap() {
            "/v1/identity" => json!({"serverId":id}),
            "/v1/agent-tasks/list" => {
                json!({"agentId":format!("agent-{id}"),"tasks":[{"id":"same-task","agentId":format!("agent-{id}"),"threadId":"same-thread"}]})
            }
            "/v1/agent-tasks/read" => {
                json!({"agentId":format!("agent-{id}"),"threadId":"same-thread","messages":s.lock().unwrap().clone()})
            }
            "/v1/agent-tasks/send" => {
                assert_eq!(v["agentId"], format!("agent-{id}"));
                assert_eq!(v["taskId"], "same-task");
                let mut rows = s.lock().unwrap();
                let native = format!("{id}-{}", rows.len());
                rows.push(json!({"id":native,"author":"user","text":v["text"]}));
                return (
                    202,
                    json!({"messageId":native,"deliveries":[{"id":format!("d-{native}"),"recipientAgentId":v["agentId"]}]}),
                );
            }
            _ => return (404, Value::Null),
        };
        (200, res)
    });
    (h, store)
}
#[test]
fn two_distinct_openbot_services_share_names_not_native_identity() {
    let h = Home::new();
    let (a, aa) = bot("one");
    let (b, bb) = bot("two");
    let x = h.0.join("x");
    let y = h.0.join("y");
    for (id, s) in [("one", &a), ("two", &b)] {
        let v = json!({"tool":"openbot","session":"same-task","route":{"kind":"thread","transport":"team-http","server":s.url,"serverId":id,"agentId":format!("agent-{id}"),"threadId":"same-thread","tokenEnv":"OC_FIXTURE_TOKEN"}});
        for st in [&x, &y] {
            announce(&h.0, st, id, v.clone());
        }
    }
    let q = [
        "send", "--to", "two", "--from", "one", "--id", "question", "--root", "topic", "--text",
        "Ready?",
    ];
    assert_eq!(call(&x, &q, true)["nativeReference"]["messageId"], "two-0");
    call(&x, &q, true);
    let rows = call(&y, &["receive", "--to", "two"], true);
    let rr = call(
        &y,
        &[
            "reply",
            "--from",
            "two",
            "--receipt",
            rows[0]["receipt"].as_str().unwrap(),
            "--text",
            "Yes",
            "--id",
            "return",
        ],
        true,
    );
    assert_eq!(rr["nativeReference"]["messageId"], "one-0");
    let seen = call(&x, &["receive", "--to", "one"], true);
    assert_eq!(seen[0]["inReplyTo"], "question");
    assert_eq!(seen[0]["correlationId"], "topic");
    assert_eq!(aa.lock().unwrap().len(), 1);
    assert_eq!(bb.lock().unwrap().len(), 1);
}
#[test]
fn rust_project_control_and_task_review_use_the_same_native_write() {
    let h = Home::new();
    let state = h.0.join("state");
    let project = h.0.join("project");
    let proj = project.to_str().unwrap();
    let posts = Arc::new(Mutex::new(vec![]));
    let log = posts.clone();
    let directory = proj.to_owned();
    let host = Host::new(move |line, _, v| {
        let path = line.split_whitespace().nth(1).unwrap();
        let session = path.split('/').nth(3).unwrap();
        match line.split_whitespace().next().unwrap() {
            "GET" => (
                200,
                json!({"data":{"id":session,"directory":directory,"state":"idle"}}),
            ),
            _ => {
                log.lock().unwrap().push((session.to_owned(), v));
                (200, json!({"id":"input-1","sessionID":session}))
            }
        }
    });
    for (role, id) in [("planner", "ses_A"), ("worker", "ses_B")] {
        announce(
            &h.0,
            &state,
            role,
            json!({"tool":"opencode","session":id,"route":{"server":host.url,"directory":proj,"passwordEnv":"OC_FIXTURE_PASSWORD"}}),
        );
    }
    let invoke = |op: &str, args: &[&str], ok| {
        let mut a = vec!["coord", op, "--project", proj];
        a.extend_from_slice(args);
        call(&state, &a, ok)
    };
    invoke("init", &["--to", "planner"], true);
    invoke(
        "adopt",
        &["--lane", "worker", "--role", "reviewer", "--to", "worker"],
        true,
    );
    invoke(
        "lane-pause",
        &["--lane", "worker", "--note", "owner checking"],
        true,
    );
    invoke(
        "send",
        &["--lane", "worker", "--text", "must not post"],
        false,
    );
    invoke(
        "lane-resume",
        &[
            "--lane",
            "worker",
            "--target-revision",
            "1",
            "--note",
            "returned",
        ],
        true,
    );
    let ev = h.0.join("brief.md");
    fs::write(&ev, "review this one item").unwrap();
    let ev = ev.to_str().unwrap();
    let aa = [
        "--lane",
        "worker",
        "--role",
        "reviewer",
        "--task",
        "t1",
        "--ownership",
        "item",
        "--outcome",
        "review",
        "--acceptance",
        "written report",
        "--text",
        "Review item",
        "--evidence",
        ev,
        "--target-revision",
        "2",
    ];
    invoke("assign", &aa, true);
    invoke("assign", &aa, false);
    let expiry = chrono::DateTime::<chrono::Utc>::from(
        std::time::SystemTime::now() + Duration::from_secs(7200),
    )
    .to_rfc3339();
    invoke(
        "supervise-arm",
        &["--task", "t1", "--until", &expiry, "--max", "1"],
        true,
    );
    let launch = invoke("supervise-start", &["--task", "t1"], true);
    assert!(launch["launcherPid"].is_u64());
    invoke("supervise-start", &["--task", "t1"], false);
    let until = std::time::Instant::now() + Duration::from_secs(5);
    loop {
        if invoke("supervise-status", &["--task", "t1"], true)["runnerLockHeld"] == true {
            break;
        }
        assert!(std::time::Instant::now() < until);
        std::thread::yield_now()
    }
    invoke(
        "task-ack",
        &[
            "--task",
            "t1",
            "--from",
            "worker",
            "--text",
            "Reviewing",
            "--source-revision",
            "2",
        ],
        true,
    );
    let report = [
        "--task",
        "t1",
        "--from",
        "worker",
        "--status",
        "done",
        "--evidence",
        ev,
        "--text",
        "Reviewed",
        "--source-revision",
        "2",
    ];
    invoke("report", &report, true);
    invoke("report", &report, false);
    for op in ["report-reconcile", "report-retry"] {
        assert_eq!(
            invoke(
                op,
                &["--task", "t1", "--from", "worker", "--source-revision", "2"],
                true
            )["report"]["dispatchState"],
            "accepted"
        );
    }
    assert_eq!(
        invoke(
            "task-accept",
            &["--task", "t1", "--note", "verified", "--evidence", ev],
            true
        )["status"],
        "accepted"
    );
    let p = posts.lock().unwrap();
    assert_eq!(
        invoke("supervise-once", &["--task", "t1"], true)["state"],
        "stopped"
    );
    assert_eq!(p.len(), 2);
    assert_eq!(p[0].0, "ses_B");
    assert_eq!(p[1].0, "ses_A");
    drop(p);
    let until = std::time::Instant::now() + Duration::from_secs(5);
    while invoke("supervise-status", &["--task", "t1"], true)["runnerLockHeld"] != false {
        assert!(std::time::Instant::now() < until);
        std::thread::yield_now()
    }
    let closed = invoke(
        "lane-close",
        &[
            "--lane",
            "worker",
            "--target-revision",
            "2",
            "--note",
            "review finished",
            "--evidence",
            ev,
        ],
        true,
    );
    assert_eq!(closed["closed"], true);
    invoke(
        "send",
        &[
            "--lane",
            "worker",
            "--text",
            "late",
            "--target-revision",
            "3",
        ],
        false,
    );
}

#[test]
fn rust_source_queues_once_never_claims_callback_and_enforces_native_origin() {
    let h = Home::new();
    let d = h.0.to_str().unwrap().to_owned();
    let cwd = d.clone();
    let host = Host::new(move |line, _, _| {
        let sid = line
            .split_whitespace()
            .nth(1)
            .unwrap()
            .split('/')
            .next_back()
            .unwrap();
        (200, json!({"id":sid,"directory":cwd}))
    });
    let s = h.0.join("dot-state");
    fs::create_dir(&s).unwrap();
    let cfg = h.0.join("profile.json");
    fs::write(&cfg,json!({"schemaVersion":1,"events":{"stateDirectory":s,"summaryMaxChars":200},"opencode":{"url":host.url,"username":"oc","passwordEnv":"OC_FIXTURE_PASSWORD"},"policy":{"maxTextChars":2000},"messaging":{"enabled":true,"sourcePolicy":"pinned","recipient":"dot-main","requireRecipientSubscription":true,"sources":[{"sessionId":"ses_aaaaaaaa","directory":d},{"sessionId":"ses_bbbbbbbb","directory":d}]},"allowlist":[]}).to_string()).unwrap();
    fs::write(s.join("subscriptions.json"),json!({"subscriptions":[{"id":"sub_abc","active":true,"name":"message.to_dot","principal":"fixture","url":"https://example.invalid/fixture","arguments":{"recipient":"dot-main"}}]}).to_string()).unwrap();
    let invoke = |sid: &str, tool: &str, args: Value| -> Value {
        let mut child = Command::new(env!("CARGO_BIN_EXE_oc-toolkit"))
            .arg("dot-source")
            .arg("--profile")
            .arg(&cfg)
            .env("COORD_MESSAGING_CALLER_SESSION_ID", sid)
            .env("COORD_MESSAGING_CALLER_DIRECTORY", &d)
            .env("OC_FIXTURE_PASSWORD", "fixture-only")
            .stdin(std::process::Stdio::piped())
            .stdout(std::process::Stdio::piped())
            .spawn()
            .unwrap();
        let mut pipe = child.stdin.take().unwrap();
        for x in [
            json!({"jsonrpc":"2.0","id":1,"method":"initialize","params":{}}),
            json!({"jsonrpc":"2.0","method":"notifications/initialized"}),
            json!({"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":tool,"arguments":args}}),
        ] {
            writeln!(pipe, "{x}").unwrap()
        }
        drop(pipe);
        let out = child.wait_with_output().unwrap();
        assert!(out.status.success());
        let v: Value = serde_json::from_str(
            String::from_utf8(out.stdout)
                .unwrap()
                .lines()
                .last()
                .unwrap(),
        )
        .unwrap();
        v["result"].clone()
    };
    let msg =
        json!({"recipient":"dot-main","idempotencyKey":"rust-fixture-001","text":"Fixture only."});
    let a = invoke("ses_aaaaaaaa", "send_message_to_dot", msg.clone());
    assert_eq!(a["structuredContent"]["queued"], true);
    assert_eq!(a["structuredContent"]["delivered"], false);
    let mid = &a["structuredContent"]["messageId"];
    let b = invoke("ses_aaaaaaaa", "send_message_to_dot", msg);
    assert_eq!(b["structuredContent"]["deduplicated"], true);
    assert_eq!(fs::read_dir(s.join("outbox")).unwrap().count(), 1);
    assert_eq!(
        invoke(
            "ses_bbbbbbbb",
            "get_message_status",
            json!({"messageId":mid})
        )["isError"],
        true
    );
    assert_eq!(
        invoke(
            "ses_bbbbbbbb",
            "send_message_to_dot",
            json!({"sessionId":"ses_aaaaaaaa","recipient":"dot-main","idempotencyKey":"fixture-222","text":"not authorized"})
        )["isError"],
        true
    );
    let slot = s.join("outbox").join(format!(
        "{}__sub_abc.json",
        a["structuredContent"]["eventId"].as_str().unwrap()
    ));
    let mut receipt: Value = serde_json::from_slice(&fs::read(&slot).unwrap()).unwrap();
    receipt["state"] = "delivered".into();
    fs::write(slot, receipt.to_string()).unwrap();
    assert_eq!(
        invoke(
            "ses_aaaaaaaa",
            "read_reply",
            json!({"messageId":mid,"waitMs":0})
        )["structuredContent"]["delivered"],
        true
    );
}

#[test]
fn project_setup_previews_tracks_bundle_ownership_and_preserves_edits() {
    let h = Home::new();
    let state = h.0.join("state");
    let proj = h.0.to_str().unwrap();
    let run = |op: &str, bundle: &str, apply: bool| {
        let mut args = vec![
            "setup",
            op,
            "--project",
            proj,
            "--host",
            "codex",
            "--bundle",
            bundle,
        ];
        if apply {
            args.push("--apply")
        }
        call(&state, &args, true)
    };
    run("install", "communication", false);
    assert!(!h.0.join(".agents").exists());
    run("install", "communication", true);
    run("install", "coordination", true);
    let card = h.0.join(".agents/skills/session-communication/SKILL.md");
    let lane = h.0.join(".agents/skills/coordinate-lane/SKILL.md");
    fs::write(&lane, "owner edit").unwrap();
    run("uninstall", "coordination", true);
    assert!(card.exists());
    assert_eq!(fs::read_to_string(lane).unwrap(), "owner edit");
    run("uninstall", "communication", true);
    assert!(!card.exists());
}

#[cfg(windows)]
#[test]
fn signed_callback_roundtrip_and_receiver_roles_run_only_in_rust() {
    use base64::{Engine, engine::general_purpose::STANDARD};
    use hmac::{Hmac, Mac};
    use std::process::Stdio;
    let h = Home::new();
    let cfg = h.0.join("bridge.json");
    let state = h.0.join("bridge-state");
    let dir = h.0.to_str().unwrap().to_owned();
    let calls = Arc::new(Mutex::new(Vec::<String>::new()));
    let observed = calls.clone();
    let cwd = dir.clone();
    let native = Host::new(move |line, _, body| {
        if line.starts_with("POST ") {
            observed
                .lock()
                .unwrap()
                .push(body["text"].as_str().unwrap().to_owned());
            (200, json!({"id":"native-reply","sessionID":"ses_aaaaaaaa"}))
        } else if line.contains("/message?") {
            (200, json!([]))
        } else {
            (200, json!({"id":"ses_aaaaaaaa","directory":cwd}))
        }
    });
    let secret = "whsec_".to_owned() + &STANDARD.encode([0x47u8; 32]);
    let posts = Arc::new(Mutex::new(vec![]));
    let captured = posts.clone();
    let cb = Host::new(move |_, headers, body| {
        let id = &headers["webhook-id"];
        let mut mac = Hmac::<sha2::Sha256>::new_from_slice(&[0x47; 32]).unwrap();
        mac.update(format!("{id}.{}.{}", headers["webhook-timestamp"], body).as_bytes());
        let sig = headers["webhook-signature"].strip_prefix("v1,").unwrap();
        mac.verify_slice(&STANDARD.decode(sig).unwrap()).unwrap();
        captured.lock().unwrap().push(body.clone());
        if body["type"] == "verification" {
            (200, json!({"challenge":body["challenge"]}))
        } else if body["data"]["summary"] == "uncertain" {
            (503, json!({}))
        } else {
            (200, json!({"ok":true}))
        }
    });
    fs::write(&cfg,json!({"schemaVersion":1,"allowlist":[],"opencode":{"url":native.url,"username":"oc","passwordEnv":"OC_FIXTURE_PASSWORD"},"events":{"enabled":true,"stateDirectory":state,"callbackMode":"mock","allowLoopbackCallbacks":true,"maxTtlSeconds":1200,"defaultTtlSeconds":600,"verificationCacheSeconds":180,"deliveryTimeoutSeconds":5,"maxAttempts":3,"summaryMaxChars":200},"policy":{"maxTextChars":2000,"maxHops":2},"messaging":{"enabled":true,"sourcePolicy":"pinned","recipient":"dot-main","requireRecipientSubscription":true,"sources":[{"sessionId":"ses_aaaaaaaa","directory":dir}]}}).to_string()).unwrap();
    let run = |mode: &str, frames: Vec<Value>| -> Vec<Value> {
        let mut proc = Command::new(env!("CARGO_BIN_EXE_oc-toolkit"))
            .args([mode, "--profile"])
            .arg(&cfg)
            .env("COORD_MESSAGING_CALLER_SESSION_ID", "ses_aaaaaaaa")
            .env("COORD_MESSAGING_CALLER_DIRECTORY", &dir)
            .env("OC_FIXTURE_PASSWORD", "fixture")
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .stderr(Stdio::piped())
            .spawn()
            .unwrap();
        {
            let mut p = proc.stdin.take().unwrap();
            for f in frames {
                writeln!(p, "{f}").unwrap()
            }
        }
        let out = proc.wait_with_output().unwrap();
        assert!(
            out.status.success(),
            "{}",
            String::from_utf8_lossy(&out.stderr)
        );
        String::from_utf8(out.stdout)
            .unwrap()
            .lines()
            .map(|s| serde_json::from_str(s).unwrap())
            .collect()
    };
    let rpc = |method: &str, params: Value| json!({"id":1,"jsonrpc":"2.0","method":method,"params":params});
    let invoke = |mode: &str, method: &str, params: Value| {
        run(
            mode,
            vec![
                rpc("initialize", json!({})),
                json!({"jsonrpc":"2.0","method":"notifications/initialized"}),
                rpc(method, params),
            ],
        )
        .pop()
        .unwrap()
    };
    let tool = |mode: &str, name: &str, args: Value| {
        invoke(mode, "tools/call", json!({"name":name,"arguments":args}))
    };
    let sub = json!({"name":"message.to_dot","arguments":{"recipient":"dot-main"},"delivery":{"mode":"webhook","url":cb.url,"secret":secret},"ttlMs":300000});
    let registration = invoke("dot-receiver", "events/subscribe", sub.clone());
    assert!(registration["result"]["id"].is_string(), "{registration}");
    assert_eq!(
        invoke("dot-receiver", "events/subscribe", sub.clone())["result"]["id"],
        registration["result"]["id"]
    );
    assert_eq!(posts.lock().unwrap().len(), 1);
    assert!(
        !fs::read_to_string(state.join("subscriptions.json"))
            .unwrap()
            .contains(&secret)
    );
    let send = |text: &str, key: &str| {
        tool(
            "dot-source",
            "send_message_to_dot",
            json!({"text":text,"idempotencyKey":key,"recipient":"dot-main"}),
        )["result"]["structuredContent"]
            .clone()
    };
    let sent = send("check result", "demo-req-0001");
    let mid = &sent["messageId"];
    assert_eq!(sent["delivered"], false);
    assert_eq!(
        run("dot-deliver", vec![])[0]["results"][0]["state"],
        "delivered"
    );
    assert_eq!(run("dot-deliver", vec![])[0]["results"], json!([]));
    let read = tool("dot-receiver", "message_read", json!({"messageId":mid}));
    assert_eq!(read["result"]["structuredContent"]["text"], "check result");
    assert_eq!(read["result"]["structuredContent"]["delivered"], true);
    assert_eq!(
        tool(
            "dot-receiver",
            "session_read",
            json!({"sessionId":"ses_aaaaaaaa"})
        )["result"]["isError"],
        true
    );
    let reply = json!({"messageId":mid,"text":"done","idempotencyKey":"reply-0001","wake":true});
    for _ in 0..2 {
        let v = tool("dot-receiver", "message_reply", reply.clone());
        assert_eq!(
            v["result"]["structuredContent"]["replyAccepted"], true,
            "{v}"
        )
    }
    assert_eq!(calls.lock().unwrap().len(), 1);
    assert_eq!(
        tool("dot-source", "read_reply", json!({"messageId":mid}))["result"]["structuredContent"]["reply"]
            ["text"],
        "done"
    );
    let uncertain = send("uncertain", "demo-req-0002");
    assert_eq!(
        run("dot-deliver", vec![])[0]["results"][0]["state"],
        "unknown"
    );
    assert_eq!(run("dot-deliver", vec![])[0]["results"], json!([]));
    assert_eq!(posts.lock().unwrap().len(), 3);
    assert_eq!(
        tool(
            "dot-source",
            "get_message_status",
            json!({"messageId":uncertain["messageId"]})
        )["result"]["structuredContent"]["deliveryState"],
        "outcome-unknown"
    );
    let queued = send("cancelled", "demo-req-0003");
    assert_eq!(queued["queued"], true);
    invoke("dot-receiver", "events/unsubscribe", sub);
    assert_eq!(
        run("dot-deliver", vec![])[0]["results"][0]["state"],
        "cancelled"
    );
    assert_eq!(
        tool(
            "dot-source",
            "send_message_to_dot",
            json!({"recipient":"dot-main","text":"late","idempotencyKey":"demo-req-0004"})
        )["result"]["isError"],
        true
    );
}

#[test]
fn targeted_handoff_and_legacy_adoption_preserve_evidence_and_do_not_redeliver() {
    let h = Home::new();
    let proj = h.0.to_str().unwrap();
    let state = h.0.join("book");
    let cwd = proj.to_owned();
    let count = Arc::new(Mutex::new(0u32));
    let posted = count.clone();
    let native = Host::new(move |line, _, _| {
        let p = line.split_whitespace().nth(1).unwrap();
        let sid = p.split('/').nth(3).unwrap().split('?').next().unwrap();
        if line.starts_with("POST ") {
            *posted.lock().unwrap() += 1;
            (200, json!({"sessionID":sid}))
        } else {
            (200, json!({"id":sid,"directory":cwd,"state":"idle"}))
        }
    });
    for (label, id) in [
        ("planner", "ses_A"),
        ("first", "ses_B"),
        ("second", "ses_C"),
    ] {
        announce(
            &h.0,
            &state,
            label,
            json!({"tool":"opencode","session":id,"route":{"server":native.url,"directory":proj,"passwordEnv":"OC_FIXTURE_PASSWORD"}}),
        );
    }
    let co = |op: &str, opts: &[&str], ok| {
        let mut args = vec!["coord", op, "--project", proj];
        args.extend_from_slice(opts);
        call(&state, &args, ok)
    };
    co("init", &["--to", "planner"], true);
    for lane in ["first", "second"] {
        co(
            "adopt",
            &["--to", lane, "--lane", lane, "--role", "implementer"],
            true,
        );
    }
    let ev = h.0.join("evidence.md");
    fs::write(&ev, "review evidence").unwrap();
    let ev = ev.to_str().unwrap();
    let assign = |id: &str, lane: &str, extra: &[&str], ok| {
        let mut opts = vec![
            "--task",
            id,
            "--lane",
            lane,
            "--role",
            "implementer",
            "--ownership",
            "code",
            "--outcome",
            "patch",
            "--acceptance",
            "review",
            "--text",
            "Review this file",
            "--evidence",
            ev,
        ];
        opts.extend_from_slice(extra);
        co("assign", &opts, ok)
    };
    assign("orig", "first", &["--owned-files", "[\"lib.rs\"]"], true);
    assign(
        "overlap",
        "second",
        &["--owned-files", "[\"lib.rs\"]"],
        false,
    );
    co(
        "task-ask",
        &[
            "--task",
            "orig",
            "--from",
            "first",
            "--to",
            "coordinator",
            "--question",
            "q1",
            "--text",
            "Which revision?",
            "--note",
            "blocks review",
            "--due",
            "2099-01-01T00:00:00Z",
        ],
        true,
    );
    co(
        "assignment-stop",
        &["--task", "orig", "--note", "transfer"],
        true,
    );
    co(
        "assignment-handoff",
        &[
            "--task",
            "orig",
            "--to",
            "second",
            "--note",
            "new reviewer",
            "--text",
            "file not reviewed",
            "--evidence",
            ev,
        ],
        true,
    );
    assign("wrong", "second", &["--predecessor", "orig"], false);
    co(
        "handoff-accept",
        &[
            "--task",
            "orig",
            "--from",
            "second",
            "--note",
            "execution released",
            "--status",
            "execution-released",
            "--evidence",
            ev,
        ],
        true,
    );
    let s = assign("next", "second", &["--predecessor", "orig"], true);
    assert_eq!(s["status"], "blocked");
    assert_eq!(
        s["predecessor"]["unresolvedQuestions"][0]["questionId"],
        "q1"
    );
    assert_eq!(s["context"]["ownedFiles"].as_array().unwrap().len(), 1);
    assign("duplicate", "second", &["--predecessor", "orig"], false);
    co("task-resume", &["--task", "next", "--note", "try"], false);
    co(
        "task-waive",
        &[
            "--task",
            "next",
            "--question",
            "q1",
            "--origin-task",
            "orig",
            "--to",
            "coordinator",
            "--note",
            "owner reviews separately",
            "--evidence",
            ev,
        ],
        true,
    );
    co(
        "task-resume",
        &["--task", "next", "--note", "resolved"],
        true,
    );
    let managed = h.0.join(".coordination");
    let receipts = managed.join("dispatch");
    fs::create_dir_all(&receipts).unwrap();
    let file = receipts.join("original.json");
    fs::write(&file,json!({"schemaVersion":1,"sessionId":"ses_B","directory":proj,"state":"accepted","marker":"[coord-msg:0123456789abcdef0123456789abcdef]"}).to_string()).unwrap();
    let old = json!({"schemaVersion":1,"taskId":"legacy","lane":"first","status":"active","coordinator":{"sessionId":"ses_A","directory":proj},"laneRoute":{"sessionId":"ses_B","directory":proj},"dispatchReceipt":file,"dispatchState":"accepted","controls":{"coordinatorRevision":0,"laneRevision":0}});
    let path = managed.join("assignments/legacy.json");
    let bytes = serde_json::to_vec_pretty(&old).unwrap();
    fs::write(&path, &bytes).unwrap();
    let prior = *count.lock().unwrap();
    let preview = co("assignment-migrate", &["--task", "legacy"], true);
    assert_eq!(preview["preview"], true);
    assert_eq!(fs::read(&path).unwrap(), bytes);
    let result = co("assignment-migrate", &["--task", "legacy", "--apply"], true);
    assert_eq!(
        fs::read(result["migration"]["original"].as_str().unwrap()).unwrap(),
        bytes
    );
    co("assignment-reconcile", &["--task", "legacy"], true);
    assert_eq!(*count.lock().unwrap(), prior);
}

#[test]
fn transcript_collection_is_pinned_bounded_deduplicated_and_off_in_explicit_mode() {
    let h = Home::new();
    let proj = h.0.to_str().unwrap().to_owned();
    let cfg = h.0.join("profile.json");
    let state = h.0.join("state");
    fs::create_dir(&state).unwrap();
    let reads = Arc::new(Mutex::new(0));
    let seen = reads.clone();
    let host = Host::new(move |line, _, _| {
        if line.contains("/message?") {
            *seen.lock().unwrap() += 1;
            (
                200,
                json!([
        {"info":{"role":"assistant","id":"msg_1","finish":"stop","time":{"completed":1000}},"parts":[{"type":"text","text":"a".repeat(300)}]},
        {"info":{"role":"assistant","id":"msg_2"},"parts":[{"type":"tool","tool":"permission","state":{"status":"awaiting","input":{"question":"Owner decision?"}}}]},
        {"info":{"role":"assistant","id":"msg_3","error":{"name":"Example"}},"parts":[]},
        {"info":{"role":"assistant","id":"msg_4","finish":"stop","time":{"completed":1000}},"parts":[{"type":"text","text":"[dotbridge-out:echo]"}]},
        {"info":{"role":"user","id":"msg_5"},"parts":[{"type":"text","text":"not an event"}]}]),
            )
        } else {
            (200, json!({"id":"ses_fixtureAAAA","directory":proj}))
        }
    });
    let mut p = json!({"schemaVersion":1,"allowlist":[{"sessionId":"ses_fixtureAAAA","directory":h.0}],"policy":{"maxHops":2},"opencode":{"url":host.url,"username":"oc","passwordEnv":"OC_FIXTURE_PASSWORD"},"events":{"stateDirectory":state,"enabled":true,"collectionMode":"explicit","pollLimit":10,"summaryMaxChars":80,"retentionDays":7}});
    let subs:Vec<_>=["completion","question","error"].iter().map(|k|json!({"active":true,"id":format!("sub_{k}"),"name":format!("session.{k}"),"arguments":{"sessionId":"ses_fixtureAAAA"},"refreshBefore":"2099-01-01T00:00:00Z"})).collect();
    fs::write(
        state.join("subscriptions.json"),
        json!({"schemaVersion":1,"subscriptions":subs}).to_string(),
    )
    .unwrap();
    let poll = |p: &Value| {
        fs::write(&cfg, p.to_string()).unwrap();
        let o = Command::new(env!("CARGO_BIN_EXE_oc-toolkit"))
            .args(["dot-poll", "--profile"])
            .arg(&cfg)
            .env("OC_FIXTURE_PASSWORD", "fixture")
            .output()
            .unwrap();
        assert!(o.status.success(), "{}", String::from_utf8_lossy(&o.stderr));
        serde_json::from_slice::<Value>(&o.stdout).unwrap()
    };
    assert_eq!(poll(&p)["readSessions"], 0);
    assert_eq!(*reads.lock().unwrap(), 0);
    p["events"]["collectionMode"] = "transcript".into();
    assert_eq!(poll(&p)["created"], 3);
    assert_eq!(poll(&p)["skipped"], 3);
    let q = state.join("outbox");
    assert_eq!(fs::read_dir(&q).unwrap().count(), 3);
    for f in fs::read_dir(q).unwrap() {
        let r: Value = serde_json::from_slice(&fs::read(f.unwrap().path()).unwrap()).unwrap();
        assert!(r["event"]["data"]["summary"].as_str().unwrap().len() <= 80);
        assert_eq!(r["state"], "pending");
    }
}

#[test]
fn codex_reads_only_pinned_user_items_over_native_websocket() {
    let h = Home::new();
    let state = h.0.join("state");
    let l = TcpListener::bind("127.0.0.1:0").unwrap();
    let addr = l.local_addr().unwrap();
    let worker = thread::spawn(move || {
        for expected in ["thread/read", "thread/items/list", "thread/queue/list"] {
            let (s, _) = l.accept().unwrap();
            s.set_read_timeout(Some(Duration::from_secs(5))).unwrap();
            let mut ws = tungstenite::accept(s).unwrap();
            let msg: Value = serde_json::from_str(ws.read().unwrap().to_text().unwrap()).unwrap();
            assert_eq!(msg["method"], "initialize");
            assert_eq!(msg["params"]["capabilities"]["experimentalApi"], true);
            ws.send(tungstenite::Message::text(
                json!({"id":1,"result":{}}).to_string(),
            ))
            .unwrap();
            let init: Value = serde_json::from_str(ws.read().unwrap().to_text().unwrap()).unwrap();
            assert_eq!(init["method"], "initialized");
            let msg: Value = serde_json::from_str(ws.read().unwrap().to_text().unwrap()).unwrap();
            assert_eq!(msg["method"], expected);
            assert_eq!(msg["params"]["threadId"], "thread-A");
            let v = match expected {
                "thread/read" => json!({"thread":{"id":"thread-A","cwd":"C:/fixture"}}),
                "thread/items/list" => {
                    json!({"data":[{"item":{"type":"assistantMessage","id":"wrong","content":[]}},{"item":{"type":"userMessage","id":"input","content":[{"type":"text","text":"[relay:n1]\n\nseen"}]}}]})
                }
                _ => json!({"data":[]}),
            };
            ws.send(tungstenite::Message::text(
                json!({"id":2,"result":v}).to_string(),
            ))
            .unwrap();
        }
    });
    announce(
        &h.0,
        &state,
        "codex",
        json!({"tool":"codex","session":"thread-A","route":{"remote":format!("ws://{addr}"),"directory":"C:/fixture","nativeRead":true,"experimentalQueue":true}}),
    );
    let v = call(&state, &["receive", "--to", "codex"], true);
    worker.join().unwrap();
    assert_eq!(v.as_array().unwrap().len(), 1);
    assert_eq!(v[0]["nativeReference"], "input");
    assert_eq!(v[0]["body"], "seen");
}
