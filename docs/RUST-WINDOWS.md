# Use the Rust toolkit from the repository

This is a development checkout, not a published distribution. Build and run
the Rust binary directly on Windows x64 with the MSVC Rust toolchain
(Rust 1.89+), Visual Studio C++ Build Tools and Windows SDK:

```powershell
cargo build --locked
cargo test --locked
$oc = (Resolve-Path ./target/debug/oc-toolkit.exe).Path
```

For an optimized executable use `cargo build --release --locked` and
`target/release/oc-toolkit.exe` (or `target/release/oc-toolkit` on Linux).
Use `--offline` when the locked crate dependencies are cached. No Go, Node,
or PowerShell toolkit process is required by this executable. PowerShell below
is just the user's shell. The checkout's earlier PowerShell scripts and
fixtures remain compatibility references.

### Build and test on Ubuntu / Linux

On Ubuntu x64 with Rust 1.89+ and a C linker (`gcc`/`cc`):

```bash
RUSTFLAGS="-D warnings" cargo check --locked --all-targets
cargo test --locked
cargo build --release --locked
cargo run --locked --example verify-peer-proxy -- "$(pwd)/target/release/oc-toolkit"
```

Install the built binary and OpenCode skill cards into an explicit user home
without modifying host settings or live credentials:

```bash
./target/release/oc-toolkit setup runtime-install --scope user --home "$HOME" --apply
./target/release/oc-toolkit setup install --scope user --home "$HOME" --host opencode --bundle coordination --apply
```

On Linux, `--scope user` places the binary and host bindings under
`$HOME/.local/share/oc-toolkit-rust/oc-toolkit` and skill cards under
`$HOME/.config/opencode/skills/` (or `.agents`, `.claude`, `.copilot` per
`--host`). Link `~/.local/bin/oc-toolkit` to that binary if you want it on
`PATH`. For containerized runtimes (such as an Ubuntu 24.04 OpenBot container
on glibc 2.39), verify `readelf --version-info` or execute `oc-toolkit
capabilities` inside the container; stage the matching binary into the
container's persistent bin directory (for example `/data/.local/bin/oc-toolkit`).
On Linux, DPAPI-encrypted Windows `sessionFile` credentials and Windows
named-pipe Copilot returns are Windows-only; use `tokenEnv` (from the host's
credential store) for OpenBot Team HTTP or `automationDir` for OpenBot Local
scripts.

## First message, entirely local

```powershell
$demo = Join-Path ([IO.Path]::GetTempPath()) ("oc-demo-" + [guid]::NewGuid())
$state = Join-Path $demo book
New-Item -ItemType Directory -Path $demo | Out-Null
foreach ($name in 'alice','bob') {
  $file = Join-Path $demo "$name.json"
  $address = @{tool='mailbox'; session=$name; route=@{path=(Join-Path $demo $name)}}
  [IO.File]::WriteAllText($file, ($address | ConvertTo-Json -Depth 5))
  & $oc announce --state $state --to $name --address $file
}
& $oc send --state $state --to bob --from alice --id note-1 --root topic-1 --text 'Is the build ready?'
$rows = & $oc receive --state $state --to bob | ConvertFrom-Json
& $oc reply --state $state --from bob --receipt $rows[0].receipt --id answer-1 --text 'Yes.'
& $oc receive --state $state --to alice
```

Two machines may have separate `--state` directories. Register the exact
return address on the replying machine, not an alias guessed from message
text. A file mailbox works across machines only if both can already access
the intended directory. A notice does not require `--from`, a reply, or a
coordinator.

`announce`, `list`, `find`, `resolve` and `forget` use `participants.json`.
The default is `COORDINATION_HOME`, otherwise the local user data path. An
exact registration ID, label or native session must match a single row. No
implicit “most recent” match. A label is not a credential.

Repeat `--to` for fan-out. Each result has the recipient name and its own
outcome; one refusal does not roll back other deliveries. Supply `--id` to
make a repeat of the same fan-out reuse each destination's receipt. Any
unsuccessful recipient makes the overall exit code nonzero; read the JSON
on stdout for the individual results. For uncertain admission, use
`reconcile --state STATE --id ID`. It reads evidence without a new POST.
An HTTP success need not provide a native ID; it is never proof of task
completion.

