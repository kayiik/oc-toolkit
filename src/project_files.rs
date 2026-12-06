//! Local project utilities. These take explicit operator arguments, never a
//! command from an incoming message, task body, receipt or report.
use crate::{
    Result,
    coord::{Args, no_links},
    relay,
};
use serde_json::{Value, json};
use sha2::{Digest, Sha256};
use std::{
    collections::HashSet,
    fs,
    path::{Path, PathBuf},
    process::{Command, Stdio},
    time::{Duration, SystemTime},
};
fn arg<'a>(o: &'a Args, k: &str) -> Result<&'a str> {
    o.get(k)
        .map(String::as_str)
        .ok_or_else(|| format!("supply {k}"))
}
fn stamp() -> String {
    chrono::DateTime::<chrono::Utc>::from(SystemTime::now()).to_rfc3339()
}
fn digest(p: &Path) -> Result<String> {
    no_links(p)?;
    let f = fs::File::open(p).map_err(|_| "missing evidence")?;
    let mut h = Sha256::new();
    std::io::copy(&mut std::io::BufReader::new(f), &mut h).map_err(|_| "cannot hash evidence")?;
    Ok(format!("{:x}", h.finalize()))
}
fn paths(v: &Value, out: &mut HashSet<PathBuf>) {
    match v {
        Value::String(s) if Path::new(s).is_absolute() => {
            out.insert(PathBuf::from(s));
        }
        Value::Array(a) => {
            for x in a {
                paths(x, out)
            }
        }
        Value::Object(o) => {
            for x in o.values() {
                paths(x, out)
            }
        }
        _ => {}
    }
}
fn inspect_tree(d: &Path, out: &mut HashSet<PathBuf>) -> Result<()> {
    no_links(d)?;
    if !d.exists() {
        return Ok(());
    }
    for e in fs::read_dir(d).map_err(|_| "cannot inspect managed references")? {
        let p = e.map_err(|_| "cannot inspect reference")?.path();
        no_links(&p)?;
        if p.is_dir() {
            inspect_tree(&p, out)?
        } else if p.extension().is_some_and(|x| x == "json") {
            let meta = fs::metadata(&p).map_err(|_| "missing managed record")?;
            if meta.len() > 4 << 20 {
                return Err("oversized reference record: refuse cleanup".into());
            }
            let v = load(&p)?;
            paths(&v, out)
        }
    }
    Ok(())
}
fn load(p: &Path) -> Result<Value> {
    no_links(p)?;
    serde_json::from_slice(&fs::read(p).map_err(|_| "missing receipt")?)
        .map_err(|_| "invalid local record".into())
}
fn report(p: &Path, reports: &Path) -> Result<()> {
    no_links(p)?;
    if p.parent() != Some(reports) || !p.is_file() {
        return Err("select a direct regular report file".into());
    }
    Ok(())
}
pub fn run(op: &str, d: &Path, o: &Args) -> Result<Value> {
    let reports = d.join("reports");
    let releases = d.join("evidence-releases-rust");
    no_links(&reports)?;
    no_links(&releases)?;
    if op == "receipt" {
        let p = PathBuf::from(arg(o, "--receipt")?);
        if p.parent() != Some(&d.join("receipts")) {
            return Err("receipt must belong to selected project".into());
        }
        return load(&p);
    }
    if op == "run-detached" {
        return detached(d, o);
    }
    let mut refs = HashSet::new();
    for s in [
        "assignments",
        "supervision",
        "rust-supervision",
        "receipts",
        "dispatch",
        "controls",
        "messages",
        "incoming",
    ] {
        inspect_tree(&d.join(s), &mut refs)?
    }
    let release = |p: &Path| {
        releases.join(format!(
            "{:x}.json",
            Sha256::digest(p.to_string_lossy().as_bytes())
        ))
    };
    if op == "evidence-release" {
        let p = PathBuf::from(arg(o, "--evidence")?);
        report(&p, &reports)?;
        if refs.contains(&p) {
            return Err("referenced evidence cannot be released".into());
        }
        let reason = arg(o, "--note")?;
        if reason.trim().is_empty() {
            return Err("release reason required".into());
        }
        let v = json!({"path":p,"sha256":digest(&p)?,"reason":reason,"at":stamp()});
        fs::create_dir_all(&releases).map_err(|_| "cannot create release directory")?;
        relay::save(&release(&p), &v)?;
        return Ok(v);
    }
    if op != "cleanup" {
        return Err("unknown local project action".into());
    }
    let mut rows = vec![];
    for e in fs::read_dir(&reports).map_err(|_| "cannot list project reports")? {
        let e = e.map_err(|_| "cannot inspect report")?;
        if !e.file_type().map_err(|_| "invalid report entry")?.is_file() {
            continue;
        }
        let p = e.path();
        report(&p, &reports)?;
        let f = release(&p);
        no_links(&f)?;
        let age = e
            .metadata()
            .and_then(|m| m.modified())
            .ok()
            .and_then(|t| t.elapsed().ok())
            .unwrap_or_default();
        let reason = if refs.contains(&p) {
            "referenced"
        } else if age < Duration::from_secs(7 * 86400) {
            "recent"
        } else if !f.exists() {
            "release-required"
        } else {
            let v = load(&f)?;
            if v["path"] != json!(p) || v["sha256"] != digest(&p)? {
                "changed-since-release"
            } else {
                "eligible"
            }
        };
        if reason == "eligible" && o.contains_key("--yes") {
            report(&p, &reports)?;
            if load(&f)?["sha256"] != digest(&p)? {
                return Err("released evidence changed".into());
            }
            fs::remove_file(&p).map_err(|_| "cannot remove released report")?
        }
        rows.push(
            json!({"path":p,"reason":reason,"removed":reason=="eligible"&&o.contains_key("--yes")}),
        );
    }
    Ok(json!({"applied":o.contains_key("--yes"),"files":rows}))
}
pub(crate) fn spawn_detached(exe: &Path, args: &[std::ffi::OsString]) -> Result<u32> {
    #[cfg(windows)]
    {
        use std::os::windows::ffi::OsStrExt;
        use windows_sys::Win32::{
            Foundation::CloseHandle,
            System::Threading::{
                CREATE_NEW_PROCESS_GROUP, CREATE_NO_WINDOW, CreateProcessW, DETACHED_PROCESS,
                PROCESS_INFORMATION, STARTUPINFOW,
            },
        };
        let quote = |s: &std::ffi::OsStr| -> Vec<u16> {
            let raw: Vec<u16> = s.encode_wide().collect();
            let mut out = vec![b'"' as u16];
            let mut bs = 0usize;
            for &c in &raw {
                if c == b'\\' as u16 {
                    bs += 1;
                } else if c == b'"' as u16 {
                    out.extend(std::iter::repeat_n(b'\\' as u16, bs * 2 + 1));
                    out.push(b'"' as u16);
                    bs = 0;
                } else {
                    out.extend(std::iter::repeat_n(b'\\' as u16, bs));
                    bs = 0;
                    out.push(c);
                }
            }
            out.extend(std::iter::repeat_n(b'\\' as u16, bs * 2));
            out.push(b'"' as u16);
            out
        };
        let app: Vec<u16> = exe.as_os_str().encode_wide().chain(Some(0)).collect();
        let mut cmdline = quote(exe.as_os_str());
        for a in args {
            cmdline.push(b' ' as u16);
            cmdline.extend(quote(a));
        }
        cmdline.push(0);
        let si = STARTUPINFOW {
            cb: std::mem::size_of::<STARTUPINFOW>() as u32,
            ..unsafe { std::mem::zeroed() }
        };
        let mut pi: PROCESS_INFORMATION = unsafe { std::mem::zeroed() };
        // bInheritHandles = 0 prevents the detached child from inheriting the
        // parent's stdout/stderr pipes (which Rust's Command::spawn otherwise
        // leaves inheritable, stalling callers reading our stdout to EOF).
        let ok = unsafe {
            CreateProcessW(
                app.as_ptr(),
                cmdline.as_mut_ptr(),
                std::ptr::null(),
                std::ptr::null(),
                0,
                CREATE_NO_WINDOW | DETACHED_PROCESS | CREATE_NEW_PROCESS_GROUP,
                std::ptr::null(),
                std::ptr::null(),
                &si,
                &mut pi,
            )
        };
        if ok == 0 {
            return Err("detached launch unconfirmed; inspect reservation".into());
        }
        let pid = pi.dwProcessId;
        unsafe {
            CloseHandle(pi.hThread);
            CloseHandle(pi.hProcess);
        }
        Ok(pid)
    }
    #[cfg(not(windows))]
    {
        let child = Command::new(exe)
            .args(args)
            .stdin(Stdio::null())
            .stdout(Stdio::null())
            .stderr(Stdio::null())
            .spawn()
            .map_err(|_| "detached launch unconfirmed; inspect reservation")?;
        Ok(child.id())
    }
}
fn detached(d: &Path, o: &Args) -> Result<Value> {
    let program = PathBuf::from(arg(o, "--program")?);
    if !program.is_absolute() || !program.is_file() {
        return Err("select an explicit absolute executable".into());
    }
    let args: Vec<String> = serde_json::from_str(o.get("--args-json").map_or("[]", String::as_str))
        .map_err(|_| "--args-json must be a string array")?;
    let work = PathBuf::from(arg(o, "--directory")?)
        .canonicalize()
        .map_err(|_| "working directory unavailable")?;
    let dir = d.join("receipts");
    no_links(&dir)?;
    fs::create_dir_all(&dir).map_err(|_| "cannot create receipts")?;
    let p = dir.join(format!("{}.json", relay::random_id()?));
    let v = json!({"schemaVersion":1,"state":"launching","directory":work,"command":program,"arguments":args,"log":p.with_extension("log"),"startedAt":stamp()});
    relay::save(&p, &v)?;
    let exe = std::env::current_exe().map_err(|_| "cannot locate Rust runner")?;
    let mut argv: Vec<std::ffi::OsString> = vec![
        "job-worker".into(),
        p.as_os_str().to_owned(),
        work.as_os_str().to_owned(),
        program.as_os_str().to_owned(),
    ];
    argv.extend(args.iter().map(Into::into));
    let pid =
        spawn_detached(&exe, &argv).map_err(|_| "runner unavailable; inspect launching receipt")?;
    Ok(json!({"state":"launched","receipt":p,"supervisorPid":pid}))
}
pub fn worker(args: Vec<String>) -> Result<Value> {
    if args.len() < 3 {
        return Err("invalid local worker arguments".into());
    }
    let p = Path::new(&args[0]);
    no_links(p)?;
    if !p.is_absolute()
        || p.parent()
            .and_then(Path::file_name)
            .is_none_or(|n| n != "receipts")
    {
        return Err("invalid worker receipt path".into());
    }
    let lockpath = p.with_extension("worker.lock");
    let lock = fs::OpenOptions::new()
        .write(true)
        .create_new(true)
        .open(lockpath)
        .map_err(|_| "worker already reserved")?;
    let mut v = load(p)?;
    if v["state"] != "launching"
        || v["directory"] != args[1]
        || v["command"] != args[2]
        || v["arguments"] != json!(&args[3..])
    {
        return Err("worker arguments do not match local launch intent".into());
    }
    let log = fs::OpenOptions::new()
        .write(true)
        .create_new(true)
        .open(p.with_extension("log"))
        .map_err(|_| "cannot create job log")?;
    let second = log.try_clone().map_err(|_| "cannot duplicate job log")?;
    let res = Command::new(&args[2])
        .args(&args[3..])
        .current_dir(&args[1])
        .stdin(Stdio::null())
        .stdout(log)
        .stderr(second)
        .spawn();
    match res {
        Ok(mut child) => {
            v["pid"] = child.id().into();
            v["state"] = "running".into();
            relay::save(p, &v)?;
            match child.wait() {
                Ok(x) => {
                    v["exitCode"] = json!(x.code());
                    v["state"] = if x.success() { "completed" } else { "failed" }.into()
                }
                Err(_) => v["state"] = "unknown".into(),
            }
        }
        Err(_) => v["state"] = "launch-failed".into(),
    }
    v["completedAt"] = stamp().into();
    relay::save(p, &v)?;
    drop(lock);
    Ok(v)
}
