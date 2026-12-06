//! Project-local coordination. Native bindings authenticate callers; role names
//! coordinate cooperating participants, they do not grant host credentials.
use crate::{Address, Native, Result, phonebook, relay};
use serde_json::{Value, json};
use sha2::{Digest, Sha256};
use std::{
    collections::HashMap,
    fs,
    path::{Path, PathBuf},
};

pub type Args = HashMap<String, String>;
fn get<'a>(o: &'a Args, k: &str) -> Result<&'a str> {
    o.get(k)
        .map(String::as_str)
        .filter(|s| !s.trim().is_empty())
        .ok_or_else(|| format!("supply {k}"))
}
fn key(k: &str) -> Result<&str> {
    if !relay::token(k)
        || k.len() > 64
        || k.ends_with('.')
        || matches!(
            k.to_uppercase().split('.').next(),
            Some("CON" | "PRN" | "AUX" | "NUL" | "COM1" | "LPT1")
        )
    {
        return Err("invalid local role or task name".into());
    }
    Ok(k)
}
fn now() -> String {
    chrono::DateTime::<chrono::Utc>::from(std::time::SystemTime::now()).to_rfc3339()
}
pub(crate) fn no_links(p: &Path) -> Result<()> {
    for x in p.ancestors() {
        match fs::symlink_metadata(x) {
            Ok(m) => {
                #[cfg(windows)]
                {
                    use std::os::windows::fs::MetadataExt;
                    if m.file_attributes() & 0x400 != 0 {
                        return Err("linked managed path refused".into());
                    }
                }
                if m.file_type().is_symlink() {
                    return Err("linked managed path refused".into());
                }
            }
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => {}
            Err(_) => return Err("cannot inspect managed path".into()),
        }
    }
    Ok(())
}
fn read(p: &Path) -> Result<Value> {
    no_links(p)?;
    serde_json::from_slice(&fs::read(p).map_err(|_| "missing managed record")?)
        .map_err(|_| "invalid managed record".into())
}
fn put(p: &Path, v: &Value) -> Result<()> {
    no_links(p)?;
    fs::create_dir_all(p.parent().ok_or("missing directory")?)
        .map_err(|_| "cannot create record directory")?;
    relay::save(p, v)
}
fn route(c: &Value, role: &str) -> Result<Address> {
    key(role)?;
    let r = if role == "coordinator" {
        &c["coordinator"]
    } else {
        let mut it = c["lanes"]
            .as_array()
            .into_iter()
            .flatten()
            .filter(|x| x["name"] == role);
        let v = it.next().ok_or("unknown role")?;
        if it.next().is_some() {
            return Err("ambiguous role".into());
        }
        v
    };
    let id = r["sessionId"].as_str().ok_or("missing native session")?;
    let dir = r["directory"]
        .as_str()
        .filter(|s| !s.is_empty())
        .ok_or("missing native directory")?;
    if r["excludedSessionIds"]
        .as_array()
        .is_some_and(|a| a.iter().any(|x| x == id))
    {
        return Err("excluded native session".into());
    }
    if c["lanes"]
        .as_array()
        .into_iter()
        .flatten()
        .chain(std::iter::once(&c["coordinator"]))
        .filter(|x| {
            x["sessionId"] == id
                && x["directory"]
                    .as_str()
                    .is_some_and(|d| crate::same_dir(d, dir))
        })
        .count()
        != 1
    {
        return Err("ambiguous managed native route".into());
    }
    Ok(Address {
        tool: "opencode".into(),
        session: id.into(),
        route: json!({"server":c["server"]["url"],"directory":dir,"username":c["server"]["username"],"passwordEnv":c["server"]["passwordEnv"]}),
    })
}
fn control(d: &Path, c: &Value, role: &str) -> Result<Value> {
    let a = route(c, role)?;
    let p = d.join("controls").join(format!("{role}.json"));
    no_links(&p)?;
    let v = if p.exists() {
        read(&p)?
    } else {
        json!({"schemaVersion":1,"role":role,"owner":"automation","paused":false,"revision":0,"history":[],"route":{"sessionId":a.session,"directory":a.route["directory"]}})
    };
    if v["schemaVersion"] != 1
        || v["role"] != role
        || v["route"]["sessionId"] != a.session
        || v["route"]["directory"] != a.route["directory"]
        || v["revision"].as_u64().is_none()
    {
        return Err("invalid or stale lane-control record".into());
    }
    Ok(v)
}
fn revision(v: &Value, o: &Args, k: &str) -> Result<()> {
    let rev = v["revision"].as_u64().ok_or("invalid revision")?;
    if let Some(s) = o.get(k) {
        if s.parse::<u64>().ok() != Some(rev) {
            return Err("stale lane revision".into());
        }
    } else if rev != 0 {
        return Err(format!("supply current {k}"));
    }
    Ok(())
}
fn allow(d: &Path, c: &Value, who: &str, o: &Args, k: &str) -> Result<()> {
    let v = control(d, c, who)?;
    if v["paused"] != false || v["owner"] != "automation" || v["closed"] == true {
        return Err("lane paused, closed or held by person".into());
    }
    revision(&v, o, k)
}
fn dispatch(
    d: &Path,
    c: &Value,
    o: &Args,
    from: &str,
    to: &str,
    text: &str,
    id: &str,
) -> Result<Value> {
    if from == to
        || !(from == "coordinator"
            || to == "coordinator"
            || c["policy"]["peerEdges"]
                .as_array()
                .into_iter()
                .flatten()
                .any(|e| e["from"] == from && e["to"] == to))
    {
        return Err("unconfigured directed lane edge".into());
    }
    for k in ["agent", "variant", "model"] {
        if !c["policy"][k].is_null() {
            return Err("managed send cannot change a native session model".into());
        }
    }
    allow(d, c, from, o, "--source-revision")?;
    allow(d, c, to, o, "--target-revision")?;
    let src = route(c, from)?;
    let target = route(c, to)?;
    let root = o.get("--root-id").map_or("", String::as_str);
    relay::send(
        d,
        &target,
        &relay::Message {
            id,
            text,
            from,
            from_address: Some(&src),
            parent: "",
            root,
            quiet: o.contains_key("--quiet"),
            wake: false,
        },
    )
}
fn evidence(s: &str) -> Result<Value> {
    let p = PathBuf::from(s);
    if !p.is_absolute() {
        return Err("evidence requires absolute path".into());
    }
    no_links(&p)?;
    let m = fs::metadata(&p).map_err(|_| "missing evidence")?;
    if !m.is_file() || m.len() > 16 << 20 {
        return Err("invalid evidence file".into());
    }
    let digest = Sha256::digest(fs::read(&p).map_err(|_| "unreadable evidence")?);
    Ok(json!({"path":p,"sha256":format!("{digest:x}"),"bytes":m.len()}))
}
fn pin(a: &Address) -> Result<Value> {
    if a.tool != "opencode" || a.route["directory"].as_str().is_none_or(|s| s.is_empty()) {
        return Err("managed lanes require a pinned OpenCode session and directory".into());
    }
    let n = Native::pinned(a, 30)?;
    n.get(n.base.clone())
}
fn equal_origin(c: &Value, a: &Address) -> bool {
    a.route["server"] == c["server"]["url"]
        && a.route["username"].as_str().unwrap_or("opencode")
            == c["server"]["username"].as_str().unwrap_or("")
        && a.route["passwordEnv"]
            .as_str()
            .unwrap_or("OPENCODE_SERVER_PASSWORD")
            == c["server"]["passwordEnv"].as_str().unwrap_or("")
}
pub fn run(op: &str, o: &Args, state: &Path) -> Result<(Value, bool)> {
    if op == "supervise-run" {
        let project = std::path::absolute(get(o, "--project")?).map_err(|_| "invalid project")?;
        let id = key(get(o, "--task")?)?;
        let base = project.join(".coordination/rust-supervision");
        let file = base.join(format!("{id}.json"));
        let runner = base.join(format!("{id}.runner"));
        no_links(&runner)?;
        let f = fs::OpenOptions::new()
            .read(true)
            .write(true)
            .create(true)
            .truncate(false)
            .open(&runner)
            .map_err(|_| "cannot open guard runner lock")?;
        f.try_lock().map_err(|_| "guard runner already active")?;
        let rec = read(&file)?;
        if rec["launchToken"].as_str() != o.get("--runner-token").map(String::as_str) {
            return Err("guard launch identity differs".into());
        }
        loop {
            let (v, ok) = match run("supervise-once", o, state) {
                Err(e)
                    if e.contains("lifecycle operation busy")
                        || e.contains("project lifecycle busy") =>
                {
                    if chrono::DateTime::<chrono::Utc>::from(std::time::SystemTime::now())
                        .timestamp()
                        >= rec["expires"].as_i64().ok_or("missing expiry")?
                    {
                        return Err("expired waiting for project lock".into());
                    }
                    std::thread::sleep(std::time::Duration::from_millis(250));
                    continue;
                }
                x => x?,
            };
            if !ok || v["state"] != "active" {
                return Ok((v, ok));
            }
            let t = chrono::DateTime::<chrono::Utc>::from(std::time::SystemTime::now()).timestamp();
            let wake = v["next"]
                .as_i64()
                .ok_or("guard deadline missing")?
                .min(v["expires"].as_i64().ok_or("guard expiry missing")?);
            let pause = std::time::Duration::from_secs((wake - t).clamp(1, 30) as u64);
            let until = std::time::Instant::now() + pause;
            while std::time::Instant::now() < until {
                std::thread::sleep(
                    until
                        .saturating_duration_since(std::time::Instant::now())
                        .min(std::time::Duration::from_millis(500)),
                );
                let current = read(&file)?;
                if current["state"] != "active" {
                    return Ok((current, true));
                }
            }
        }
    }
    let project = std::path::absolute(get(o, "--project")?).map_err(|_| "invalid project")?;
    let d = project.join(".coordination");
    no_links(&d)?;
    let initializing = matches!(op, "init" | "init-new");
    if initializing {
        fs::create_dir_all(&d).map_err(|_| "cannot create managed state")?
    }
    let mut opts = fs::OpenOptions::new();
    opts.read(true).write(true).create(true).truncate(false);
    #[cfg(windows)]
    {
        use std::os::windows::fs::OpenOptionsExt;
        opts.share_mode(0);
    }
    let lockpath = d.join("lifecycle.lock");
    no_links(&lockpath)?;
    let lock = opts
        .open(lockpath)
        .map_err(|_| "project missing or lifecycle operation busy")?;
    lock.try_lock().map_err(|_| "project lifecycle busy")?;
    let f = d.join("config.json");
    let lane = o.get("--lane").map_or("coordinator", String::as_str);
    let from = o.get("--from").map_or("coordinator", String::as_str);
    if initializing || matches!(op, "adopt" | "new" | "succeed") {
        let book = phonebook::load(state)?;
        let anchor = phonebook::resolve(&book, get(o, "--to")?)?;
        if initializing
            && fs::read_dir(&d)
                .map_err(|_| "cannot list project")?
                .any(|e| e.map_or(true, |e| e.file_name() != "lifecycle.lock"))
        {
            return Err("project already contains state; refused initialization".into());
        }
        let created;
        let a = if matches!(op, "init-new" | "new") {
            if op == "new" {
                let c = read(&f)?;
                if key(lane)? == "coordinator"
                    || !equal_origin(&c, anchor)
                    || c["lanes"]
                        .as_array()
                        .into_iter()
                        .flatten()
                        .any(|v| v["name"] == lane)
                {
                    return Err(
                        "lane name unavailable or binding changed; did not create a session".into(),
                    );
                }
            }
            let native = crate::native_ops::run(
                "create",
                anchor,
                state,
                get(o, "--id")?,
                get(o, "--title")?,
                false,
            )?;
            if native["state"] != "created" {
                return Ok((native, false));
            }
            created = serde_json::from_value(native["address"].clone())
                .map_err(|_| "creation receipt missing address")?;
            &created
        } else {
            anchor
        };
        let native = pin(a)?;
        if op == "succeed" {
            let mut c = read(&f)?;
            if !equal_origin(&c, a)
                || c["lanes"]
                    .as_array()
                    .into_iter()
                    .flatten()
                    .any(|l| l["sessionId"] == a.session)
            {
                return Err("successor overlaps another route or server".into());
            }
            if !o.contains_key("--yes") {
                return Err("explicit --yes required to replace the local coordinator mapping; outstanding task routes stay frozen".into());
            }
            c["coordinator"] = json!({"sessionId":a.session,"directory":a.route["directory"],"role":"coordinator"});
            put(&f, &c)?;
            return Ok((c, true));
        }
        let mut r = json!({"sessionId":a.session,"directory":a.route["directory"],"role":o.get("--role").map_or(lane,String::as_str)});
        let mut c = if initializing {
            r["role"] = "coordinator".into();
            json!({"schemaVersion":1,"coordinator":r,"server":{"url":a.route["server"],"username":a.route["username"].as_str().unwrap_or("opencode"),"passwordEnv":a.route["passwordEnv"].as_str().unwrap_or("OPENCODE_SERVER_PASSWORD")},"policy":{"requestTimeoutSeconds":30,"stuckMinutes":10},"lanes":[]})
        } else {
            let mut c = read(&f)?;
            if key(lane)? == "coordinator" || !equal_origin(&c, a) {
                return Err("reserved lane or mismatched server binding".into());
            }
            if c["coordinator"]["sessionId"] == a.session
                || c["lanes"]
                    .as_array()
                    .into_iter()
                    .flatten()
                    .any(|v| v["name"] == lane || v["sessionId"] == a.session)
            {
                return Err("duplicate or remapped lane refused".into());
            }
            r["name"] = lane.into();
            r["title"] = native["title"].clone();
            r["adoptedAt"] = now().into();
            r["excludedSessionIds"] = json!([]);
            c["lanes"].as_array_mut().ok_or("invalid config")?.push(r);
            c
        };
        if initializing {
            for n in ["reports", "dispatch", "status", "receipts"] {
                fs::create_dir_all(d.join(n)).map_err(|_| "cannot create project directories")?
            }
        }
        put(&f, &c)?;
        return Ok((c.take(), true));
    }
    let c = read(&f)?;
    if c["schemaVersion"] != 1 {
        return Err("unsupported project version".into());
    }
    if op == "lane-status" {
        let role = key(get(o, "--lane")?)?;
        route(&c, role)?;
        let row = json!({"lane":role,"at":now(),"note":get(o,"--note")?});
        put(&d.join("status").join(format!("{role}.json")), &row)?;
        return Ok((row, true));
    }
    if op == "monitor" || (op == "status" && !o.contains_key("--lane")) {
        let mut items = vec![];
        for role in c["lanes"]
            .as_array()
            .into_iter()
            .flatten()
            .filter_map(|v| v["name"].as_str())
        {
            if op == "monitor" {
                let v = route(&c, role)
                    .and_then(|a| {
                        crate::native_ops::monitor(
                            &a,
                            c["policy"]["stuckMinutes"].as_u64().unwrap_or(30),
                        )
                    })
                    .unwrap_or_else(|e| json!([{"state":"error","detail":e}]));
                for row in v.as_array().into_iter().flatten() {
                    let mut row = row.clone();
                    row["lane"] = role.into();
                    items.push(row)
                }
                continue;
            }
            let v = route(&c, role)
                .and_then(|a| crate::native_ops::run("status", &a, &d, "", "", false))
                .unwrap_or_else(|e| json!({"state":"error","detail":e}));
            items.push(json!({"lane":role,"activity":v}));
        }
        return Ok((json!(items), true));
    }
    if op == "send-session" {
        let id = get(o, "--session")?;
        let dr = get(o, "--directory")?;
        let mut names = vec!["coordinator"];
        names.extend(
            c["lanes"]
                .as_array()
                .into_iter()
                .flatten()
                .filter_map(|v| v["name"].as_str()),
        );
        let mut matches = names.iter().filter(|name| {
            route(&c, name).ok().is_some_and(|a| {
                a.session == id
                    && a.route["directory"]
                        .as_str()
                        .is_some_and(|x| crate::same_dir(x, dr))
            })
        });
        let to = matches
            .next()
            .ok_or("unregistered exact session/directory")?;
        if matches.next().is_some() {
            return Err("ambiguous session mapping".into());
        }
        let mid = o
            .get("--id")
            .cloned()
            .map(Ok)
            .unwrap_or_else(relay::random_id)?;
        let r = dispatch(&d, &c, o, from, to, get(o, "--text")?, &mid)?;
        return Ok((
            r.clone(),
            matches!(
                r["state"].as_str(),
                Some("accepted" | "accepted-reconciled")
            ),
        ));
    }
    if matches!(
        op,
        "cleanup" | "evidence-release" | "run-detached" | "receipt"
    ) {
        return Ok((crate::project_files::run(op, &d, o)?, true));
    }
    if op.starts_with("supervise-") {
        return supervisor(op, o, &d, &c);
    }
    if matches!(op, "attach" | "resume" | "discover" | "abort") {
        let a = route(&c, lane)?;
        if op == "abort" {
            allow(&d, &c, lane, o, "--target-revision")?
        }
        return Ok((
            crate::native_ops::run(
                if op == "abort" { "interrupt" } else { op },
                &a,
                &d,
                "",
                "",
                o.contains_key("--yes"),
            )?,
            true,
        ));
    }
    if op == "reconcile" {
        return Ok((relay::lookup(&d, get(o, "--id")?)?, true));
    }
    if matches!(
        op,
        "lane-control"
            | "lane-takeover"
            | "lane-pause"
            | "lane-resume"
            | "lane-return"
            | "lane-close"
    ) {
        let mut v = control(&d, &c, lane)?;
        if op == "lane-control" {
            return Ok((v, true));
        }
        revision(&v, o, "--target-revision")?;
        if v["closed"] == true {
            return Err("lane is closed".into());
        }
        let reason = get(o, "--note")?;
        let mut event = json!({"action":op,"reason":reason,"at":now()});
        match op {
            "lane-close" => {
                let mut remaining = vec![];
                let tasks = d.join("assignments");
                no_links(&tasks)?;
                if tasks.exists() {
                    for e in fs::read_dir(tasks).map_err(|_| "cannot inspect lane assignments")? {
                        let p = e.map_err(|_| "invalid lane record")?.path();
                        if p.extension().is_some_and(|x| x == "json") {
                            let a = read(&p)?;
                            if (lane == "coordinator" || a["lane"] == lane)
                                && (!matches!(a["status"].as_str(), Some("accepted" | "closed"))
                                    || a["questions"]
                                        .as_array()
                                        .into_iter()
                                        .flatten()
                                        .any(|q| q["state"] == "open"))
                            {
                                remaining.push(a["taskId"].clone())
                            }
                        }
                    }
                }
                let next = if remaining.is_empty() {
                    None
                } else {
                    let to = get(o, "--to")?;
                    if to == lane {
                        return Err("unfinished work needs a distinct named owner".into());
                    }
                    Some(route(&c, to)?)
                };
                v["closure"] = json!({"remaining":remaining,"nextOwner":next,"evidence":evidence(get(o,"--evidence")?)?,"nativeSessionDeleted":false});
                v["closed"] = true.into();
                v["owner"] = "released".into();
                v["paused"] = true.into();
            }
            "lane-takeover" => {
                v["owner"] = "human".into();
                v["paused"] = true.into()
            }
            "lane-pause" => v["paused"] = true.into(),
            "lane-resume" => {
                if v["owner"] != "automation" {
                    return Err("evidence-backed return required".into());
                }
                v["paused"] = false.into()
            }
            _ => {
                if v["owner"] != "human" {
                    return Err("lane is not under human control".into());
                }
                event["evidence"] = evidence(get(o, "--evidence")?)?;
                v["owner"] = "automation".into();
                v["paused"] = true.into()
            }
        }
        v["revision"] = (v["revision"].as_u64().unwrap() + 1).into();
        v["history"]
            .as_array_mut()
            .ok_or("invalid control history")?
            .push(event);
        put(&d.join("controls").join(format!("{lane}.json")), &v)?;
        return Ok((v, true));
    }
    if matches!(op, "read" | "verify-route" | "activity" | "status") {
        let a = route(&c, lane)?;
        let n = Native::pinned(&a, 30)?;
        let session = n.get(n.base.clone())?;
        if op == "verify-route" {
            return Ok((json!({"target":a,"session":session}), true));
        }
        let mut u = n.url("message");
        u.set_query(Some("limit=50&order=desc"));
        let v = n.get(u)?;
        if op == "read" {
            return Ok((v, true));
        }
        let parts = v
            .as_array()
            .into_iter()
            .flatten()
            .flat_map(|x| x["parts"].as_array().into_iter().flatten());
        let pending: Vec<_> = parts
            .filter(|x| {
                x["type"] == "tool"
                    && matches!(
                        x["state"]["status"].as_str(),
                        Some(
                            "pending" | "streaming" | "running" | "waiting" | "permission" | "ask"
                        )
                    )
            })
            .map(|x| x["tool"].clone())
            .collect();
        let status = session
            .pointer("/state/type")
            .or(session.pointer("/status/type"))
            .or(session.get("state"))
            .and_then(Value::as_str)
            .unwrap_or("unknown");
        return Ok((
            json!({"target":a,"state":status,"safeToNudge":status=="idle"&&pending.is_empty(),"pendingTools":pending}),
            true,
        ));
    }
    if op == "send" {
        get(o, "--lane")?;
        let id = o
            .get("--id")
            .cloned()
            .map(Ok)
            .unwrap_or_else(relay::random_id)?;
        let v = dispatch(&d, &c, o, from, lane, get(o, "--text")?, &id)?;
        let ok = matches!(
            v["state"].as_str(),
            Some("accepted" | "accepted-reconciled")
        );
        return Ok((v, ok));
    }
    task(op, o, &c, &d)
}