## Shared coordination-group directory (register once, resolve from fresh hosts)

Instead of registering the same participant separately on every host, one
configured directory/router address lets participant **B** register once on
**B**'s owning host and lets participant **A** on a fresh host resolve **B** by
name, send into **B**'s exact existing native conversation, and receive **B**'s
correlated reply—while keeping **B**'s native credentials strictly on the
owning side.

1. **Serve the shared directory/router on the owning host** (loopback-only;
   expose across hosts over a private SSH loopback forward or an authorized
   HTTPS gateway, never an unauthenticated wildcard port):

   ```bash
   # Standalone router backed by one state directory (token must be >= 16 chars):
   # Linux/macOS (bash):
   OC_TOOLKIT_DIRECTORY_TOKEN="<your-16plus-char-bearer>" \
     oc-toolkit directory-serve --state /path/to/group-state --port 4180

   # Windows (PowerShell):
   $env:OC_TOOLKIT_DIRECTORY_TOKEN = '<your-16plus-char-bearer>'
   & $oc directory-serve --state C:\work\group-state --port 4180

   # Or mount the same /v1/* routes on the existing dot-http bridge:
   DOTBRIDGE_LOCAL_TOKEN="<your-16plus-char-bearer>" \
     oc-toolkit dot-http --profile bridge.json --port 4180 --state /path/to/group-state
   ```

   `directory-serve` binds `127.0.0.1:<port>` (pass `--port 0` for an
   OS-assigned port) and prints `{"listen":"http://127.0.0.1:<port>","directory":"http://127.0.0.1:<port>/v1/participants"}`
   on stdout once ready. Note: the owning-side process that runs
   `directory-serve` (or `mcp-serve` / `mcp-http`) must have the native
   destination credential env vars (such as `OPENCODE_SERVER_PASSWORD` or
   `OPENBOT_TEAM_TOKEN`) in **its** environment so it can authenticate to
   native destinations on behalf of authorized callers without sharing those
   credentials with remote clients.

2. **Register B once on the owning side** (B's native `passwordEnv`, `tokenEnv`,
   `sessionFile`, or `automationDir` stays on the owning host):

   ```bash
   oc-toolkit announce --state /path/to/group-state --to peer-b --address peer-b.json
   ```

   Address JSON examples (replace placeholders with your own running endpoints):

   - **OpenCode v2 session:**
     ```json
     {"tool":"opencode","session":"ses_REPLACE","route":{"server":"http://127.0.0.1:4096","directory":"/abs/path/to/work","username":"opencode","passwordEnv":"OPENCODE_SERVER_PASSWORD"}}
     ```
   - **OpenBot Team HTTP thread** (using `tokenEnv` on Linux/Windows, or `sessionFile` on Windows DPAPI — provide **exactly one**):
     ```json
     {"tool":"openbot","session":"openbot-thread-REPLACE","route":{"kind":"thread","transport":"team-http","server":"http://127.0.0.1:18466","serverId":"REPLACE_SERVER_UUID","agentId":"agent-REPLACE","threadId":"openbot-thread-REPLACE","tokenEnv":"OPENBOT_TEAM_TOKEN"}}
     ```
   - **OpenBot Local scripts agent** (requires Local scripts enabled on that agent):
     ```json
     {"tool":"openbot","session":"agent-REPLACE","route":{"kind":"agent","transport":"local-scripts","automationDir":"/abs/path/to/OpenBot/automation"}}
     ```

3. **Point a fresh client host A at that single directory address** (either via
   `OC_TOOLKIT_DIRECTORY_URL`, `--directory-url URL`, or once with
   `directory-use`):

   ```powershell
   & $oc directory-use --state $freshState --directory-url http://127.0.0.1:4180
   $env:OC_TOOLKIT_DIRECTORY_TOKEN = '<bearer>'
   & $oc resolve --state $freshState --to peer-b
   & $oc send --state $freshState --to peer-b --from peer-a --id msg-1 --root topic-1 --text 'Hello from fresh host'
   & $oc receive --state $freshState --to peer-b
   & $oc reply --state $freshState --from peer-b --parent msg-1 --id rep-1 --text 'Contextual answer'
   & $oc receive --state $freshState --to peer-a
   ```

