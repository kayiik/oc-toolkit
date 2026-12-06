//! File-only skill installation into an explicitly selected project root.
//! Activation, enrollment and service credentials belong to the host.
use crate::{Result, coord::Args, relay};
use serde_json::{Value, json};
use sha2::{Digest, Sha256};
use std::{fs, path::Path};
const MSG: &str = "---\nname: session-communication\ndescription: Address messages to registered peers without a coordinator.\n---\nUse the toolkit's packaged communication tools (`peers_list`, `peer_resolve`, `peer_send`, `peer_receive`, `peer_reply`, `message_reconcile` via MCP) or the local Rust `oc-toolkit` CLI (`resolve --to NAME`, `send --to NAME --from MY_NAME --id STABLE_ID --text TEXT`, `receive --to MY_NAME`, `reply --from MY_NAME --receipt FILE`). An unknown result is not a reason to resend—reconcile using the same ID. Match native capability; ChatGPT/dot requires its enabled native source tool. A role or phonebook label is not native identity.\n";
const OPENBOT_MSG: &str = "---\nname: session-communication\ndescription: Discover named peers and send/receive correlated messages through the toolkit's OpenBot MCP communication tools.\n---\nUse the attached `oc-toolkit` MCP tools (`peers_list`, `peer_resolve`, `peer_send`, `peer_receive`, `peer_reply`, `message_reconcile`) backed by the shared coordination phonebook/directory:\n\n1. **Discover peers:** call `peers_list` (or `peer_resolve` with `to`) to find the peer's exact registered name and capabilities. Do not guess session IDs or endpoints.\n2. **Initiate a message:** call `peer_send` with `to`, `text`, and a stable `id` (plus `root` when continuing a topic). Admission confirms the peer's service accepted the message; it is not yet a reply or task completion.\n3. **Handle uncertainty:** if `peer_send` times out or returns `unknown`, call `message_reconcile` with the exact same `id`. Never invent a new `id` to blindly resend.\n4. **Read and reply:** when a peer sends a correlated return into your native OpenBot thread (or via `peer_receive`), continue with context in the same conversation or call `peer_reply` with the incoming `parent` message ID.\n5. **Boundaries:** labels are not credentials or native identity; do not ask for or echo host secrets; ChatGPT/dot requires its enabled native source tool.\n";
const WORK: &str = "---\nname: coordinate-work\ndescription: Coordinate bounded work with pinned participant routes.\n---\nUse `oc-toolkit coord ... --project DIR`. Initialize the coordinator from a registered name, adopt an exact lane, and assign a bounded task with ownership, outcome, acceptance and evidence. Admission is not acceptance of completed work. Check assignment-status, then review the reported evidence before task-accept. See docs/RUST-WINDOWS.md for supported operations.\n";
const LANE: &str = "---\nname: coordinate-lane\ndescription: Work an assignment and return evidence through the pinned coordinator route.\n---\nInspect `oc-toolkit coord assignment-status --project DIR --task ID`. Use task-ack, task-ask and report with the exact assigned role. A done report needs a unique evidence file; use the frozen return route. Stop after terminal reporting; do not infer another peer's identity or mark your own work accepted.\n";
fn hash(b: &[u8]) -> String {
    format!("{:x}", Sha256::digest(b))
}
pub fn run(op: &str, o: &Args) -> Result<Value> {
    let get = |k: &str| {
        o.get(k)
            .map(String::as_str)
            .ok_or_else(|| format!("supply {k}"))
    };
    let user = match o.get("--scope").map(String::as_str) {
        None | Some("project") => false,
        Some("user") => true,
        _ => return Err("unknown setup scope".into()),
    };
    if o.contains_key(if user { "--project" } else { "--home" }) {
        return Err("select exactly one project or home root".into());
    }
    let root = std::path::absolute(get(if user { "--home" } else { "--project" })?)
        .map_err(|_| "invalid setup root")?;
    if !root.is_dir() {
        return Err("select an existing project directory".into());
    }
    crate::coord::no_links(&root)?;
    if matches!(
        op,
        "runtime-status" | "runtime-install" | "runtime-uninstall"
    ) {
        return crate::setup_runtime::run(op, &root, user, o.contains_key("--apply"));
    }
    let host = get("--host")?;
    let base = match host {
        "opencode" if user => ".config/opencode",
        "opencode" => ".opencode",
        "codex" => ".agents",
        "claude" => ".claude",
        "copilot" if user => ".copilot",
        "copilot" => ".github",
        "openbot" => ".agents",
        _ => return Err("unknown host".into()),
    };
    let bundle = o.get("--bundle").map_or("communication", String::as_str);
    if !matches!(bundle, "communication" | "coordination") {
        return Err("unknown bundle".into());
    }
    if !matches!(op, "status" | "install" | "uninstall") {
        return Err("use setup status, install or uninstall".into());
    }
    let apply = o.contains_key("--apply") && op != "status";
    let meta = root.join(if user {
        if cfg!(windows) {
            "AppData/Local/oc-toolkit-skills"
        } else {
            ".local/share/oc-toolkit-skills"
        }
    } else {
        ".oc-toolkit"
    });
    let manifest = meta.join(format!("{host}-skills.json"));
    crate::coord::no_links(&manifest)?;
    let read_manifest = || -> Result<Value> {
        match fs::read(&manifest) {
            Ok(b) => serde_json::from_slice(&b).map_err(|_| "invalid ownership manifest".into()),
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => Ok(json!({})),
            Err(_) => Err("cannot read ownership manifest".into()),
        }
    };
    let _lock = if apply {
        fs::create_dir_all(&meta).map_err(|_| "cannot create local setup directory")?;
        let l = meta.join("setup.lock");
        crate::coord::no_links(&l)?;
        let mut opts = fs::OpenOptions::new();
        opts.create(true).truncate(false).write(true).read(true);
        #[cfg(windows)]
        {
            use std::os::windows::fs::OpenOptionsExt;
            opts.share_mode(0);
        }
        let f = opts.open(l).map_err(|_| "setup busy")?;
        f.try_lock().map_err(|_| "setup busy")?;
        Some(f)
    } else {
        None
    };
    let mut m = read_manifest()?;
    if !m.is_object() {
        return Err("invalid ownership manifest".into());
    }
    let msg_card = if host == "openbot" { OPENBOT_MSG } else { MSG };
    let mut out = vec![];
    for (name, contents) in [
        ("session-communication", msg_card),
        ("coordinate-work", WORK),
        ("coordinate-lane", LANE),
    ] {
        if bundle == "communication" && name != "session-communication" {
            continue;
        }
        let path = root.join(base).join("skills").join(name).join("SKILL.md");
        crate::coord::no_links(&path)?;
        let disk = match fs::read(&path) {
            Ok(b) => Some(hash(&b)),
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => None,
            Err(_) => return Err("cannot inspect skill".into()),
        };
        let owned = m[name]["sha256"].as_str();
        let unchanged = owned.is_some() && disk.as_deref() == owned;
        let action = match op {
            "status" => {
                if unchanged {
                    "installed"
                } else if disk.is_none() {
                    "missing"
                } else {
                    "unowned-or-edited"
                }
            }
            "install" if disk.is_some() && !unchanged => "preserve-unowned-or-edited",
            "install" => {
                if apply {
                    if disk.is_none() {
                        fs::create_dir_all(path.parent().unwrap())
                            .map_err(|_| "cannot create skill directory")?;
                        use std::io::Write;
                        let mut f = fs::OpenOptions::new()
                            .write(true)
                            .create_new(true)
                            .open(&path)
                            .map_err(|_| "skill path changed during install")?;
                        f.write_all(contents.as_bytes())
                            .and_then(|_| f.sync_all())
                            .map_err(|_| "cannot persist skill")?;
                    }
                    if disk.is_none() || owned == Some(&hash(contents.as_bytes())) {
                        if m[name].is_null() || disk.is_none() {
                            m[name] = json!({"sha256":hash(contents.as_bytes()),"bundles":{}})
                        }
                        m[name]["bundles"][bundle] = true.into();
                    }
                }
                if disk.is_none() { "create" } else { "reuse" }
            }
            _ if !unchanged => "preserve-unowned-or-edited",
            _ => {
                let other = if bundle == "communication" {
                    "coordination"
                } else {
                    "communication"
                };
                let keep = m[name]["bundles"][other] == true || m[name]["bundles"][bundle] != true;
                if apply {
                    m[name]["bundles"]
                        .as_object_mut()
                        .ok_or("invalid ownership")?
                        .remove(bundle);
                    if !keep {
                        fs::remove_file(&path).map_err(|_| "cannot remove managed skill")?;
                        m.as_object_mut().unwrap().remove(name);
                    }
                }
                if keep { "retain" } else { "remove" }
            }
        };
        out.push(json!({"path":path,"action":action}));
    }
    if apply {
        relay::save(Path::new(&manifest), &m)?
    }
    Ok(json!({"host":host,"applied":apply,"files":out,"nativeRouteActivated":false}))
}