fn supervisor(op: &str, o: &Args, d: &Path, c: &Value) -> Result<(Value, bool)> {
    let id = key(get(o, "--task")?)?;
    let a = read(&d.join("assignments").join(format!("{id}.json")))?;
    if a["runtime"] != "oc-toolkit-rust" {
        return Err("cannot arm or mutate an existing legacy supervisor".into());
    }
    let file = d.join("rust-supervision").join(format!("{id}.json"));
    no_links(&file)?;
    let t = chrono::DateTime::<chrono::Utc>::from(std::time::SystemTime::now()).timestamp();
    if op == "supervise-arm" {
        if a["status"] != "active" || file.exists() {
            return Err("supervision requires an active task with no existing guard".into());
        }
        let ends = chrono::DateTime::parse_from_rfc3339(get(o, "--until")?)
            .map_err(|_| "invalid guard expiry")?
            .timestamp();
        let max: u32 = get(o, "--max")?
            .parse()
            .map_err(|_| "invalid guard bound")?;
        if ends <= t || ends > t + 86400 * 31 || !(1..=100).contains(&max) {
            return Err("finite supervision expiry and 1-100 wakes required".into());
        }
        let v = json!({"taskId":id,"state":"active","expires":ends,"max":max,"next":t+1800,"attempts":0,"lastId":null,"controls":a["controls"],"pinned":a["pinned"]});
        put(&file, &v)?;
        return Ok((v, true));
    }
    let mut v = read(&file)?;
    if v["taskId"] != id {
        return Err("wrong guard record".into());
    }
    if op == "supervise-start" && v["state"] == "active" {
        if !v["launchToken"].is_null() {
            return Err("guard already has a launch reservation; inspect its status".into());
        }
        let token = relay::random_id()?;
        v["launchToken"] = token.clone().into();
        put(&file, &v)?;
        let exe = std::env::current_exe().map_err(|_| "Rust guard executable unavailable")?;
        let argv: Vec<std::ffi::OsString> = vec![
            "coord".into(),
            "supervise-run".into(),
            "--task".into(),
            id.into(),
            "--project".into(),
            d.parent()
                .ok_or("missing project directory")?
                .as_os_str()
                .to_owned(),
            "--runner-token".into(),
            token.into(),
        ];
        let pid = crate::project_files::spawn_detached(&exe, &argv)
            .map_err(|_| "guard launch unconfirmed; inspect reservation")?;
        v["launcherPid"] = pid.into();
        put(&file, &v)?;
        return Ok((v, true));
    }
    if op == "supervise-status" || v["state"] != "active" {
        let runner = file.with_extension("runner");
        no_links(&runner)?;
        v["runnerLockHeld"] = match fs::OpenOptions::new().read(true).write(true).open(runner) {
            Ok(f) => match f.try_lock() {
                Ok(()) => false.into(),
                Err(std::fs::TryLockError::WouldBlock) => true.into(),
                Err(_) => Value::Null,
            },
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => false.into(),
            Err(_) => Value::Null,
        };
        return Ok((v, true));
    }
    if op == "supervise-stop" || !matches!(a["status"].as_str(), Some("active" | "waiting-answer"))
    {
        v["state"] = "stopped".into()
    } else if op != "supervise-once" {
        return Err("unknown supervision operation".into());
    } else if t >= v["expires"].as_i64().ok_or("missing expiry")? {
        v["state"] = "expired".into()
    } else if [
        ("coordinator", "coordinatorRevision"),
        (a["lane"].as_str().ok_or("missing lane")?, "laneRevision"),
    ]
    .into_iter()
    .any(|(role, rev)| {
        control(d, c, role).map_or(true, |x| {
            x["owner"] != "automation"
                || x["closed"] == true
                || x["paused"] != false
                || x["revision"] != v["controls"][rev]
        })
    }) {
        v["state"] = "ownership-changed".into()
    } else if t >= v["next"].as_i64().ok_or("missing next check")? {
        let n = v["attempts"].as_u64().ok_or("invalid wake count")?;
        v["next"] = (t + 1800).into();
        put(&file, &v)?;
        if n >= v["max"].as_u64().ok_or("invalid wake bound")? {
            v["state"] = "exhausted".into()
        } else if v["lastId"].as_str().is_some_and(|last| {
            relay::lookup(d, last).ok().is_none_or(|r| {
                !matches!(
                    r["state"].as_str(),
                    Some("accepted" | "accepted-reconciled")
                )
            })
        }) {
            v["state"] = "needs-reconciliation".into()
        } else {
            let lane = a["lane"].as_str().ok_or("missing lane")?;
            let target = route(c, lane)?;
            let source = route(c, "coordinator")?;
            if json!(target) != v["pinned"]["lane"] || json!(source) != v["pinned"]["coordinator"] {
                v["state"] = "route-changed".into()
            } else if a["status"] == "waiting-answer" {
                let qs: Vec<_> = a["questions"]
                    .as_array()
                    .into_iter()
                    .flatten()
                    .filter(|q| q["state"] == "open")
                    .collect();
                v["lastCheck"] = "waiting for one named answer/deadline".into();
                if let [q] = qs.as_slice()
                    && q["dueAt"]
                        .as_str()
                        .and_then(|x| chrono::DateTime::parse_from_rfc3339(x).ok())
                        .is_some_and(|x| x.timestamp() <= t)
                    && !v["questionEscalations"]
                        .as_array()
                        .into_iter()
                        .flatten()
                        .any(|x| x == &q["questionId"])
                {
                    let to = q["to"].as_str().ok_or("missing question recipient")?;
                    let from = q["from"].as_str().ok_or("missing question sender")?;
                    let dst = route(c, to)?;
                    let src = route(c, from)?;
                    if q["target"] != json!(dst) || q["source"] != json!(src) {
                        v["state"] = "question-route-changed".into()
                    } else if crate::native_ops::run("status", &dst, d, "", "", false)
                        .ok()
                        .is_some_and(|x| x["safeToNudge"] == true)
                    {
                        let mut args = o.clone();
                        for (k, field) in [
                            ("--source-revision", "sourceRevision"),
                            ("--target-revision", "targetRevision"),
                        ] {
                            args.insert(
                                k.into(),
                                q[field]
                                    .as_u64()
                                    .ok_or("missing captured question control")?
                                    .to_string(),
                            );
                        }
                        allow(d, c, from, &args, "--source-revision")?;
                        allow(d, c, to, &args, "--target-revision")?;
                        let mid = format!(
                            "guard_{}",
                            relay::fingerprint(&json!([id, "due", &q["questionId"]]))
                        );
                        if v["questionEscalations"].is_null() {
                            v["questionEscalations"] = json!([])
                        }
                        v["questionEscalations"]
                            .as_array_mut()
                            .ok_or("invalid escalation record")?
                            .push(q["questionId"].clone());
                        v["attempts"] = (n + 1).into();
                        v["lastId"] = mid.clone().into();
                        put(&file, &v)?;
                        let r = dispatch(
                            d,
                            c,
                            &args,
                            from,
                            to,
                            &format!(
                                "Task {id} is waiting on your overdue question {}. Record an answer on the pinned task.",
                                q["questionId"]
                            ),
                            &mid,
                        )?;
                        v["lastCheck"] = r["state"].clone();
                        if !matches!(
                            r["state"].as_str(),
                            Some("accepted" | "accepted-reconciled")
                        ) {
                            v["state"] = "needs-reconciliation".into()
                        }
                    }
                }
            } else if crate::native_ops::run("status", &target, d, "", "", false)?["safeToNudge"]
                == true
            {
                let mut args = o.clone();
                for (k, field) in [
                    ("--source-revision", "coordinatorRevision"),
                    ("--target-revision", "laneRevision"),
                ] {
                    args.insert(
                        k.into(),
                        v["controls"][field]
                            .as_u64()
                            .ok_or("missing captured revision")?
                            .to_string(),
                    );
                }
                allow(d, c, "coordinator", &args, "--source-revision")?;
                allow(d, c, lane, &args, "--target-revision")?;
                let mid = format!("guard_{}", relay::fingerprint(&json!([id, n + 1])));
                v["attempts"] = (n + 1).into();
                v["lastId"] = mid.clone().into();
                put(&file, &v)?;
                let r = dispatch(
                    d,
                    c,
                    &args,
                    "coordinator",
                    lane,
                    &format!(
                        "Check task {id}. Report evidence, a blocker, or an open question to its pinned coordinator."
                    ),
                    &mid,
                )?;
                v["lastCheck"] = r["state"].clone();
                if !matches!(
                    r["state"].as_str(),
                    Some("accepted" | "accepted-reconciled")
                ) {
                    v["state"] = "needs-reconciliation".into()
                }
            } else {
                v["lastCheck"] = "native activity busy or unobservable".into()
            }
        }
    }
    put(&file, &v)?;
    Ok((v, true))
}