`/v1/participants` and `/v1/resolve` return only public capability metadata
(`id`, `label`, `tool`, `session`, `adapter`, `capabilities`, `lastSeen`) and
never leak credential references or host-private paths. Receipts returned from
`/v1/send`, `/v1/receive`, `/v1/reply`, and `/v1/messages/{id}` are
capability-based and strip owning-side route internals. Non-loopback directory
URLs require `https://`, and browser `Origin` headers are rejected (`403`).

## Connect OpenBot and OpenCode via packaged MCP tools & skills

The Rust binary packages the shared phonebook / shared directory as standard
MCP tools (`2025-11-25` and `2025-06-18`) so agents inside **OpenBot** or
**OpenCode** can discover peers and send/receive correlated messages natively:

- **Tools exposed:** `peers_list`, `peer_resolve`, `peer_send`, `peer_receive`,
  `peer_reply`, `message_reconcile`.
- **Transports:**
  - stdio: `oc-toolkit mcp-serve --state DIR [--from AGENT_LABEL] [--directory-url URL]`
  - authenticated loopback HTTP (`/mcp`): `OC_TOOLKIT_MCP_TOKEN=<bearer> oc-toolkit mcp-http --state DIR --port 4190 [--from AGENT_LABEL] [--directory-url URL]`
- All tool responses return redacted peer metadata and capability-based
  receipts; owning-side credentials (`passwordEnv`, `tokenEnv`, `sessionFile`,
  `automationDir`) stay strictly on the server process.

### Wiring OpenBot (native MCP + agent skill)

1. **Install the accompanying OpenBot skill** into the agent workspace
   (`--project <agent-workspace>` writes `.agents/skills/session-communication/SKILL.md`
   without touching existing skills; preview first without `--apply`):

   ```powershell
   & $oc setup install --project "$HOME\OpenBot\Agents\<agent-id>" --host openbot --bundle communication --apply
   ```

   Templates are also packaged under `adapters/openbot/`:
   `mcp-stdio.template.json`, `mcp-http.template.json`, and
   `skills/session-communication/SKILL.md`.

2. **Attach the packaged MCP server in OpenBot** (either **stdio** via
   `oc-toolkit mcp-serve` or **HTTP** via `oc-toolkit mcp-http` with an
   `Authorization: Bearer <token>` header):
   - Create the MCP entry **disabled** first (`/v1/mcp-servers/save` or UI),
   - Scope access to only the intended agent(s) (`/v1/mcp-access/set`),
   - Verify the per-agent allowlist, then enable (`/v1/mcp-servers/toggle`).

3. **Register the OpenBot agent's own native thread and its peer(s)** in the
   shared state or directory (`announce`) so peers can reply directly into the
   OpenBot thread and the OpenBot agent can discover peers via `peers_list`
   and send via `peer_send` (with `--from <agent-label>` set on `mcp-serve` /
   `mcp-http`).

### Wiring OpenCode (CLI skills or native MCP)

OpenCode agents can connect to the same shared phonebook or shared directory in
either of two ways:

1. **CLI + skill cards (no extra server needed):**
   Install the skill cards (`setup install --host opencode --bundle communication`
   or `--bundle coordination` with `--project DIR` or `--scope user --home DIR`),
   then point OpenCode at the shared state or directory (`--state DIR`,
   `COORDINATION_HOME`, `directory-use`, or `OC_TOOLKIT_DIRECTORY_URL`).
