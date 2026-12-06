use oc_toolkit::{
    Address, Submission, binding, observe,
    phonebook::{Participant, resolve},
    submit,
};
use serde_json::{Value, json};
use std::{
    io::{Read, Write},
    net::TcpListener,
    thread,
};

fn address(server: &str) -> Address {
    Address {
        tool: "opencode".into(),
        session: "ses_fixture".into(),
        route: json!({"server":server,"passwordEnv":"OC_RUST_FIXTURE_PASSWORD","directory":"/test"}),
    }
}
// Private loopback, no live discovery. Each expected request is answered with
// Connection: close, so request count and path are independently observable.
fn mock(responses: Vec<(&'static str, Value)>) -> (String, thread::JoinHandle<Vec<String>>) {
    let listener = TcpListener::bind("127.0.0.1:0").unwrap();
    let url = format!("http://{}", listener.local_addr().unwrap());
    let handle = thread::spawn(move || {
        let mut lines = vec![];
        for (status, body) in responses {
            let (mut sock, _) = listener.accept().unwrap();
            sock.set_read_timeout(Some(std::time::Duration::from_secs(5)))
                .unwrap();
            let mut b = vec![];
            let mut one = [0; 1];
            while !b.ends_with(b"\r\n\r\n") {
                sock.read_exact(&mut one).unwrap();
                b.push(one[0]);
                assert!(b.len() < 16384)
            }
            let head = String::from_utf8(b).unwrap();
            lines.push(head.lines().next().unwrap().to_string());
            let n = head
                .lines()
                .find_map(|s| {
                    s.to_ascii_lowercase()
                        .strip_prefix("content-length: ")
                        .and_then(|v| v.parse::<usize>().ok())
                })
                .unwrap_or(0);
            let mut bodybuf = vec![0; n];
            sock.read_exact(&mut bodybuf).unwrap();
            let text = body.to_string();
            write!(sock,"HTTP/1.1 {status}\r\nConnection: close\r\nContent-Type: application/json\r\nContent-Length: {}\r\n\r\n{text}",text.len()).unwrap();
        }
        lines
    });
    (url, handle)
}
fn s(a: Address) -> Submission {
    Submission {
        target: a,
        text: "notice".into(),
        quiet: false,
        queue: true,
        directory_query: false,
        timeout_seconds: 2,
    }
}
#[test]
fn lookup_refuses_alias_vs_session_collision() {
    let a = address("http://127.0.0.1");
    let mut b = a.clone();
    b.session = "another".into();
    let rows = vec![
        Participant {
            id: "p_a".into(),
            label: "worker".into(),
            address: a,
        },
        Participant {
            id: "p_b".into(),
            label: "ses_fixture".into(),
            address: b,
        },
    ];
    assert!(resolve(&rows, "ses_fixture").is_err());
    assert_eq!(resolve(&rows, "p_a").unwrap().session, "ses_fixture");
}
#[test]
fn names_do_not_enable_invented_chatgpt_bindings() {
    for (id, expected) in [
        ("dot-main", "native-context-required"),
        ("personal-chat", "unsupported"),
    ] {
        let a = Address {
            tool: "dot".into(),
            session: id.into(),
            route: json!({}),
        };
        assert_eq!(binding(&a), expected);
        let v = submit(&s(a));
        assert_eq!(v.submitted, Some(false));
        assert!(v.native_reference.is_none())
    }
}
#[test]
fn refuse_invalid_route_before_network() {
    for server in [
        "https://example.invalid",
        "http://127.0.0.1/not-api",
        "http://127.0.0.1/?account=other",
    ] {
        let v = submit(&s(address(server)));
        assert_eq!(v.state, "refused");
        assert_eq!(v.submitted, Some(false));
    }
}
// A fixture reference to an already-present non-secret environment value;
// never change process-wide environment inside parallel Rust tests.
fn test_address(url: &str) -> Address {
    let mut a = address(url);
    let key = if cfg!(windows) { "OS" } else { "PATH" };
    assert!(std::env::var(key).is_ok());
    a.route["passwordEnv"] = key.into();
    a
}
#[test]
fn marker_in_assistant_or_quoted_body_is_not_receipt() {
    let (url, h) = mock(vec![
        (
            "200 OK",
            json!({"id":"ses_fixture","location":{"directory":"/test"}}),
        ),
        (
            "200 OK",
            json!([{"type":"assistant","text":"[relay:q]\n\nnot an input"},{"type":"user","text":"Quoted:\n[relay:q]\n\nnot the envelope"}]),
        ),
        ("200 OK", json!([])),
    ]);
    assert_eq!(observe(&test_address(&url), "[relay:q]").unwrap(), None);
    assert!(h.join().unwrap().iter().all(|l| l.starts_with("GET ")));
}
#[test]
fn mismatched_native_admission_stays_unknown_without_retry() {
    let (url, h) = mock(vec![
        (
            "200 OK",
            json!({"data":{"id":"ses_fixture","directory":"/test"}}),
        ),
        (
            "200 OK",
            json!({"data":{"id":"wrong","sessionID":"ses_other"}}),
        ),
    ]);
    let v = submit(&s(test_address(&url)));
    assert_eq!(v.state, "unknown");
    assert!(v.native_reference.is_none());
    assert_eq!(
        h.join().unwrap(),
        [
            "GET /api/session/ses_fixture HTTP/1.1",
            "POST /api/session/ses_fixture/prompt HTTP/1.1"
        ]
    );
}