fn task(op: &str, o: &Args, c: &Value, d: &Path) -> Result<(Value, bool)> {
    let id = key(get(o, "--task")?)?;
    let file = d.join("assignments").join(format!("{id}.json"));
    no_links(&file)?;
    let from = o.get("--from").map_or("coordinator", String::as_str);
    let stamp = now();
    if op == "assign" {
        let lane = key(get(o, "--lane")?)?;
        if from != "coordinator" || lane == "coordinator" || file.exists() {
            return Err("coordinator must use a fresh task and a distinct exact lane".into());
        }
        allow(d, c, from, o, "--source-revision")?;
        allow(d, c, lane, o, "--target-revision")?;
        let src = route(c, from)?;
        let dst = route(c, lane)?;
        let brief = evidence(get(o, "--evidence")?)?;
        let summary = get(o, "--text")?;
        let mut body = format!(
            "Task {id}\n{summary}\nOwnership: {}\nOutcome: {}\nAcceptance: {}\nBrief: {}\nReturn report to coordinator for task {id}.",
            get(o, "--ownership")?,
            get(o, "--outcome")?,
            get(o, "--acceptance")?,
            get(o, "--evidence")?
        );
        let mut a = json!({"schemaVersion":1,"runtime":"oc-toolkit-rust","taskId":id,"lane":lane,"role":get(o,"--role")?,"ownership":get(o,"--ownership")?,"outcome":get(o,"--outcome")?,"acceptance":get(o,"--acceptance")?,"briefEvidence":brief,"summary":summary,
            "coordinator":{"sessionId":src.session,"directory":src.route["directory"]},"laneRoute":{"sessionId":dst.session,"directory":dst.route["directory"]},
            "pinned":{"coordinator":src,"lane":dst},"questions":[],"controls":{"coordinatorRevision":control(d,c,from)?["revision"],"laneRevision":control(d,c,lane)?["revision"]},
            "status":"dispatching","dispatchState":"pending","createdAt":stamp,"updatedAt":stamp});
        let pred = o.get("--predecessor").map(|s| key(s)).transpose()?;
        let mut parent = if let Some(p) = pred {
            let v = read(&d.join("assignments").join(format!("{p}.json")))?;
            if v["runtime"] != "oc-toolkit-rust"
                || v["status"] != "handoff-ready"
                || v["handoff"]["nextOwner"] != json!(dst)
                || v["handoff"]["recipientRole"] != lane
                || v["handoff"]["acceptance"]["ownershipRevision"]
                    != control(d, c, lane)?["revision"]
                || !v["handoff"]["successorTaskId"].is_null()
            {
                return Err(
                    "handoff not released to this exact lane/revision, or already claimed".into(),
                );
            }
            Some(v)
        } else {
            None
        };
        let workspace = Path::new(dst.route["directory"].as_str().ok_or("missing workspace")?);
        let mut claims = vec![];
        let files: Vec<String> = if let Some(x) = o.get("--owned-files") {
            serde_json::from_str(x)
                .map_err(|_| "--owned-files requires an array of exact file paths")?
        } else if let Some(v) = &parent {
            serde_json::from_value(v["context"].get("ownedFiles").cloned().unwrap_or(json!([])))
                .map_err(|_| "invalid predecessor claims")?
        } else {
            vec![]
        };
        for f in files {
            let p = Path::new(&f);
            if f.trim().is_empty()
                || p.components()
                    .any(|c| matches!(c, std::path::Component::ParentDir))
                || f.contains(['*', '?'])
            {
                return Err("use exact workspace-relative or absolute file paths".into());
            }
            let full = workspace.join(p);
            no_links(&full)?;
            if full.strip_prefix(workspace).is_err() || full == workspace || full.is_dir() {
                return Err("write claim outside workspace or not a file".into());
            }
            claims.push(full)
        }
        let folder = d.join("assignments");
        no_links(&folder)?;
        if !claims.is_empty() && folder.exists() {
            for entry in fs::read_dir(&folder).map_err(|_| "cannot inspect file claims")? {
                let path = entry.map_err(|_| "invalid assignment entry")?.path();
                if path.extension().is_some_and(|x| x == "json") {
                    let other = read(&path)?;
                    if other["status"] == "closed" || pred.is_some_and(|p| other["taskId"] == p) {
                        continue;
                    }
                    if other["context"]["ownedFiles"]
                        .as_array()
                        .into_iter()
                        .flatten()
                        .filter_map(Value::as_str)
                        .any(|x| {
                            claims
                                .iter()
                                .any(|p| p.to_str().is_some_and(|y| crate::same_dir(x, y)))
                        })
                    {
                        return Err("file already claimed by another assignment".into());
                    }
                }
            }
        }
        a["context"] = json!({"ownedFiles":claims,"step":o.get("--step").map_or(summary,String::as_str),"planRef":o.get("--plan-ref").map_or(get(o,"--evidence")?,String::as_str)});
        a["constraints"] = json!(o.get("--constraints"));
        if let Some(p) = parent.as_mut() {
            let predecessor = pred.unwrap();
            a["predecessor"] = json!({"taskId":predecessor,"handoff":p["handoff"],"sourceContext":p["context"],"unresolvedQuestions":obligations(p)});
            body.push_str(&format!("\nTargeted handoff: {predecessor}. Review the saved scope and inherited obligations before dependent work."));
            p["handoff"]["successorTaskId"] = id.into();
            put(&folder.join(format!("{predecessor}.json")), p)?;
        }
        put(&file, &a)?;
        if let Err(e) = pin(&dst).and_then(|_| pin(&src)) {
            a["dispatchState"] = "validation-failed".into();
            a["status"] = "blocked".into();
            put(&file, &a)?;
            return Err(e);
        }
        let r = dispatch(d, c, o, from, lane, &body, &format!("assign_{id}"))?;
        a["dispatchState"] = r["state"].clone();
        a["dispatchReceipt"] = r["receipt"].clone();
        let ok = matches!(
            r["state"].as_str(),
            Some("accepted" | "accepted-reconciled")
        );
        a["status"] = if ok && obligations(&a).is_empty() {
            "active"
        } else {
            "blocked"
        }
        .into();
        put(&file, &a)?;
        return Ok((a, ok));
    }
    let mut a = read(&file)?;
    if op == "assignment-status" && !o.contains_key("--status") {
        return Ok((a, true));
    }
    if op == "assignment-migrate" {
        return migrate(o, c, d, &file, a);
    }
    if a["runtime"] != "oc-toolkit-rust" {
        return Err("existing legacy assignment retained; migration of its control/supervision record is required before mutation".into());
    }
    let lane = a["lane"].as_str().ok_or("invalid saved lane")?.to_owned();
    for (name, k) in [(lane.as_str(), "lane"), ("coordinator", "coordinator")] {
        if json!(route(c, name)?) != a["pinned"][k] {
            return Err("role route changed since assignment".into());
        }
    }
    let state = a["status"]
        .as_str()
        .ok_or("invalid assignment state")?
        .to_owned();
    let open = !obligations(&a).is_empty();
    if from != "coordinator" && from != lane && op != "task-answer" && op != "handoff-accept" {
        return Err("not a participating role".into());
    }
    allow(d, c, from, o, "--source-revision")?;
    if matches!(state.as_str(), "closed" | "accepted" | "handoff-ready")
        && !matches!(op, "handoff-accept" | "assignment-close")
    {
        return Err("assignment is closed for this operation".into());
    }
    let notify = |s: &str, r: &str, body: &str, kind: &str| -> Result<Value> {
        let ident = relay::fingerprint(&json!([id, kind]));
        dispatch(d, c, o, s, r, body, &format!("task_{ident}"))
    };
    let mut ok = true;
    match op {
        "assignment-reconcile" => {
            let prev = a["dispatchState"].clone();
            let r = if a["migration"].is_object() {
                old_receipt(d, &route(c, &lane)?, &a["dispatchReceipt"])?
            } else {
                relay::lookup(d, &format!("assign_{id}"))?
            };
            a["dispatchState"] = r["state"].clone();
            if matches!(state.as_str(), "dispatching" | "blocked")
                && !matches!(prev.as_str(), Some("accepted" | "accepted-reconciled"))
                && a["report"].is_null()
                && !open
                && matches!(
                    r["state"].as_str(),
                    Some("accepted" | "accepted-reconciled")
                )
            {
                a["status"] = "active".into()
            }
        }
        "report-reconcile" | "report-retry" => {
            if from != lane || a["report"].is_null() {
                return Err("requires the assigned lane and its durable report".into());
            }
            let mid = format!("task_{}", relay::fingerprint(&json!([id, "report"])));
            if a["migration"]["legacyReport"] == true {
                let r = old_receipt(d, &route(c, "coordinator")?, &a["report"]["receipt"])?;
                if !matches!(
                    r["state"].as_str(),
                    Some("accepted" | "accepted-reconciled")
                ) {
                    return Ok((r, false));
                }
                a["report"]["dispatchState"] = r["state"].clone();
                put(&file, &a)?;
                return Ok((a, true));
            }
            let file = d.join("messages").join(format!("{mid}.json"));
            no_links(&file)?;
            let r = if file
                .try_exists()
                .map_err(|_| "cannot inspect report reservation")?
            {
                relay::lookup(d, &mid)?
            } else {
                if op != "report-retry" || a["report"]["dispatchState"] != "pending" {
                    return Err(
                        "no prior receipt to reconcile; do not resubmit an uncertain report".into(),
                    );
                }
                let rep = &a["report"];
                let text = rep["summary"].as_str().ok_or("missing report summary")?;
                let status = rep["status"].as_str().ok_or("missing report status")?;
                let path = rep["evidence"]["path"]
                    .as_str()
                    .ok_or("missing evidence path")?;
                if evidence(path)? != rep["evidence"] {
                    return Err("report evidence changed; no dispatch".into());
                }
                notify(
                    from,
                    "coordinator",
                    &format!("{status}: {text}\nEvidence: {path}"),
                    "report",
                )?
            };
            a["report"]["dispatchState"] = r["state"].clone();
            a["report"]["receipt"] = r["receipt"].clone();
            ok = matches!(
                r["state"].as_str(),
                Some("accepted" | "accepted-reconciled")
            );
        }
        "assignment-status" => {
            if from != "coordinator"
                || !a["report"].is_null()
                || !matches!(state.as_str(), "active" | "blocked" | "waiting-answer")
            {
                return Err("assignment state cannot be rewritten".into());
            }
            allow(d, c, &lane, o, "--target-revision")?;
            let to = get(o, "--status")?;
            if !matches!(to, "active" | "blocked" | "clarification")
                || to == "active"
                    && (open
                        || !matches!(
                            a["dispatchState"].as_str(),
                            Some("accepted" | "accepted-reconciled")
                        ))
            {
                return Err("invalid task transition".into());
            }
            a["status"] = to.into();
            a["note"] = get(o, "--note")?.into()
        }
        "task-ack" => {
            if from != lane || state != "active" || !a["acknowledgment"].is_null() {
                return Err(
                    "one substantive acknowledgment by the assigned lane is required".into(),
                );
            }
            a["acknowledgment"] = json!({"at":stamp,"text":get(o,"--text")?,"role":from})
        }
        "task-pause" => {
            if !matches!(state.as_str(), "active" | "waiting-answer") {
                return Err("assignment is not active".into());
            }
            a["status"] = "paused".into();
            a["pause"] = json!({"at":stamp,"reason":get(o,"--note")?})
        }
        "task-resume" => {
            if !matches!(state.as_str(), "paused" | "waiting-answer" | "blocked")
                || open
                || !a["report"].is_null()
                || !matches!(
                    a["dispatchState"].as_str(),
                    Some("accepted" | "accepted-reconciled")
                )
            {
                return Err(
                    "cannot resume assignment with unresolved evidence, delivery or obligations"
                        .into(),
                );
            }
            allow(
                d,
                c,
                &lane,
                o,
                if from == lane {
                    "--source-revision"
                } else {
                    "--target-revision"
                },
            )?;
            a["note"] = get(o, "--note")?.into();
            a["status"] = "active".into()
        }
        "task-ask" => {
            if !matches!(state.as_str(), "active" | "waiting-answer") {
                return Err("inactive assignment".into());
            }
            let q = key(get(o, "--question")?)?;
            let to = get(o, "--to")?;
            let text = get(o, "--text")?;
            let due = get(o, "--due")?;
            chrono::DateTime::parse_from_rfc3339(due).map_err(|_| "invalid due date")?;
            let qs = a["questions"].as_array_mut().ok_or("invalid questions")?;
            if qs.iter().any(|x| x["questionId"] == q) {
                return Err("question ID already used".into());
            }
            qs.push(json!({"questionId":q,"from":from,"to":to,"target":route(c,to)?,"source":route(c,from)?,"sourceRevision":control(d,c,from)?["revision"],"targetRevision":control(d,c,to)?["revision"],"dueAt":due,"reason":get(o,"--note")?,"text":text,"state":"open","dispatchState":"pending"}));
            let i = qs.len() - 1;
            a["status"] = "waiting-answer".into();
            put(&file, &a)?;
            let sent = notify(from, to, text, &format!("ask:{q}"))?;
            a["questions"][i]["dispatchState"] = sent["state"].clone();
            ok = sent["state"] == "accepted"
        }
        "task-answer" | "task-waive" => {
            let q = get(o, "--question")?;
            if op == "task-waive"
                && let Some(origin) = o.get("--origin-task")
            {
                let rows = obligations(&a);
                if from != "coordinator"
                    || rows
                        .iter()
                        .filter(|v| {
                            v["taskId"] == origin.as_str()
                                && v["questionId"] == q
                                && v["kind"] == "inherited-question"
                        })
                        .count()
                        != 1
                {
                    return Err("no uniquely matching inherited obligation".into());
                }
                let row = json!({"originTaskId":origin,"questionId":q,"at":stamp,"nextOwner":route(c,get(o,"--to")?)?,"reason":get(o,"--note")?,"evidence":evidence(get(o,"--evidence")?)?});
                if a["inheritedDispositions"].is_null() {
                    a["inheritedDispositions"] = json!([])
                }
                a["inheritedDispositions"]
                    .as_array_mut()
                    .ok_or("invalid obligation record")?
                    .push(row);
                a["updatedAt"] = stamp.into();
                put(&file, &a)?;
                return Ok((a, true));
            }
            let i = a["questions"]
                .as_array()
                .ok_or("invalid questions")?
                .iter()
                .position(|v| v["questionId"] == q && v["state"] == "open")
                .ok_or("no such open question")?;
            if op == "task-waive" {
                if from != "coordinator" {
                    return Err("only coordinator may waive a question".into());
                }
                a["questions"][i]["waiver"] = json!({"nextOwner":route(c,get(o,"--to")?)?,"reason":get(o,"--note")?,"evidence":evidence(get(o,"--evidence")?)?});
                a["questions"][i]["state"] = "waived".into()
            } else {
                if a["questions"][i]["to"] != from
                    || a["questions"][i]["target"] != json!(route(c, from)?)
                {
                    return Err("not the pinned answering role".into());
                }
                let to = a["questions"][i]["from"]
                    .as_str()
                    .ok_or("missing asker")?
                    .to_owned();
                let text = get(o, "--text")?;
                a["questions"][i]["answer"] =
                    json!({"at":stamp,"text":text,"dispatchState":"pending"});
                a["questions"][i]["state"] = "answered".into();
                put(&file, &a)?;
                let sent = notify(from, &to, text, &format!("answer:{q}"))?;
                a["questions"][i]["answer"]["dispatchState"] = sent["state"].clone();
                ok = sent["state"] == "accepted"
            }
        }
        "report" => {
            let state = get(o, "--status")?;
            if from != lane
                || !matches!(state, "done" | "blocked" | "clarification")
                || !a["report"].is_null()
                || !matches!(
                    a["status"].as_str(),
                    Some("active" | "waiting-answer" | "blocked")
                )
                || state == "done" && open
            {
                return Err("report conflicts with task status, obligations or ownership".into());
            }
            let text = get(o, "--text")?;
            let ev = evidence(get(o, "--evidence")?)?;
            a["status"] = state.into();
            a["terminalAt"] = stamp.clone().into();
            a["report"] = json!({"summary":text,"status":state,"evidence":ev,"reportedAt":stamp,"dispatchState":"pending"});
            put(&file, &a)?;
            stop_task_guard(d, id, "terminal report recorded")?;
            let sent = notify(
                from,
                "coordinator",
                &format!("{state}: {text}\nEvidence: {}", get(o, "--evidence")?),
                "report",
            )?;
            a["report"]["dispatchState"] = sent["state"].clone();
            a["report"]["receipt"] = sent["receipt"].clone();
            ok = sent["state"] == "accepted"
        }
        "task-accept" => {
            if from != "coordinator" || state != "done" || a["report"].is_null() || open {
                return Err("acceptance requires a done report and resolved obligations".into());
            }
            a["acceptanceReview"] = json!({"reason":get(o,"--note")?,"evidence":evidence(get(o,"--evidence")?)?,"at":stamp});
            a["status"] = "accepted".into()
        }
        "assignment-stop" => {
            if from != "coordinator" {
                return Err("only coordinator may stop the assignment".into());
            }
            a["stop"] =
                json!({"reason":get(o,"--note")?,"at":stamp,"nativeExecutionStopped":false});
            a["status"] = "stopped".into()
        }
        "assignment-close" | "assignment-handoff" => {
            if from != "coordinator"
                || !matches!(
                    state.as_str(),
                    "done" | "blocked" | "clarification" | "stopped" | "accepted"
                )
            {
                return Err("close or handoff requires terminal work".into());
            }
            let successor = if open || op == "assignment-handoff" {
                Some(route(c, get(o, "--to")?)?)
            } else {
                None
            };
            let row = json!({"at":stamp,"reason":get(o,"--note")?,"summary":get(o,"--text")?,"evidence":evidence(get(o,"--evidence")?)?,"nextOwner":successor,"recipientRole":o.get("--to"),"questions":a["questions"],"nativeExecutionStopped":false});
            if op == "assignment-close" {
                a["closure"] = row;
                a["status"] = "closed".into()
            } else {
                a["handoff"] = row;
                a["status"] = "handoff-ready".into()
            }
        }
        "handoff-accept" => {
            if state != "handoff-ready"
                || a["handoff"]["recipientRole"] != from
                || a["handoff"]["nextOwner"] != json!(route(c, from)?)
                || !a["handoff"]["acceptance"].is_null()
                || get(o, "--status")? != "execution-released"
            {
                return Err("pinned successor and explicit execution release required".into());
            }
            a["handoff"]["acceptance"] = json!({"at":stamp,"reason":get(o,"--note")?,"evidence":evidence(get(o,"--evidence")?)?,"ownershipRevision":control(d,c,from)?["revision"],"successorDispatched":false})
        }
        _ => return Err(format!("unsupported Rust coordination operation: {op}")),
    }
    a["updatedAt"] = stamp.into();
    put(&file, &a)?;
    if !matches!(a["status"].as_str(), Some("active" | "waiting-answer")) {
        stop_task_guard(d, id, "task no longer active")?
    }
    Ok((a, ok))
}
fn stop_task_guard(d: &Path, id: &str, reason: &str) -> Result<()> {
    let f = d.join("rust-supervision").join(format!("{id}.json"));
    no_links(&f)?;
    if f.try_exists().map_err(|_| "cannot inspect supervisor")? {
        let mut v = read(&f)?;
        if v["taskId"] != id {
            return Err("wrong supervision record".into());
        }
        if v["state"] == "active" {
            v["state"] = "stopped".into();
            v["lastCheck"] = reason.into();
            v["stoppedAt"] = now().into();
            put(&f, &v)?
        }
    }
    Ok(())
}
fn obligations(a: &Value) -> Vec<Value> {
    let mut v:Vec<_>=a["questions"].as_array().into_iter().flatten().filter(|q|q["state"]=="open").map(|q|json!({"taskId":a["taskId"],"questionId":q["questionId"],"kind":"question","nextOwner":q["to"]})).collect();
    for q in a["predecessor"]["unresolvedQuestions"]
        .as_array()
        .into_iter()
        .flatten()
    {
        let origin = q.get("taskId").unwrap_or(&a["predecessor"]["taskId"]);
        if !a["inheritedDispositions"]
            .as_array()
            .into_iter()
            .flatten()
            .any(|x| x["originTaskId"] == *origin && x["questionId"] == q["questionId"])
        {
            v.push(json!({"taskId":origin,"questionId":q["questionId"],"kind":"inherited-question","nextOwner":a["lane"]}))
        }
    }
    v
}

