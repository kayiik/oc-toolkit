# oc-toolkit

**Send a message to an address.** It can be a notice, an acknowledgement,
an answer, or anything else the recipient understands. No reply is required.
Coordination is a separate, optional set of practices for working together.

Start with [Build and use the Rust toolkit (Windows & Linux)](docs/RUST-WINDOWS.md).
It covers building from source, the shared coordination-group directory,
wiring OpenBot and OpenCode via packaged MCP tools and skills, a first
end-to-end contextual reply walkthrough, and the supported-service matrix.
The [architecture](docs/ARCHITECTURE.md) explains the overall design.

## Quickstart (from a clean checkout)

1. **Build the Rust binary** (Windows x64 MSVC or Linux x64 with Rust 1.89+):

   ```bash
   cargo build --release --locked
   cargo test --locked
   ```

   Executable: `target/release/oc-toolkit.exe` on Windows or
   `target/release/oc-toolkit` on Linux. No Go, Node, or PowerShell toolkit
   process is required by the Rust binary.

2. **Start one shared directory/router** on your owning host (choose your own
   state directory, loopback port, and ≥16-char bearer token):

   ```bash
   OC_TOOLKIT_DIRECTORY_TOKEN="<your-16plus-char-bearer>" \
     oc-toolkit directory-serve --state /path/to/group-state --port 4180
   ```

3. **Register your destinations once** on that owning side (keeping native
   credentials on the owning host via env var or DPAPI session file reference):

   ```bash
   oc-toolkit announce --state /path/to/group-state --to peer-a --address peer-a.json
   oc-toolkit announce --state /path/to/group-state --to peer-b --address peer-b.json
   ```

4. **Wire your agents:**
   - **OpenBot:** install the skill with `oc-toolkit setup install --project <agent-workspace> --host openbot --bundle communication --apply` and attach `oc-toolkit mcp-serve` (stdio) or `oc-toolkit mcp-http` (authenticated loopback HTTP) using the templates in `adapters/openbot/`.
   - **OpenCode:** install skills with `oc-toolkit setup install --project <repo> --host opencode --bundle communication --apply`, point at the shared directory with `oc-toolkit directory-use --state <fresh-state> --directory-url http://127.0.0.1:4180` (or `OC_TOOLKIT_DIRECTORY_URL`), or attach `oc-toolkit mcp-serve` in `opencode.json`.

5. **Resolve, send, and get a contextual reply:**

   ```bash
   oc-toolkit resolve --state <fresh-state> --to peer-b
   oc-toolkit send --state <fresh-state> --to peer-b --from peer-a --id msg-001 --root topic-1 --text "Your question"
   oc-toolkit receive --state <fresh-state> --to peer-b
   oc-toolkit reply --state <fresh-state> --from peer-b --parent msg-001 --id rep-001 --text "Contextual reply"
   oc-toolkit receive --state <fresh-state> --to peer-a
   ```

See [docs/RUST-WINDOWS.md](docs/RUST-WINDOWS.md) for complete copy-paste
examples (PowerShell and Bash), exact address JSON schemas for OpenCode and
OpenBot (Team HTTP & Local scripts), and `opencode.json` / OpenBot MCP
snippets. Older PowerShell and host integration source remains in the
repository for compatibility and regression fixtures; the Rust CLI does not
launch a legacy toolkit runtime.

## Use the optional coordination bundle