2. **Native MCP (`opencode.json` / `opencode.jsonc`):**
   Add a local stdio entry invoking `oc-toolkit mcp-serve` (or a remote
   loopback HTTP entry pointing at `oc-toolkit mcp-http` with its bearer
   header). Example `opencode.json` snippet using the shared directory:

   ```json
   {
     "mcp": {
       "oc_toolkit": {
         "type": "local",
         "command": [
           "/abs/path/to/oc-toolkit",
           "mcp-serve",
           "--state", "/abs/path/to/client-state",
           "--from", "my-opencode-peer",
           "--directory-url", "http://127.0.0.1:4180"
         ],
         "environment": {
           "OC_TOOLKIT_DIRECTORY_TOKEN": "{env:OC_TOOLKIT_DIRECTORY_TOKEN}"
         }
       }
     }
   }
   ```

   Both OpenCode and OpenBot then share the exact same peer names, routes, and
   capability-based receipts.

   **Prerequisites a newcomer must already have:**
   - Rust 1.89+ (MSVC Build Tools + Windows SDK on Windows, or `gcc`/`cc` on Linux) to build from source.
   - Your own running OpenCode v2 server (`opencode serve --hostname 127.0.0.1 --port <PORT>` with `OPENCODE_SERVER_PASSWORD`) and/or your own OpenBot host (with either a Team HTTP session token/DPAPI session file or Local scripts enabled on the target agent).
   - Configured models/providers inside OpenCode and OpenBot (the toolkit never selects or modifies models or API keys).
   - For cross-host connections, a private transport you control (such as `ssh -L 127.0.0.1:<port>:127.0.0.1:<port> <host>` or an authorized HTTPS reverse proxy).

   **What a newcomer must configure:**
   - Choose a shared state directory and a ≥16-character bearer token (`OC_TOOLKIT_DIRECTORY_TOKEN` for `directory-serve`, `OC_TOOLKIT_MCP_TOKEN` for `mcp-http`).
   - Announce each participating peer's exact native address JSON once on the owning side (`announce`).
   - Point each fresh host/client at the single directory URL (`directory-use`, `OC_TOOLKIT_DIRECTORY_URL`, or `--directory-url`).
   - Wire OpenBot (install skill via `setup install --host openbot --apply` + attach `mcp-serve` or `mcp-http` scoped to the chosen agent) and/or OpenCode (install skill via `setup install --host opencode --apply` or add `mcp-serve` to `opencode.json`).

## Hosted service directions (documented interfaces)

| Service | Outbound (toolkit → service) | Inbound (service → toolkit / peer) | Native boundary & notes |
| --- | --- | --- | --- |
| **OpenCode v2** (self-hosted loopback) | **Supported** (`prompt` active, `synthetic` quiet, `receive`, `read`, `status`, `create`) | **Supported** (native tool/CLI calling `oc-toolkit`, or OpenCode v2 plugin for `dot-main`) | Loopback API with Basic auth; exact session + directory pinned before POST. |
| **OpenBot Team HTTP** (`team-http`) | **Supported** (`/v1/identity`, `/v1/agent-tasks/{list,read,send}`) | **Supported** (agent invokes staged `oc-toolkit` or returns via shared directory/MCP) | Requires an active host Team session (`sessionFile` DPAPI on Windows or `tokenEnv`). WebRTC peer entries are not HTTP credentials. |
| **OpenBot Local scripts** (`local-scripts`) | **Supported** (`/v1/agents`, `/v1/agents/{id}/messages`, `/v1/agents/{id}/deliveries/{id}`) | **Supported** (agent invokes staged local `oc-toolkit` or replies via saved delivery readback) | Loopback only; requires Local scripts enabled on the target agent (`automation/{url,token}`). No quiet context or general inbox. |
| **Codex CLI / app-server** | **Supported** (native `codex queue`, opt-in app-server WebSocket `thread/read`, `thread/items/list`, `thread/queue/{add,list}` via `app-server proxy`) | **Supported** (`codex-prepare` MCP + reviewed native `PostToolUse` `codex-hook`) | Native hook supplies caller identity; dot replies are passive own-source reads (`wake` rejected). |
| **GitHub Copilot CLI** | **Supported (wake-only SDK return)** via enrolled extension Windows named pipe | **Supported (source-only)** via SDK extension invoking `dot-copilot-worker` | Extension owns live session; quiet send unsupported; installed live lifecycle still unverified. |
| **ChatGPT / `dot-main`** | **Supported via source-bound connector** (`dot-source` → signed webhook callbacks via `dot-deliver`) | **Supported via receiver MCP** (`dot-receiver` / `dot-http` `2026-07-28` `message_read` / `message_reply`) | Shell CLI refuses direct send (`native-context-required`); native host supplies caller identity. |
| **Muse** (remote personal-agent service) | **Not supported** (no documented private-chat write API for standalone destination) | **Candidate tool-calling only** (`dot-http` / `dot-receiver` `2025-11-25` pinned management tools) | Account connector review, public HTTPS ingress, and real client invocation are separate, unverified gates. |
| **Gemini Apps** | **Not supported** (no documented private-chat write API for standalone destination) | **Candidate tool-calling only** (`2025-11-25` Streamable HTTP MCP per Google Connected Apps docs) | Public HTTPS ingress, OAuth/audience scope, and real client execution are separate, unverified gates. |
| **Claude Code** | **Not implemented** (no native session write API integrated) | **Skills / CLI only** (`setup install --host claude`; agent invokes `oc-toolkit` CLI if permitted) | Tool-neutral skills only; no native Claude hook/source identity binding yet. |

