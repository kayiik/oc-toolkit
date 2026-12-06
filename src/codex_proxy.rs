//! The native `codex app-server proxy` speaks WebSocket over its stdio pair.
//! Only the owned proxy process is stopped; no Codex thread gets resumed.
use crate::Result;
use serde_json::{Value, json};
use std::{
    io::{self, Read, Write},
    path::Path,
    process::{ChildStdin, ChildStdout, Command, Stdio},
    time::Duration,
};
use tungstenite::{Message, WebSocket, protocol::WebSocketConfig};
pub(crate) struct Pipes(ChildStdin, ChildStdout);
impl Read for Pipes {
    fn read(&mut self, b: &mut [u8]) -> io::Result<usize> {
        self.1.read(b)
    }
}
impl Write for Pipes {
    fn write(&mut self, b: &[u8]) -> io::Result<usize> {
        self.0.write(b)
    }
    fn flush(&mut self) -> io::Result<()> {
        self.0.flush()
    }
}
pub(crate) struct Rpc<S> {
    ws: WebSocket<S>,
    id: u64,
}
impl<S: Read + Write> Rpc<S> {
    fn init(io: S) -> Result<Self> {
        let config = WebSocketConfig::default()
            .max_message_size(Some(1 << 20))
            .max_frame_size(Some(1 << 20));
        let (ws, _) = tungstenite::client::client_with_config("ws://localhost/", io, Some(config))
            .map_err(|_| "Codex proxy handshake did not complete")?;
        let mut r = Self { ws, id: 0 };
        r.call("initialize",json!({"clientInfo":{"name":"oc-toolkit","version":env!("CARGO_PKG_VERSION")},"capabilities":{"experimentalApi":true}}))?;
        r.ws.send(Message::text(json!({"method":"initialized"}).to_string()))
            .map_err(|_| "cannot initialize Codex proxy")?;
        Ok(r)
    }
    pub(crate) fn call(&mut self, m: &str, p: Value) -> Result<Value> {
        self.id += 1;
        self.ws
            .send(Message::text(
                json!({"id":self.id,"method":m,"params":p}).to_string(),
            ))
            .map_err(|_| "native proxy write unavailable")?;
        for _ in 0..128 {
            let msg = self
                .ws
                .read()
                .map_err(|_| "native proxy acknowledgement unavailable")?;
            if msg.is_close() {
                return Err("native proxy closed".into());
            }
            if !msg.is_text() {
                continue;
            }
            let v: Value =
                serde_json::from_str(msg.to_text().map_err(|_| "invalid proxy response")?)
                    .map_err(|_| "invalid native proxy JSON")?;
            if !v["method"].is_null() && !v["id"].is_null() {
                return Err("interactive native request; no answer sent".into());
            }
            if v["id"] == self.id {
                if !v["error"].is_null() || v.get("result").is_none() {
                    return Err("native proxy rejected operation".into());
                }
                return Ok(v["result"].clone());
            }
        }
        Err("no matching native proxy acknowledgement".into())
    }
}
pub(crate) fn with<T: Send>(
    exe: &Path,
    workspace: &Path,
    f: impl FnOnce(&mut Rpc<Pipes>) -> Result<T> + Send,
) -> Result<T> {
    if !exe.is_absolute() || !workspace.is_absolute() {
        return Err("select absolute native executable and workspace paths".into());
    }
    let mut cmd = Command::new(exe);
    cmd.env_clear()
        .args(["app-server", "proxy"])
        .current_dir(workspace)
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::null());
    for key in [
        "PATH",
        "SystemRoot",
        "WINDIR",
        "TEMP",
        "TMP",
        "USERPROFILE",
        "HOME",
        "APPDATA",
        "LOCALAPPDATA",
        "COMSPEC",
        "PATHEXT",
        "CODEX_HOME",
    ] {
        if let Some(v) = std::env::var_os(key) {
            cmd.env(key, v);
        }
    }
    #[cfg(windows)]
    {
        use std::os::windows::process::CommandExt;
        cmd.creation_flags(0x08000000);
    }
    let mut child = cmd.spawn().map_err(|_| "native Codex proxy unavailable")?;
    let pipes = Pipes(child.stdin.take().unwrap(), child.stdout.take().unwrap());
    std::thread::scope(|scope| {
        let (tx, rx) = std::sync::mpsc::channel();
        scope.spawn(move || {
            let _ = tx.send(Rpc::init(pipes).and_then(|mut r| f(&mut r)));
        });
        let result = rx.recv_timeout(Duration::from_secs(15));
        let _ = child.kill();
        let _ = child.wait();
        result.map_err(|_| "native Codex proxy outcome unknown")?
    })
}