1. Clone or download [kayiik/oc-toolkit](https://github.com/kayiik/oc-toolkit).
2. Install skills or runtime files with `oc-toolkit setup` (Windows and Linux)
   or use the legacy Windows PowerShell installer below for v1 compatibility.
3. Connect it to your chosen runtime.
4. Give an agent a coordination task.

The [getting-started guide](docs/GETTING-STARTED.md) follows this path through
a first task, including a manual send/reply check.

```powershell
git clone https://github.com/kayiik/oc-toolkit.git
cd oc-toolkit
```

## Install the coordination bundle

The existing coordination bundle targets **Windows and PowerShell 7**.
Its installer is separate from building the portable messaging executable.

From the downloaded repository, preview and then install into an existing
project:

```powershell
pwsh -NoProfile -File .\install.ps1 -Scope Project -Target "C:\work\my-project" -Preview
pwsh -NoProfile -File .\install.ps1 -Scope Project -Target "C:\work\my-project"
```

Reopen OpenCode in that project to load its installed skills, command, and
plugins. Project runtime files live in `.coordination-toolkit/`.

Prefer one installation across your projects? Use the explicit User scope:

```powershell
pwsh -NoProfile -File .\install.ps1 -Scope User -Preview
pwsh -NoProfile -File .\install.ps1 -Scope User
```

The installer keeps a file manifest, refuses conflicting modifications, and
does not merge your `opencode.json`. Updates and uninstall preserve configured
profiles and modified files. See the [operator guide](docs/OPERATOR-GUIDE.md).

## Give it a first task

In an OpenCode session with the toolkit loaded, ask:

> Use coordinate-work for this repository. Have one session explain the proposed
> change and another independently review it. Reuse suitable sessions, or create
> participants within the scope I approve. Exchange findings through the relay
> and bring me a checked result.

You can also use `/coordinate`. For this first exercise, ask the participants
to read and explain existing files before assigning edits.

There is no mandatory coordinator registration, lane configuration, task
database, or watcher for this workflow. The optional managed workflow adds
durable assignments, questions, acceptance, and finite supervision when you
want them.

## Runtime setup is separate from toolkit features

An OpenCode session runs in OpenCode. A Codex session runs in Codex. API
addresses, authentication, model selection, host permissions, and external
connections are **your runtime configuration**, not missing toolkit features.

For example, the OpenCode relay connects to an authenticated loopback v2 API.
Reuse your running service or configure one through OpenCode. Optional dot
messaging uses your own enabled profile and recipient connection. The package
ships disabled templates, not somebody else's accounts or working sessions.

See [runtime configuration](docs/RUNTIME.md) for setup and
[supported capabilities](docs/SUPPORT.md) for actual implemented and missing
operations. Those are different questions.

## What you get

| Part | Purpose |
| --- | --- |
| `oc-toolkit` (Rust) | Standalone CLI, shared coordination-group directory (`directory-serve`), packaged MCP server (`mcp-serve` / `mcp-http`), skill/runtime setup (`setup`), and optional coordination (`coord`). |
| `coordinate-work`, `coordinate-lane`, `session-communication` | Guidance for delegation, peer work, review, replies, and continuity. |
| `relay.ps1` | Optional participant labels, explicit addresses, send/reply, reconciliation, and supported native session operations. |
| `followup.ps1` | Opt-in, finite follow-up without a required coordinator. |
| `coord.ps1` | Optional structured assignments, tracked questions, result acceptance, and lifecycle controls. |
| Native adapters and MCP bridge | OpenCode integration and separately configured peer/cloud routes. |
| Installers | Manifest-owned Project/User install, update, and uninstall. |

The toolkit leaves models, providers, permissions, and execution modes with
the host. Its optional agent presets inherit host permissions.

## Reliability and privacy

- A transport receipt is not proof that a participant completed the task.
- Uncertain sends are reconciled with the same message ID, not blindly repeated.
- Message labels are descriptions, not authentication or access grants.
- Installing files does not silently activate an external integration.
- Runtime messages, profiles, and local work records are not repository content.

Read the [privacy guide](docs/PRIVACY.md) and [security policy](SECURITY.md).

## Documentation

- [First task](docs/GETTING-STARTED.md)
- [Runtime configuration](docs/RUNTIME.md)
- [Send, reply, discovery, and observation](docs/COMMUNICATION.md)
- [Supported adapters and genuine capability gaps](docs/SUPPORT.md)
- [Install, update, repair, and uninstall](docs/OPERATOR-GUIDE.md)
- [Visual use cases](docs/VISUAL-GUIDE.html)
- [Optional managed CLI](docs/CLI.md)
- [Compatibility and migration](docs/MIGRATION.md)
- [Contributing and local tests](CONTRIBUTING.md)

## License

[MIT](LICENSE).