## Configure a native destination

Address files contain `tool`, `session` and `route`; announce each by name.
All paths in native route records should be absolute on the invoking machine.

| Tool | Route fields | Native behavior in Rust |
| --- | --- | --- |
| `mailbox` | `path` | Atomic JSON file delivery and bounded inbox. |
| `webhook` | `url`, optional `tokenEnv` | HTTPS (or literal HTTP loopback). One POST with `id`, `text`, optional `from` and `inReplyTo`; no invented remote inbox or ID. |
| `opencode` | `server`, `directory`, `username`, `passwordEnv` | Verify the pinned native server/session/directory; `prompt` or quiet `synthetic`. `receive` filters real inputs. Named read/status/attach/discover/create and explicit interrupt/delete actions are separate. |
| `openbot` Team | `kind:"thread"`, `transport:"team-http"`, `server`, `serverId`, `agentId`, `threadId`, **one** of `sessionFile` or `tokenEnv` | `session` is the native task ID, not a provider thread ID. Check identity and task→agent→thread binding before posting. Windows DPAPI is called directly for a native session file. Confirm exact recipient and delivery ID; receive from the verified conversation. |
| `openbot` Local scripts | `kind:"agent"`, `transport:"local-scripts"`, `automationDir` | `session` is the exact enabled agent ID. Read the service's selected loopback URL/token store, send, then `delivery --id ID` for native result. No quiet mode or general inbox. |
| `codex` | native `codexPath` or `codex` on PATH; optional `directory`, `codexHome`, `remote`, `remoteAuthTokenEnv`, `nativeRead`, `experimentalQueue` | Direct native `queue` with distinct argv; `--wake` is explicit. The app-server WebSocket read handshakes, pins thread/cwd, imports user inputs and optionally reads the queue. Non-loopback requires WSS and a credential reference. |
| `dot` | `session:"dot-main"`, `route:{}` | A shell resolves the name but cannot act as a native source. It returns `native-context-required`, never a fabricated delivery. ChatGPT is reached by the enabled source-bound connector. |

The development OpenCode binding supports a version-2 local registration
with `binaryPath` (absolute `oc-toolkit.exe`) and `configPath`. It supplies
the host's invocation session/directory to `dot-source --profile FILE`.
The Rust source worker verifies native identity, restricts tools to
send/own-status/own-reply, freezes eligible subscriptions on first submission,
and interoperates with existing Windows connector mutex and outbox formats.
This source-side worker **does not deliver callbacks**. A queued fixture record
is not proof of delivery to ChatGPT. The separate Rust receiver and delivery
worker below handle those steps.

### Dot receiver, callbacks and native source hooks

Use an existing reviewed bridge profile with separate `allowlist` management
pins and `messaging` source pins. For a new profile, start with
`adapters/opencode/source-profile.template.json`, select your exact routes
and state directory, and set `events.collectionMode` to `explicit` for messaging.
Use `dot-receiver --profile FILE` for newline-framed MCP on stdio. For the
authenticated **loopback** HTTP transport use `dot-http --profile FILE --port N`
with `DOTBRIDGE_LOCAL_TOKEN` supplied from the operator's store. It prints its
bound URL; port `0` selects an available port. Neither command makes the
receiver publicly reachable.

