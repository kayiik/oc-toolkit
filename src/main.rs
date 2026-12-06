use oc_toolkit::{
    Address, Result, Submission, binding, directory, observe, phonebook, relay, submit,
};
use serde_json::{Value, json};
use std::{
    collections::HashMap,
    env, fs,
    io::{self, Read},
    path::{Path, PathBuf},
    process::ExitCode,
};

const HELP: &str = "\
oc-toolkit COMMAND [--state DIR] [--directory-url URL]\n\
Phonebook: announce --to NAME --address FILE; list; find|resolve|forget --to NAME\n\
Shared directory: directory-serve --state DIR --port N; directory-use --directory-url URL [--token-env VAR]\n\
Peer MCP server: mcp-serve --state DIR [--from NAME] [--directory-url URL]; mcp-http --state DIR --port N [--from NAME] [--directory-url URL]\n\
Messaging: send --to NAME [--to NAME ...] [--from NAME] [--text TEXT] [--id ID] [--root ID]; receive|inbox --to NAME; reply --from NAME (--receipt FILE | --parent ID); reconcile|delivery --id ID\n\
Native sessions: read, status, discover, create, attach, resume, interrupt, delete-session\n\
Coordination: coord ACTION --project DIR; followup arm|once|run|status|stop --id ID\n\
Skill files: setup install|status|uninstall --project DIR --host HOST --bundle communication|coordination [--apply]\n\
Runtime files: setup runtime-install|runtime-status|runtime-uninstall --project DIR (or --scope user --home DIR) [--apply]\n\
Receiver: dot-receiver|dot-deliver|dot-poll|dot-tick --profile FILE; dot-http --profile FILE --port N [--state DIR]\n\
Native bindings: codex-prepare; codex-hook --profile FILE; dot-source --profile FILE\n\
State defaults to COORDINATION_HOME or the user data directory. Set OC_TOOLKIT_DIRECTORY_URL (or --directory-url / directory-use) to route through one shared coordination-group directory. Omit --text for UTF-8 stdin. See docs/RUST-WINDOWS.md for examples, action-specific options and capability limits.";
fn stdin() -> Result<String> {
    let mut s = String::new();
    io::stdin()
        .take((1 << 20) + 1)
        .read_to_string(&mut s)
        .map_err(|_| "invalid UTF-8 input")?;
    if s.len() > 1 << 20 {
        return Err("stdin exceeds 1 MiB".into());
    }
    Ok(s)
}
fn run() -> Result<(Value, bool)> {
    let mut args = env::args().skip(1);
    let cmd = args.next().unwrap_or_default();
    if cmd == "job-worker" {
        return Ok((oc_toolkit::project_files::worker(args.collect())?, true));
    }
    if cmd == "submit" || cmd == "observe" {
        if args.next().is_some() {
            return Err("native operation accepts only JSON on stdin".into());
        }
        if cmd == "submit" {
            let s: Submission =
                serde_json::from_str(&stdin()?).map_err(|_| "invalid submission contract")?;
            return Ok((json!(submit(&s)), true));
        }
        let v: Value =
            serde_json::from_str(&stdin()?).map_err(|_| "invalid observation contract")?;
        let a: Address = serde_json::from_value(v["target"].clone())
            .map_err(|_| "invalid observation address")?;
        let hit = observe(&a, v["marker"].as_str().ok_or("marker required")?)?;
        return Ok((
            json!({"observedIn":hit.as_ref().map(|x|x.0),"nativeReference":hit.and_then(|x|x.1)}),
            true,
        ));
    }
    if !matches!(
        cmd.as_str(),
        "send"
            | "resolve"
            | "reply"
            | "announce"
            | "forget"
            | "list"
            | "find"
            | "receive"
            | "inbox"
            | "delivery"
            | "coord"
            | "capabilities"
            | "followup"
            | "setup"
            | "read"
            | "status"
            | "attach"
            | "resume"
            | "discover"
            | "create"
            | "interrupt"
            | "delete-session"
            | "reconcile"
            | "directory-use"
    ) {
        return Err(HELP.into());
    }
    let mut opt = HashMap::new();
    let op = if matches!(cmd.as_str(), "coord" | "followup" | "setup") {
        Some(args.next().ok_or("supply a coordination subcommand")?)
    } else {
        None
    };
    let mut names = Vec::new();
    while let Some(k) = args.next() {
        if ![
            "--state",
            "--to",
            "--from",
            "--text",
            "--id",
            "--parent",
            "--root",
            "--quiet",
            "--wake",
            "--receipt",
            "--address",
            "--title",
            "--yes",
            "--directory-url",
            "--token-env",
        ]
        .contains(&k.as_str())
            && !(op.is_some()
                && [
                    "--project",
                    "--role",
                    "--lane",
                    "--source-revision",
                    "--target-revision",
                    "--root-id",
                    "--evidence",
                    "--note",
                    "--task",
                    "--ownership",
                    "--outcome",
                    "--acceptance",
                    "--status",
                    "--question",
                    "--due",
                    "--max",
                    "--until",
                    "--host",
                    "--scope",
                    "--home",
                    "--bundle",
                    "--apply",
                    "--program",
                    "--args-json",
                    "--runner-token",
                    "--owned-files",
                    "--predecessor",
                    "--origin-task",
                    "--step",
                    "--plan-ref",
                    "--constraints",
                    "--directory",
                    "--session",
                ]
                .contains(&k.as_str()))
        {
            return Err(format!("unknown option {k}"));
        }
        let v = if matches!(k.as_str(), "--quiet" | "--yes" | "--apply" | "--wake") {
            "true".into()
        } else {
            args.next().ok_or("missing option value")?
        };
        if k == "--to" {
            names.push(v.clone());
            if names.len() > 1 && cmd == "send" {
                continue;
            }
        }
        if opt.insert(k, v).is_some() {
            return Err("duplicate option".into());
        }
    }
    let get = |k: &str| opt.get(k).map(String::as_str).unwrap_or("");
    let state = opt
        .get("--state")
        .map(PathBuf::from)
        .or_else(|| env::var_os("COORDINATION_HOME").map(PathBuf::from))
        .or_else(|| {
            env::var_os("LOCALAPPDATA").map(|p| PathBuf::from(p).join("coordination-toolkit/state"))
        })
        .or_else(|| {
            env::var_os("HOME")
                .map(|p| PathBuf::from(p).join(".local/share/coordination-toolkit/state"))
        })
        .ok_or("supply --state or COORDINATION_HOME")?;
    let state = std::path::absolute(&state).map_err(|_| "invalid state directory")?;
    if let Some(op) = op {
        if cmd == "setup" {
            return Ok((oc_toolkit::setup::run(&op, &opt)?, true));
        }
        if cmd == "followup" {
            return Ok((oc_toolkit::guard::run(&state, &op, &opt)?, true));
        }
        return oc_toolkit::coord::run(&op, &opt, &state);
    }
    if cmd == "directory-use" {
        let u = get("--directory-url");
        if u.is_empty() {
            return Err("supply --directory-url URL".into());
        }
        let tok_env = opt
            .get("--token-env")
            .map(String::as_str)
            .unwrap_or(directory::TOKEN_ENV);
        return Ok((directory::save_config(&state, u, tok_env)?, true));
    }
    if cmd == "capabilities" {
        return Ok((
            json!({"runtime":"rust","phonebook":"participants.json","sharedDirectory":{"routes":"/v1/{participants,resolve,send,receive,reply,messages,deliveries}","serve":"directory-serve|dot-http --state DIR","client":"--directory-url|OC_TOOLKIT_DIRECTORY_URL|directory-use"},"peerMcp":{"transports":["stdio:mcp-serve","loopback-http:mcp-http"],"protocolVersions":["2025-11-25","2025-06-18"],"tools":["peers_list","peer_resolve","peer_send","peer_receive","peer_reply","message_reconcile"],"skillHosts":["opencode","codex","claude","copilot","openbot"]},"send":["opencode","mailbox","webhook","openbot/team-http","openbot/local-scripts","codex/native-queue"],"receive":["opencode","mailbox","openbot/team-http","codex/opt-in-app-server"],"hostBound":{"dot-main":"native-context-required","codex":"PostToolUse","copilot":"native-extension"},"receiver":["stdio","authenticated-loopback-http","signed-callbacks"],"coordination":"coord","setupScopes":["project","user"],"limits":"docs/RUST-WINDOWS.md"}),
            true,
        ));
    }
    if let Some((dir_url, default_tok_env)) =
        directory::configured_url(opt.get("--directory-url").map(String::as_str), &state)?
        && matches!(
            cmd.as_str(),
            "announce"
                | "forget"
                | "list"
                | "find"
                | "resolve"
                | "send"
                | "receive"
                | "reply"
                | "reconcile"
                | "delivery"
        )
    {
        let tok_env = opt
            .get("--token-env")
            .map(String::as_str)
            .unwrap_or(&default_tok_env);
        let client = directory::RemoteClient::connect(&dir_url, tok_env)?;
        return match cmd.as_str() {
            "announce" => {
                let bytes = fs::read(get("--address")).map_err(|_| "supply --address FILE")?;
                let a: Address =
                    serde_json::from_slice(&bytes).map_err(|_| "invalid address file")?;
                Ok((client.announce(get("--to"), &a)?, true))
            }
            "forget" => Ok((client.forget(get("--to"))?, true)),
            "list" => Ok((client.list(None)?, true)),
            "find" => Ok((client.list(Some(get("--to")))?, true)),
            "resolve" => Ok((client.resolve(get("--to"))?, true)),
            "receive" => Ok((client.receive(get("--to"))?, true)),
            "reconcile" => Ok((client.reconcile(get("--id"))?, true)),
            "delivery" => Ok((client.delivery(get("--id"))?, true)),
            "reply" => {
                let parent = get("--parent");
                if parent.is_empty() || get("--from").is_empty() {
                    return Err(
                        "shared directory reply requires --from NAME and --parent MESSAGE_ID"
                            .into(),
                    );
                }
                let text = match opt.get("--text") {
                    Some(x) => x.clone(),
                    None => stdin()?,
                };
                let id = match opt.get("--id") {
                    Some(x) => x.clone(),
                    None => relay::random_id()?,
                };
                let res = client.reply(json!({
                    "from": get("--from"),
                    "parent": parent,
                    "id": id,
                    "text": text,
                    "quiet": opt.contains_key("--quiet"),
                    "wake": opt.contains_key("--wake"),
                }))?;
                let ok = matches!(
                    res["state"].as_str(),
                    Some("accepted" | "accepted-reconciled")
                );
                Ok((res, ok))
            }
            "send" => {
                let text = match opt.get("--text") {
                    Some(x) => x.clone(),
                    None => stdin()?,
                };
                let id = match opt.get("--id") {
                    Some(x) => x.clone(),
                    None => relay::random_id()?,
                };
                let payload = if names.len() > 1 {
                    json!({
                        "toList": names,
                        "from": get("--from"),
                        "id": id,
                        "parent": get("--parent"),
                        "root": get("--root"),
                        "text": text,
                        "quiet": opt.contains_key("--quiet"),
                        "wake": opt.contains_key("--wake"),
                    })
                } else {
                    json!({
                        "to": get("--to"),
                        "from": get("--from"),
                        "id": id,
                        "parent": get("--parent"),
                        "root": get("--root"),
                        "text": text,
                        "quiet": opt.contains_key("--quiet"),
                        "wake": opt.contains_key("--wake"),
                    })
                };
                let res = client.send(payload)?;
                let ok = if let Some(arr) = res["results"].as_array() {
                    arr.iter().all(|item| {
                        matches!(
                            item["outcome"]["state"].as_str(),
                            Some("accepted" | "accepted-reconciled")
                        )
                    })
                } else {
                    matches!(
                        res["state"].as_str(),
                        Some("accepted" | "accepted-reconciled")
                    )
                };
                Ok((res, ok))
            }
            _ => unreachable!(),
        };
    }
    if cmd == "reconcile" {
        let v = relay::lookup(&state, get("--id"))?;
        return Ok((v, true));
    }
    match cmd.as_str() {
        "announce" => {
            let bytes = fs::read(get("--address")).map_err(|_| "supply --address FILE")?;
            let a: Address = serde_json::from_slice(&bytes).map_err(|_| "invalid address file")?;
            return Ok((phonebook::update(&state, get("--to"), Some(a))?, true));
        }
        "forget" => return Ok((phonebook::update(&state, get("--to"), None)?, true)),
        "list" | "find" => {
            let mut rows = phonebook::rows(&state)?;
            if cmd == "find" {
                let k = get("--to");
                rows.retain(|r| r["id"] == k || r["label"] == k || r["address"]["session"] == k)
            }
            return Ok((json!(rows), true));
        }
        "delivery" => {
            let id = get("--id");
            if !safe_id(id) {
                return Err("supply a valid outgoing ID".into());
            }
            let r: Value = serde_json::from_slice(
                &fs::read(state.join("messages").join(format!("{id}.json")))
                    .map_err(|_| "missing receipt")?,
            )
            .map_err(|_| "invalid receipt")?;
            let a =
                serde_json::from_value(r["target"].clone()).map_err(|_| "invalid saved target")?;
            return Ok((
                oc_toolkit::providers::delivery(
                    &a,
                    r["nativeReference"]["deliveryId"]
                        .as_str()
                        .ok_or("missing native delivery ID")?,
                )?,
                true,
            ));
        }
        _ => {}
    }
    let book = phonebook::load(&state)?;
    let from = get("--from");
    let src = if from.is_empty() {
        None
    } else {
        Some(phonebook::resolve(&book, from)?)
    };
    let (mut parent, mut root) = (get("--parent").to_owned(), get("--root").to_owned());
    if cmd == "send" && names.len() > 1 {
        let base = opt
            .get("--id")
            .cloned()
            .map(Ok)
            .unwrap_or_else(relay::random_id)?;
        if !safe_id(&base) {
            return Err("invalid fan-out ID".into());
        }
        let text = opt.get("--text").cloned().map(Ok).unwrap_or_else(stdin)?;
        let root = if root.is_empty() { &base } else { &root };
        let mut results = Vec::new();
        let mut all = true;
        for name in names {
            let dest = phonebook::resolve(&book, &name);
            let value = dest.and_then(|a| {
                use sha2::{Digest, Sha256};
                let key = format!(
                    "fan_{:x}",
                    Sha256::digest(serde_json::to_vec(&json!([base, a])).unwrap())
                );
                relay::send(
                    &state,
                    a,
                    &relay::Message {
                        id: &key,
                        text: &text,
                        from,
                        from_address: src,
                        parent: &parent,
                        root,
                        quiet: opt.contains_key("--quiet"),
                        wake: opt.contains_key("--wake"),
                    },
                )
            });
            let v =
                value.unwrap_or_else(|e| json!({"state":"refused","detail":e,"submitted":false}));
            all &= matches!(
                v["state"].as_str(),
                Some("accepted" | "accepted-reconciled")
            );
            results.push(json!({"name":name,"outcome":v}));
        }
        return Ok((json!({"correlationId":root,"results":results}), all));
    }
    let a = if cmd == "reply" {
        if get("--receipt").is_empty()
            || !get("--to").is_empty()
            || !parent.is_empty()
            || !root.is_empty()
        {
            return Err(
                "reply requires a receipt and takes its saved route and correlation".into(),
            );
        }
        let file = Path::new(get("--receipt"))
            .canonicalize()
            .map_err(|_| "missing incoming receipt")?;
        let allowed = state
            .join("incoming")
            .canonicalize()
            .map_err(|_| "missing incoming receipt store")?;
        if !file.starts_with(allowed) {
            return Err("receipt outside receiver-local store".into());
        }
        let v: Value = serde_json::from_slice(&fs::read(file).map_err(|_| "unreadable receipt")?)
            .map_err(|_| "invalid incoming receipt")?;
        if v["direction"] != "incoming" || src.is_none() || json!(src) != v["target"] {
            return Err("reply requires --from matching the receiving participant".into());
        }
        let dest: Address = serde_json::from_value(v["replyTo"].clone())
            .map_err(|_| "missing saved reply address")?;
        if !book.iter().any(|p| p.address == dest) {
            return Err("return address is not locally registered; no submission".into());
        }
        parent = v["messageId"].as_str().ok_or("missing parent")?.into();
        root = v["correlationId"]
            .as_str()
            .filter(|s| !s.is_empty())
            .unwrap_or(&parent)
            .into();
        dest
    } else {
        phonebook::resolve(&book, get("--to"))?.clone()
    };
    if cmd == "resolve" {
        return Ok((json!({"address":a,"adapter":binding(&a)}), true));
    }
    if matches!(
        cmd.as_str(),
        "read"
            | "status"
            | "attach"
            | "resume"
            | "discover"
            | "create"
            | "interrupt"
            | "delete-session"
    ) {
        let v = oc_toolkit::native_ops::run(
            &cmd,
            &a,
            &state,
            get("--id"),
            get("--title"),
            opt.contains_key("--yes"),
        )?;
        let ok = v["state"] != "unknown";
        return Ok((v, ok));
    }
    if cmd == "inbox" {
        return Ok((oc_toolkit::providers::inbox(&a)?, true));
    }
    if cmd == "receive" {
        return Ok((oc_toolkit::receive::receive(&state, &a)?, true));
    }
    let id = match opt.get("--id") {
        Some(x) => x.clone(),
        None => relay::random_id()?,
    };
    let text = match opt.get("--text") {
        Some(x) => x.clone(),
        None => stdin()?,
    };
    let result = relay::send(
        &state,
        &a,
        &relay::Message {
            id: &id,
            text: &text,
            from,
            from_address: src,
            parent: &parent,
            root: &root,
            quiet: opt.contains_key("--quiet"),
            wake: opt.contains_key("--wake"),
        },
    )?;
    let ok = matches!(
        result["state"].as_str(),
        Some("accepted" | "accepted-reconciled")
    );
    Ok((result, ok))
}
fn safe_id(id: &str) -> bool {
    !id.is_empty()
        && id.len() <= 96
        && id.as_bytes()[0].is_ascii_alphanumeric()
        && id
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || b"_.-".contains(&b))
}
fn main() -> ExitCode {
    if env::args().nth(1).as_deref() == Some("codex-prepare") {
        return if env::args().count() == 2 && oc_toolkit::codex_hook::stdio().is_ok() {
            ExitCode::SUCCESS
        } else {
            ExitCode::FAILURE
        };
    }
    if env::args().nth(1).as_deref() == Some("codex-hook") {
        let a: Vec<_> = env::args().skip(2).collect();
        if a.len() != 2 || a[0] != "--profile" {
            return ExitCode::FAILURE;
        }
        return match oc_toolkit::codex_hook::hook(Path::new(&a[1])) {
            Ok(v) => {
                println!("{v}");
                ExitCode::SUCCESS
            }
            Err(_) => {
                println!(
                    "{{\"systemMessage\":\"Toolkit hook refused or could not finish. Inspect the saved receipt before retrying.\"}}"
                );
                ExitCode::FAILURE
            }
        };
    }
    if env::args().nth(1).as_deref() == Some("opencode-peer-worker") {
        let a: Vec<_> = env::args().skip(2).collect();
        if a.len() != 3
            || a[1] != "--profile"
            || !matches!(a[0].as_str(), "inspect" | "status" | "send")
        {
            return ExitCode::FAILURE;
        }
        return match oc_toolkit::codex_peer::to_codex(&a[0], Path::new(&a[2])) {
            Ok(v) => {
                println!("{v}");
                ExitCode::SUCCESS
            }
            Err(e) => {
                eprintln!("{e}");
                ExitCode::FAILURE
            }
        };
    }
    if env::args().nth(1).as_deref() == Some("codex-peer-worker") {
        return match oc_toolkit::codex_peer::run() {
            Ok(v) => {
                println!("{v}");
                ExitCode::SUCCESS
            }
            Err(e) => {
                eprintln!("{e}");
                ExitCode::FAILURE
            }
        };
    }
    if let Some(op @ ("dot-copilot-worker" | "dot-codex-worker")) = env::args().nth(1).as_deref() {
        let a: Vec<_> = env::args().skip(2).collect();
        if a.len() != 2 || a[0] != "--profile" {
            return ExitCode::FAILURE;
        }
        return match oc_toolkit::dot_source::host_worker(Path::new(&a[1]), op) {
            Ok(()) => ExitCode::SUCCESS,
            Err(e) => {
                eprintln!("{e}");
                ExitCode::FAILURE
            }
        };
    }
    if let Some(op @ ("mcp-serve" | "mcp-http")) = env::args().nth(1).as_deref() {
        let mut it = env::args().skip(2);
        let mut state_arg: Option<PathBuf> = None;
        let mut from_arg: Option<String> = None;
        let mut dir_url: Option<String> = None;
        let mut tok_env: Option<String> = None;
        let mut port: Option<u16> = None;
        while let Some(k) = it.next() {
            let Some(v) = it.next() else {
                eprintln!("{op}: missing value for {k}");
                return ExitCode::FAILURE;
            };
            match k.as_str() {
                "--state" => state_arg = Some(PathBuf::from(v)),
                "--from" => from_arg = Some(v),
                "--directory-url" => dir_url = Some(v),
                "--token-env" => tok_env = Some(v),
                "--port" if op == "mcp-http" => {
                    let Ok(p) = v.parse::<u16>() else {
                        eprintln!("mcp-http: invalid --port");
                        return ExitCode::FAILURE;
                    };
                    port = Some(p);
                }
                _ => {
                    eprintln!("{op}: unknown option {k}");
                    return ExitCode::FAILURE;
                }
            }
        }
        let state = state_arg
            .or_else(|| env::var_os("COORDINATION_HOME").map(PathBuf::from))
            .or_else(|| {
                env::var_os("LOCALAPPDATA")
                    .map(|p| PathBuf::from(p).join("coordination-toolkit/state"))
            })
            .or_else(|| {
                env::var_os("HOME")
                    .map(|p| PathBuf::from(p).join(".local/share/coordination-toolkit/state"))
            });
        let Some(state) = state else {
            eprintln!("{op}: supply --state or COORDINATION_HOME");
            return ExitCode::FAILURE;
        };
        let app = match oc_toolkit::mcp_comm::McpApp::open(
            &state,
            from_arg,
            dir_url.as_deref(),
            tok_env.as_deref(),
        ) {
            Ok(a) => a,
            Err(e) => {
                eprintln!("{e}");
                return ExitCode::FAILURE;
            }
        };
        let res = if op == "mcp-serve" {
            oc_toolkit::mcp_comm::serve_stdio(app)
        } else {
            let Some(p) = port else {
                eprintln!("mcp-http --state DIR --port PORT [--from NAME] [--directory-url URL]");
                return ExitCode::FAILURE;
            };
            oc_toolkit::mcp_comm::serve_http(app, p)
        };
        return match res {
            Ok(()) => ExitCode::SUCCESS,
            Err(e) => {
                eprintln!("{e}");
                ExitCode::FAILURE
            }
        };
    }
    if env::args().nth(1).as_deref() == Some("directory-serve") {
        let a: Vec<_> = env::args().skip(2).collect();
        if a.len() != 4 || a[0] != "--state" || a[2] != "--port" || a[3].parse::<u16>().is_err() {
            eprintln!("directory-serve --state DIR --port PORT");
            return ExitCode::FAILURE;
        }
        return match oc_toolkit::directory::serve(Path::new(&a[1]), a[3].parse().unwrap()) {
            Ok(()) => ExitCode::SUCCESS,
            Err(e) => {
                eprintln!("{e}");
                ExitCode::FAILURE
            }
        };
    }
    if env::args().nth(1).as_deref() == Some("dot-http") {
        let a: Vec<_> = env::args().skip(2).collect();
        let parsed = if a.len() == 4
            && a[0] == "--profile"
            && a[2] == "--port"
            && a[3].parse::<u16>().is_ok()
        {
            Some((Path::new(&a[1]), a[3].parse::<u16>().unwrap(), None))
        } else if a.len() == 6
            && a[0] == "--profile"
            && a[2] == "--port"
            && a[3].parse::<u16>().is_ok()
            && a[4] == "--state"
        {
            Some((
                Path::new(&a[1]),
                a[3].parse::<u16>().unwrap(),
                Some(Path::new(&a[5])),
            ))
        } else {
            None
        };
        let Some((profile, port, dir_state)) = parsed else {
            eprintln!("dot-http --profile FILE --port PORT [--state DIR]");
            return ExitCode::FAILURE;
        };
        return match oc_toolkit::receiver_http::serve(profile, port, dir_state) {
            Ok(()) => ExitCode::SUCCESS,
            Err(e) => {
                eprintln!("{e}");
                ExitCode::FAILURE
            }
        };
    }
    if let Some(op @ ("dot-source" | "dot-receiver" | "dot-deliver" | "dot-poll" | "dot-tick")) =
        env::args().nth(1).as_deref()
    {
        let a: Vec<_> = env::args().skip(2).collect();
        if a.len() != 2 || a[0] != "--profile" {
            eprintln!("{op} --profile FILE");
            return ExitCode::FAILURE;
        }
        let path = Path::new(&a[1]);
        return match if op == "dot-source" {
            oc_toolkit::dot_source::serve(path)
        } else {
            oc_toolkit::receiver::run(op, path)
        } {
            Ok(()) => ExitCode::SUCCESS,
            Err(e) => {
                eprintln!("{e}");
                ExitCode::FAILURE
            }
        };
    }
    if env::args()
        .nth(1)
        .is_none_or(|s| s == "--help" || s == "help")
    {
        println!("{HELP}");
        return ExitCode::SUCCESS;
    }
    match run() {
        Ok((v, ok)) => {
            println!("{v}");
            if ok {
                ExitCode::SUCCESS
            } else {
                ExitCode::FAILURE
            }
        }
        Err(e) => {
            eprintln!("{e}");
            ExitCode::FAILURE
        }
    }
}
