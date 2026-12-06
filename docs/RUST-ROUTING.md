# Shared messaging route: Rust candidate

**Historical checkpoint.** This page describes the first Rust slice and its
rollback to the previous runtime. For the subsequent standalone Windows
implementation, see [Rust Windows setup, usage and inventory](RUST-WINDOWS.md).

Rust is the target core. This slice replaces **one native destination operation**
and reuses the existing phonebook, roles, receipts and provider bindings.
`oc-toolkit` can send to a named OpenCode session without PowerShell. For
existing relay/coordination callers the Rust transport is selectable per
process. Registering contacts, running managed coordination, and the retained
provider shims still use their existing runtimes.

```text
relay announce / forget ──► STATE/participants.json
                                  │
plain Rust send --to NAME ── exact resolve ─┐
relay send -To NAME ── existing resolver ───┼──► Rust submit ──► OpenCode native API
coord send -Lane NAME ── lane + role checks ┘

same phonebook, other destination:
  OpenBot / Codex  ─► retained native adapter (one selection, one attempt)
  ChatGPT/dot     ─► native-context-required ─► enabled source tool in the host
```

## What's actually shared

| Step | Source | Behavior |
| --- | --- | --- |
| Register / resolve | `bin/relay.ps1` (`announce`, `forget`, `Matches`); `src/phonebook.rs` | Same `participants.json`: concrete address, stable participant ID and optional label. Match exact ID, label or session; refuse ambiguity. Registration is not permission. |
| Plain `send` / `reply` | `src/main.rs`, `src/relay.rs` | Persist a reservation before posting; share `messages/ID.json`, payload hash and lock convention with relay. Explicit replies take a receiver-local incoming receipt, registered return address, parent ID and correlation root. The public Rust slice sends to one destination per operation. |
| Managed send | `bin/coord.ps1` (`Get-Lane`, `Send-Message`) | A lane name resolves to its pinned workflow route, **not** to whichever registry entry most recently used that name. Keep lifecycle/edge/revision checks, managed marker, durable dispatch receipt and original body. It calls the same Rust submission as plain send after those checks. |
| Native operation | `src/lib.rs` (`submit`, `Native::pinned`, `observe`); `bin/opencode-session.ps1` (`Invoke-SelectedRustCore`) | Verify the exact server/session/directory. POST once to `prompt` or `synthetic`. Preserve active/quiet flags, per-caller queue/query semantics and native admission ID when present. No model selection; no retry on redirect, failure, or timeout. |
| Return / failure | `bin/relay.ps1` (`Receive-Native`, `Reconcile-Record`); `src/relay.rs`; `src/lib.rs::observe` | Existing receiver extracts addressed native input. Rust reconciliation checks the first line of an actual native input in bounded history/inbox; a quote in assistant text is not evidence. An unknown send stays unknown without observation. |
| Other adapters | `src/lib.rs::binding`, `src/retained.rs`, `bin/openbot-team.ps1`, `bin/openbot-service.ps1`, `bin/codex-queue.ps1` | Optionally select the existing relay by absolute path before sending. Rust passes an exact address and message data over stdin. Registration, credentials, provider receipt and retry behavior remain those of the existing adapter. No retry through another provider. |
| ChatGPT/dot | `adapters/opencode/shared-message-v2.mjs`, `adapters/opencode/shared-message-client.mjs`, `mcp/ExplicitMessaging.ps1`, `adapters/dot/codex-source-client.mjs` | For a registered alias pointing to `dot-main`, standalone returns `native-context-required`, `submitted:false` and the native tool name. The enabled source-bound host actually calls it. The host supplies source identity; local labels cannot impersonate another source. Keep own-message status and correlated reply reads. Codex-to-dot hook coverage is fixture-only. |

The result describes **the route's evidence**. Native admission isn't
delivery to a person, their reply, or task completion. A provider without an
ID can report acceptance without fabricating one. An API error after a POST
can be uncertain even if its HTTP response looks definite.

## Try the candidate in a disposable checkout

Build `cargo build --locked` (Rust 1.89+). The local native fixture needs no
real credentials, agents or server:

```powershell
pwsh -NoProfile -File tests/rust-shared-route.ps1 -Binary ./target/debug/oc-toolkit.exe
```

For a **separately authorized** pair of registered routes, example syntax is:

```text
oc-toolkit resolve --state STATE_DIR --to worker
oc-toolkit send --state STATE_DIR --to worker --from planner --id note-001 --root topic-1 --text "Build available."
oc-toolkit reply --state RECEIVER_STATE --from worker --receipt INCOMING_FILE --id note-002 --text "Noted."
```

Omit `--text` to pass a body on UTF-8 stdin. `COORDINATION_HOME` can supply
the state directory. For the legacy receiver, `relay.ps1 receive -StateHome
RECEIVER_STATE -To worker` returns the saved incoming receipt. Each host can
keep independent state and registrations. Don't guess another host's path.
For uncertain results, inspect the existing receipt; repeating the same
address/payload/ID only reconciles, never silently sends a replacement.

## Installation, migration and rollback plan

1. Build the locked release for the target triple; review the executable hash
   and regression packet. The present Rust qualification is Windows x64 with
   local native-shaped endpoints. The older six Go builds do not qualify
   six Rust targets. Cross-target builds and platform-specific tests precede
   distributing those Rust binaries.
2. Stage a versioned binary beside the **existing** toolkit, not over its
   phonebook, source profiles, hooks or installer. For plain Rust use, invoke
   the binary directly. To select it for an authorized existing relay/managed
   process, set `OC_TOOLKIT_RUST_CORE` to its absolute executable path **in
   that process only**. If using retained OpenBot/Codex from the Rust CLI,
   set `OC_TOOLKIT_LEGACY_RELAY` to the approved absolute `relay.ps1` path.
   Do not pass tokens/password values as arguments. ChatGPT remains in its
   enabled native source context regardless of either setting.
3. Start with a disposable project and inspect a known-address send and saved
   return. Keep the original command's control checks and state. Skill
   installation remains the separate, proposed per-host plan in
   [ARCHITECTURE.md](ARCHITECTURE.md); no new installer/activation is implied.
4. Roll back by ending/unsetting that process selection and using the previous
   command/binary. Keep the phonebook, incoming/outgoing receipts, locks and
   managed dispatch records. Reconcile outstanding IDs before any explicit
   resend. Never invoke both transports for one uncertain intent. Uninstall
   only the staged binary after readers finish.

## Deliberately retained limits

OpenCode requires a configured reachable loopback endpoint (or an already
configured forward); its adapter cannot derive a host from a session ID.
Only OpenCode's native write is ported in this slice. OpenBot Team/local and
Codex remain their exact existing bindings; quiet OpenBot delivery, universal
Codex wake/read, arbitrary cloud inboxes and automatic account discovery are
not supplied. Shell use cannot enroll a source for ChatGPT. The earlier Go
prototype was superseded by the Rust runtime documented in
[RUST-WINDOWS.md](RUST-WINDOWS.md). See [SUPPORT.md](SUPPORT.md) for
provider-specific qualification and [COMMUNICATION.md](COMMUNICATION.md) for
legacy commands.
