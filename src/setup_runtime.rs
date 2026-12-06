//! Optional source-build placement. The local executable and minimal host files
//! are data assets here; registration, host configuration and live state are not.
use crate::{
    Result,
    coord::no_links,
    dot_source::{load, save},
    relay,
};
use serde_json::{Value, json};
use sha2::{Digest, Sha256};
use std::{
    fs,
    io::{self, Write},
    path::{Path, PathBuf},
};
fn hash(file: &Path) -> Result<String> {
    let mut src = fs::File::open(file).map_err(|_| "cannot read installed file")?;
    let mut h = Sha256::new();
    io::copy(&mut src, &mut h).map_err(|_| "cannot hash file")?;
    Ok(format!("{:x}", h.finalize()))
}
enum Data {
    Exe(PathBuf),
    Static(&'static [u8]),
}
impl Data {
    fn digest(&self) -> Result<String> {
        match self {
            Self::Exe(p) => hash(p),
            Self::Static(b) => Ok(format!("{:x}", Sha256::digest(b))),
        }
    }
    fn copy(&self, f: &mut fs::File) -> Result<()> {
        match self {
            Self::Exe(p) => {
                io::copy(
                    &mut fs::File::open(p).map_err(|_| "cannot read current build")?,
                    f,
                )
                .map_err(|_| "cannot copy binary")?;
                #[cfg(unix)]
                {
                    use std::os::unix::fs::PermissionsExt;
                    f.set_permissions(fs::Permissions::from_mode(0o755))
                        .map_err(|_| "cannot mark staged binary executable")?;
                }
            }
            Self::Static(b) => f.write_all(b).map_err(|_| "cannot copy host file")?,
        }
        f.sync_all()
            .map_err(|_| "cannot persist staged file".into())
    }
}
macro_rules! asset {
    ($file:literal) => {
        ($file, Data::Static(include_bytes!(concat!("../", $file))))
    };
}
pub(crate) fn run(op: &str, root: &Path, user: bool, apply: bool) -> Result<Value> {
    let dest = root.join(if user {
        if cfg!(windows) {
            "AppData/Local/oc-toolkit-rust"
        } else {
            ".local/share/oc-toolkit-rust"
        }
    } else {
        ".oc-toolkit/runtime"
    });
    let manifest = dest.join("rust-files.json");
    no_links(&manifest)?;
    let apply = apply && op != "runtime-status";
    let exe = std::env::current_exe().map_err(|_| "cannot locate source build")?;
    let bin_name = if cfg!(windows) {
        "oc-toolkit.exe"
    } else {
        "oc-toolkit"
    };
    let files = [
        (bin_name, Data::Exe(exe)),
        asset!("docs/RUST-WINDOWS.md"),
        asset!("adapters/opencode/shared-message-client.mjs"),
        asset!("adapters/opencode/shared-message-v2.mjs"),
        asset!("adapters/opencode/peer-message-client.mjs"),
        asset!("adapters/opencode/tools/peer-message.ts"),
        asset!("adapters/opencode/tools/shared-message.ts"),
        asset!("adapters/opencode/plugins/coordination/index.ts"),
        asset!("adapters/opencode/plugins/coordination/package.json"),
        asset!("adapters/copilot/source-core.mjs"),
        asset!("adapters/copilot/extension.mjs"),
        asset!("adapters/copilot/source-profile.template.json"),
        asset!("adapters/codex/native-hook.mjs"),
        asset!("adapters/codex/source-mcp.mjs"),
        asset!("adapters/codex/hook-peer.mjs"),
        asset!("adapters/codex/hook-profile.template.json"),
        asset!("adapters/dot/codex-source-client.mjs"),
        asset!("adapters/peer-state.mjs"),
        asset!("adapters/opencode/source-profile.template.json"),
        asset!("adapters/opencode/peer-profile.template.json"),
        asset!("adapters/openbot/mcp-stdio.template.json"),
        asset!("adapters/openbot/mcp-http.template.json"),
        asset!("adapters/openbot/skills/session-communication/SKILL.md"),
    ];
    let _lock = if apply {
        fs::create_dir_all(&dest).map_err(|_| "cannot create runtime directory")?;
        let p = dest.join("setup.lock");
        no_links(&p)?;
        let f = fs::OpenOptions::new()
            .read(true)
            .write(true)
            .create(true)
            .truncate(false)
            .open(p)
            .map_err(|_| "cannot open setup lock")?;
        f.try_lock().map_err(|_| "runtime setup is busy")?;
        Some(f)
    } else {
        None
    };
    let mut m = load(&manifest)?.unwrap_or(json!({"schemaVersion":1,"files":{}}));
    if m["schemaVersion"] != 1 || !m["files"].is_object() {
        return Err("invalid runtime ownership manifest".into());
    }
    let mut rows = vec![];
    for (name, data) in files {
        let path = dest.join(name);
        no_links(&path)?;
        let disk = if path
            .try_exists()
            .map_err(|_| "cannot inspect destination")?
        {
            Some(hash(&path)?)
        } else {
            None
        };
        let old = m["files"][name].as_str();
        let ours = old.is_some() && old == disk.as_deref();
        let want = data.digest()?;
        let action = if disk.is_some() && !ours {
            "preserve-unowned-or-edited"
        } else {
            match op {
                "runtime-status" => {
                    if ours {
                        "installed"
                    } else {
                        "missing"
                    }
                }
                "runtime-uninstall" => {
                    if ours {
                        "remove"
                    } else {
                        "missing"
                    }
                }
                _ => {
                    if disk.is_none() {
                        "create"
                    } else if disk.as_deref() != Some(&want) {
                        "update"
                    } else {
                        "reuse"
                    }
                }
            }
        };
        if apply && matches!(action, "create" | "update") {
            let parent = path.parent().unwrap();
            fs::create_dir_all(parent).map_err(|_| "cannot create runtime subdirectory")?;
            let tmp = parent.join(format!(".setup-{}.tmp", relay::random_id()?));
            let result = (|| {
                let mut f = fs::OpenOptions::new()
                    .write(true)
                    .create_new(true)
                    .open(&tmp)
                    .map_err(|_| "cannot stage runtime file")?;
                data.copy(&mut f)?;
                drop(f);
                if hash(&tmp)? != want {
                    return Err("staged file checksum mismatch".into());
                }
                if action == "create" {
                    fs::hard_link(&tmp, &path)
                        .map_err(|_| "cannot place new runtime file exclusively")?
                } else {
                    if Some(hash(&path)?).as_deref() != old {
                        return Err("installed file changed during upgrade".into());
                    }
                    fs::rename(&tmp, &path)
                        .map_err(|_| "cannot replace managed file; it may be in use")?
                }
                Ok::<_, String>(())
            })();
            let _ = fs::remove_file(&tmp);
            result?;
            m["files"][name] = want.into();
            save(&manifest, &m)?
        } else if apply && action == "remove" {
            if Some(hash(&path)?).as_deref() != old {
                return Err("installed file changed during removal".into());
            }
            fs::remove_file(&path).map_err(|_| "cannot remove managed file; it may be in use")?;
            m["files"].as_object_mut().unwrap().remove(name);
            save(&manifest, &m)?
        }
        rows.push(json!({"path":path,"action":action}));
    }
    Ok(json!({"runtimeDirectory":dest,"applied":apply,"nativeRouteActivated":false,"files":rows}))
}