The `2025-11-25` standard dialect exposes four allowlisted management tools.
The `2026-07-28` events dialect also supports subscription lifecycle and
`message_read`/`message_reply` when messaging is enabled. To receive notices,
the receiver subscribes to `message.to_dot` with the `dot-main` recipient,
a webhook URL and signing key. The challenge must succeed before storage.
`dot-deliver --profile FILE` drains eligible queued events once. Callback
timestamps and signatures cover the exact posted bytes. Windows DPAPI protects
the key at rest. A network failure or ambiguous server failure leaves an
unknown outcome without automatic replay; a confirmed 429 has bounded backoff.
`dot-poll` collects bounded completion/question/error notices only in transcript
mode from management pins. `dot-tick` polls and delivers once. Neither command
creates a background schedule.

**Codex:** configure the preparation MCP command as `oc-toolkit codex-prepare`.
Choose the native `PostToolUse` hook command `oc-toolkit codex-hook --profile
ABSOLUTE_HOOK_FILE`. `adapters/codex/hook-profile.template.json` describes
that profile. The callback must match the exact enrolled session, workspace,
turn/tool call, tool name and successful preparation hash. A Codex return
from dot is passive: the originating session reads its own reply.

**OpenCode → Codex:** the peer tool's version-2 registration selects
`binaryPath` and `configPath`. The extension asks for native permission on
the verified destination; Rust rechecks that binding before a native
`thread/queue/add`. The selected Codex executable supplies the local
`app-server proxy`; Rust owns the WebSocket stream, thread checks and
receipt. **Copilot:** pass an absolute Rust `.exe` as the SDK extension's
`backendPath`; the SDK supplies the invocation identity and owns the native
return pipe. A quiet SDK send is not supported; only an explicit wake can
enqueue a prompt. These steps do not activate a host on their own.

Example registration file for OpenCode:

```json
{"tool":"opencode","session":"ses_REPLACE","route":{"server":"http://127.0.0.1:4096","directory":"C:/work/project","username":"opencode","passwordEnv":"OPENCODE_SERVER_PASSWORD"}}
```

Use existing credential references. No login, permission-grant, host activation,
background server, or credential copying is part of `announce`. A saved
OpenBot WebRTC peer is not interchangeable with a Team HTTP credential. Two
test services require two authorized routes. Windows can call both; there is
no requirement for a second toolkit installation on a remote service host.

## Coordinate a project

Choose a new project directory and register its OpenCode participants. For
example (`$project` and `$brief` are absolute local paths):

```powershell
& $oc coord init --project $project --state $state --to planner
& $oc coord adopt --project $project --state $state --to reviewer --lane review --role reviewer
& $oc coord assign --project $project --lane review --role reviewer --task check-1 --ownership 'build review' --outcome 'written findings' --acceptance 'reproducible evidence' --evidence $brief --text 'Review the build'
& $oc coord assignment-status --project $project --task check-1
& $oc coord report --project $project --task check-1 --from review --status done --evidence $report --text 'Reviewed'
& $oc coord task-accept --project $project --task check-1 --evidence $reviewEvidence --note 'Checked the result'
```

Managed send uses the same durable Rust send as plain messaging. The lane
map is frozen separately from phonebook aliases. `lane-control`,
`lane-pause`, `lane-takeover`, `lane-return` and `lane-resume` preserve
ownership revisions. After a control change, supply the current
`--source-revision`/`--target-revision`; a return from human control requires
evidence. A report and its acceptance are separate records.

Other implemented operations include task acknowledgment/questions/answers,
waivers, pause/resume, stop/close/staged handoff; native session read/status;
finite `coord supervise-arm|supervise-once|supervise-run|supervise-start|supervise-status|supervise-stop`;
and standalone `followup arm|once|run|status|stop`. Guard arming requires a
future RFC3339 `--until` and a finite `--max`; cycles are 30 minutes apart.
`supervise-run` is foreground; `supervise-start` starts one reserved Rust
worker for an already armed guard. Status distinguishes a launch PID from a
held runner lock. A terminal report stops the guard before its notification
is sent. No host schedule is created.

