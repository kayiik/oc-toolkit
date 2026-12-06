# MCP bridge and native source messages

The optional bridge connects an explicitly configured recipient to selected
OpenCode management routes and separately authorized native source messages.
Connection setup is described in [DOT-BRIDGE-PRODUCT.md](DOT-BRIDGE-PRODUCT.md).
It is not required for ordinary local relay coordination.

## Two independent boundaries

**Management:** `sessions_list`, `session_read`, `session_send`, and
`session_reconcile` operate only on configured exact session/directory pins.
They do not provide global discovery, session creation, or permission approval.

**Native source messages:** enabled source tools bind a deliberate message to
the executing native origin. That source can inspect only its own message's
status and correlated reply. Source access does not expand the management
allowlist. A separately authorized reply targets the saved exact return route;
quiet delivery is the default and active wake must be explicit.

The bridge also exposes MCP discovery/tools/events/ping. Pinned-session
completion/question/error events and explicit `message.to_dot` submissions
have separate collection semantics. A question event is information, not a
native permission decision.

## Files and configuration

- `adapters/opencode/plugins/coordination/` and `shared-message-v2.mjs`: v2
  native source registration, pinned to `@opencode/plugin@2.4.1`.
- `adapters/opencode/source-profile.template.json`: disabled portable template.
  A configured profile is local data, not a repository asset.
- `mcp/config.schema.json`: runtime profile contract.
- `mcp/Dotbridge.psm1`, `ExplicitMessaging.ps1`, and `SourceMcpLoop.ps1`: bridge
  implementation and native own-origin message handling.
- `mcp/server.ps1`: stdio JSON-RPC, or separately authenticated loopback HTTP.
- `mcp/notify.ps1`: one-shot or explicitly hosted interval event collection.
- `mcp/PinnedHttps.cs`: constrained HTTPS callback transport.

The retired `mcp/session-mcp.ps1` entrypoint refuses execution. Use the native
source adapter and a configured profile rather than passing a source identity
to a generic MCP call.

## Source tools

The OpenCode source tools are:

- `shared-message_send_message_to_dot`
- `shared-message_get_message_status`
- `shared-message_read_reply`

The v2 plugin gets the executing session ID from the host and resolves the
directory through native session metadata. Caller identity is not a model tool
argument. Legacy tool files remain packaged for compatible installations.
Existing tool definitions are not replaced.

Codex and staged Copilot bindings have their own source/reply contracts;
see [NAMED-HARNESSES.md](NAMED-HARNESSES.md).

## Run fixture checks

From the repository root:

```powershell
pwsh -NoProfile -File tests/mcp.ps1
pwsh -NoProfile -File tests/pinned-https.ps1
pwsh -NoProfile -File tests/explicit-messaging.ps1
pwsh -NoProfile -File tests/mcp-protocol.ps1
```

These use fake credentials and loopback mocks, not a model account or public
callback. Bounded native OpenCode source/callback/reply tests additionally
support the Project-source path documented in [SUPPORT.md](SUPPORT.md).
No fixture result qualifies a different native adapter automatically.

## Opt-in standard tool-calling dialect

The main server retains `2026-07-28` as its existing/default custom-event
dialect. A client explicitly requesting **`2025-11-25`** instead receives that
standard dialect and the same scoped management tools. It does not acquire the
custom `events/*` or `server/discover` methods. Only these two dialects are
advertised; an unknown initialize version receives the existing supported
default, which an incompatible client must reject.

The standard dialect lists and dispatches only the four pinned management tools.
It refuses native `message_read`/`message_reply` even if the same legacy profile
enables those recipient tools. Existing native source/recipient interfaces keep
their separate default dialect and caller/enrollment checks.

Stdio tracks lifecycle per process/connection, with no HTTP headers or sessions.
Standard clients send `notifications/initialized` before normal tool operations.
Legacy lifecycle behavior is preserved for existing integrations.

The authenticated **loopback-only** HTTP transport supports the standard
Streamable HTTP request/JSON-response subset, not legacy SSE or server-initiated
streams. Standard clients advertise `Accept: application/json, text/event-stream`
and use JSON POSTs at `/mcp`. Initialize returns `MCP-Session-Id` and the selected
`MCP-Protocol-Version`. Subsequent calls use that session; a known session can
supply a missing version header, but conflicting/unsupported versions return
400 and unknown/expired sessions return 404. Session state is isolated across
interleaved clients, expires after 30 minutes, and is capped at 128 sessions.
`DELETE /mcp` retires only that protocol session. Local browser Origin requests
are refused. These IDs isolate protocol state, **not tenant/account authority**;
the configured local authentication and exact profile pins remain authoritative.

This is a local protocol compatibility candidate, not a public HTTPS/OAuth
ingress or actual Muse/Gemini qualification. See
[service connectors and qualification](SERVICE-CONNECTORS.md).

## Run a configured bridge

After previewing setup and enabling the intended profile:

```powershell
pwsh -NoProfile -File mcp/server.ps1 -Transport stdio -Config '<absolute profile path>'
```

The selected process environment/store provides the profile's credential
references. Do not put secret values in arguments, prompts, reports, or profiles.
Loopback HTTP additionally requires `DOTBRIDGE_LOCAL_TOKEN`; stdio is the normal
local MCP boundary. Do not expose the local transport publicly without a
separate security review.

## Delivery and reconciliation

- Admission, callback delivery, reply recording, native return acceptance, and
  completed model work are separate states.
- A timeout creates uncertainty. Reconcile the original marker/idempotency key;
  do not blindly repeat a POST or generate a replacement key.
- `replyRecorded` means reply text is durable. `replyAccepted` means the exact
  native return was accepted/reconciled. Pending, unknown, or rejected return
  states are not reported as a completed reply.
- Explicit source collection queues deliberate `message.to_dot` events.
  Legacy transcript collection observes configured pinned-session events;
  choose the intended mode in runtime configuration.

HTTPS callbacks require public HTTPS destinations without embedded credentials,
pin the resolved public address for each request, preserve TLS hostname checking,
and disable redirects, proxies, and cookies. Payload/response sizes are bounded.
Supported callback secrets use Windows DPAPI at rest; messages themselves are
ordinary local working data. See [SECURITY.md](../SECURITY.md) and
[PRIVACY.md](PRIVACY.md).

## Actual capability boundaries

The packaged bridge targets Windows/PowerShell 7. Cross-platform hosting and
broader concurrency hardening are not qualified. It is not a general approval
service or a universal native push stream. Host services, credentials,
subscriptions, and their renewal are normal runtime configuration.