fn old_receipt(d: &Path, target: &Address, path: &Value) -> Result<Value> {
    let Some(path) = path.as_str().filter(|s| !s.is_empty()) else {
        return Ok(json!({"state":"no-receipt","resent":false}));
    };
    let p = Path::new(path);
    if p.parent() != Some(d.join("dispatch").as_path()) || p.extension().is_none_or(|s| s != "json")
    {
        return Err("legacy receipt outside the selected project".into());
    }
    no_links(p)?;
    if !p
        .try_exists()
        .map_err(|_| "cannot inspect legacy receipt")?
    {
        return Ok(json!({"state":"no-receipt","resent":false}));
    }
    let r = read(p)?;
    let m = r["marker"]
        .as_str()
        .and_then(|s| s.strip_prefix("[coord-msg:"))
        .and_then(|s| s.strip_suffix(']'))
        .filter(|s| s.len() == 32 && s.bytes().all(|c| c.is_ascii_hexdigit()))
        .ok_or("invalid legacy dispatch marker")?;
    if r["schemaVersion"] != 1
        || r["sessionId"] != target.session
        || r["directory"]
            .as_str()
            .zip(target.route["directory"].as_str())
            .is_none_or(|(x, y)| !crate::same_dir(x, y))
    {
        return Err("legacy receipt binding mismatch".into());
    }
    let state = match r["state"].as_str() {
        Some(v @ ("accepted" | "accepted-reconciled" | "rejected")) => v,
        Some("prepared" | "attempted" | "unknown" | "not-observed") => {
            if crate::observe(target, &format!("[coord-msg:{m}]"))
                .ok()
                .flatten()
                .is_some()
            {
                "accepted-reconciled"
            } else {
                "unknown"
            }
        }
        _ => return Err("unrecognized legacy receipt".into()),
    };
    Ok(json!({"state":state,"receipt":p,"resent":false}))
}
fn migrate(o: &Args, c: &Value, d: &Path, p: &Path, mut a: Value) -> Result<(Value, bool)> {
    let id = key(get(o, "--task")?)?;
    if a["runtime"] == "oc-toolkit-rust" {
        return Ok((json!({"taskId":id,"alreadyRust":true}), true));
    }
    if a["schemaVersion"] != 1
        || a["taskId"] != id
        || a.get("runtime").is_some()
        || !matches!(
            a["status"].as_str(),
            Some(
                "prepared"
                    | "dispatching"
                    | "active"
                    | "blocked"
                    | "waiting-answer"
                    | "paused"
                    | "stopped"
                    | "done"
                    | "clarification"
                    | "accepted"
                    | "closed"
                    | "handoff-ready"
            )
        )
    {
        return Err("unsupported legacy assignment; no files changed".into());
    }
    let lane = key(a["lane"].as_str().ok_or("missing legacy lane")?)?.to_owned();
    let target = route(c, &lane)?;
    let source = route(c, "coordinator")?;
    let check = |v: &Value, r: &Address| -> Result<()> {
        if v["sessionId"] != r.session
            || v["directory"]
                .as_str()
                .zip(r.route["directory"].as_str())
                .is_none_or(|(x, y)| !crate::same_dir(x, y))
        {
            return Err("legacy assignment does not match the exact project route".into());
        }
        Ok(())
    };
    check(&a["coordinator"], &source)?;
    check(&a["laneRoute"], &target)?;
    for (role, rev) in [
        (&*lane, "laneRevision"),
        ("coordinator", "coordinatorRevision"),
    ] {
        if a["controls"][rev] != control(d, c, role)?["revision"] {
            return Err("legacy control has changed; resolve ownership first".into());
        }
    }
    let sup = d.join("supervision").join(format!("{id}.json"));
    let lock = sup.with_extension("lock");
    no_links(&sup)?;
    no_links(&lock)?;
    if lock
        .try_exists()
        .map_err(|_| "cannot inspect legacy runner")?
        || sup
            .try_exists()
            .map_err(|_| "cannot inspect legacy supervisor")?
            && !matches!(
                read(&sup)?["status"].as_str(),
                Some("stopped" | "expired" | "terminal")
            )
    {
        return Err("stop and resolve the prior supervisor before migration".into());
    }
    if a["questions"].is_null() {
        a["questions"] = json!([])
    }
    for q in a["questions"]
        .as_array_mut()
        .ok_or("invalid legacy questions")?
    {
        let to = route(c, q["to"].as_str().ok_or("missing question owner")?)?;
        check(&q["toRoute"], &to)?;
        q["target"] = json!(to)
    }
    if a["handoff"].is_object() {
        let role = a["handoff"]["recipient"]["lane"]
            .as_str()
            .ok_or("legacy handoff missing exact recipient")?
            .to_owned();
        let recipient = route(c, &role)?;
        check(&a["handoff"]["recipient"], &recipient)?;
        a["handoff"]["recipientRole"] = role.into();
        a["handoff"]["nextOwner"] = json!(recipient)
    }
    let observed = old_receipt(d, &target, &a["dispatchReceipt"])?;
    let legacy_report = a["report"].is_object();
    if legacy_report {
        old_receipt(d, &source, &a["report"]["receipt"])?;
    }
    if matches!(
        a["dispatchState"].as_str(),
        Some("accepted" | "accepted-reconciled")
    ) && !matches!(
        observed["state"].as_str(),
        Some("accepted" | "accepted-reconciled")
    ) {
        return Err("legacy assignment admission lacks matching receipt evidence".into());
    }
    if !o.contains_key("--apply") {
        return Ok((
            json!({"taskId":id,"preview":true,"priorState":a["status"],"dispatchEvidence":observed,"change":"preserve original bytes and adopt exact pinned routes; no dispatch"}),
            true,
        ));
    }
    let raw = fs::read(p).map_err(|_| "cannot preserve prior assignment")?;
    let hash = format!("{:x}", Sha256::digest(&raw));
    let backup = d
        .join("migration-originals")
        .join(format!("{id}-{hash}.json"));
    no_links(&backup)?;
    fs::create_dir_all(backup.parent().unwrap())
        .map_err(|_| "cannot create migration backup directory")?;
    if backup
        .try_exists()
        .map_err(|_| "cannot inspect migration backup")?
    {
        if fs::read(&backup).map_err(|_| "cannot verify migration backup")? != raw {
            return Err("original backup mismatch".into());
        }
    } else {
        use std::io::Write;
        let mut f = fs::OpenOptions::new()
            .create_new(true)
            .write(true)
            .open(&backup)
            .map_err(|_| "cannot reserve migration backup")?;
        f.write_all(&raw)
            .and_then(|_| f.sync_all())
            .map_err(|_| "cannot persist migration backup")?
    }
    a["migration"] =
        json!({"original":backup,"sha256":hash,"at":now(),"legacyReport":legacy_report});
    a["runtime"] = "oc-toolkit-rust".into();
    a["pinned"] = json!({"lane":target,"coordinator":source});
    put(p, &a)?;
    Ok((a, true))
}