`--owned-files` is a JSON array of exact paths under the lane workspace.
`assign --predecessor OLD_ID` requires an accepted handoff to that lane and
unchanged ownership revision. Open questions survive the transfer; dispose
of an inherited question with `task-waive --origin-task OLD_ID --question Q
--to ROLE --note REASON --evidence FILE`, then explicitly resume.
`assignment-migrate --task ID` previews adoption of a supported v1 task;
`--apply` validates route, custody, supervisor and dispatch records and
preserves the original bytes. Unresolved earlier supervision or a changed
route refuses migration. Migration never replays a dispatch.

`coord run-detached` takes an absolute `--program`, an absolute `--directory`
and optional JSON string array `--args-json`. Its Rust worker stores the
exit status and log under project receipts. `coord evidence-release` records
the exact hash of an unreferenced report; `coord cleanup` previews eligible
old released reports and requires `--yes` to remove them.

## Optional skill files

`setup install --project DIR --host opencode --bundle communication` previews
the file changes. Add `--apply` to write to that project. Supported project
hosts: `opencode`, `codex`, `claude`, `copilot`, `openbot`. `coordination` adds the two
workflow cards. `setup status` inspects files; `setup uninstall` preserves
edited/unowned cards and shared bundle ownership. These actions do not install
a binary or enroll a source. `--scope user --home DIR` selects an explicit
user root instead of `--project`. For optional executable and host-file
placement, `setup runtime-install --project DIR` previews the built executable
and host bindings. `--apply` copies them under `.oc-toolkit/runtime`.
`runtime-status` and `runtime-uninstall` use recorded hashes; edited files
are preserved. The same commands accept `--scope user --home DIR` and place
files under `AppData/Local/oc-toolkit-rust` (Windows) or
`.local/share/oc-toolkit-rust` (Linux/macOS) in that root. This does not
alter host settings, PATH, subscriptions, sessions or login credentials.

## Scope and remaining parity work

| Existing surface | Development state |
| --- | --- |
| Mailbox, webhook, fan-out; registry and send/reply; OpenBot and Codex destination work | Implemented in `src/{phonebook,relay,receive,providers,codex}.rs` and the CLI. Legacy tools are not runtime fallbacks. |
| Managed routing, assignments, task review, finite guards and local project utilities | `src/{coord,native_ops,guard,project_files}.rs`: stable creation receipts, succession, pinned successor claims, inherited obligations, lane closure, helper observation, v1 task migration and finite detached guards. Live or ambiguous legacy runners must be resolved in their original runtime. |
| Dot source/receiver and callback worker | `src/{dot_source,receiver,receiver_http,callback,events}.rs`: separate source/management roles, verified subscriptions, stdio and loopback HTTP, signed callback receipts, own-status/own-reply and pinned returns. |
| Codex/Copilot peer workers | `src/{codex_hook,codex_peer,codex_proxy,copilot}.rs`: native hook/SDK integration, preparation without dispatch, local proxy queue admission and reconciliation, and a bounded Copilot named-pipe reply. Host extensions remain host-native. |
| Setup | `src/{setup,setup_runtime}.rs`: explicit project or user root, preview, file ownership, update and removal. Existing v1 installs and registrations are not implicitly converted. |
| Testing | `cargo test --locked` runs isolated CLI end-to-end tests on both Windows (23 tests: `owned_runtime` 9, `receiver_transport` 4, `rust_core` 5, `shared_directory` 2, `mcp_comm` 3) and Linux (21 cross-platform tests; 2 Windows-DPAPI/named-pipe tests are Windows-only), plus 2 stdio WebSocket proxy checks via `examples/verify-peer-proxy.rs`. Fixture tests never substitute for live cross-service verification. |

Retain existing live bindings and outstanding receipts while developing this
checkout. No separate release or distribution is needed. A future cutover
requires the remaining runtime parity and live verification; no existing
installation is changed just by building or running repository fixtures.

To test native stdio queue admission and a dropped acknowledgment on the exact
binary you built: `cargo run --locked --example verify-peer-proxy -- $oc`.
