# Session communication and coordination

## Portable messaging

**Current runtime: Rust (`oc-toolkit`).** See [setup and usage](RUST-WINDOWS.md)
for building from source, the shared coordination-group directory, packaged
MCP tools (`mcp-serve` / `mcp-http`), native adapters (OpenCode, OpenBot Team
HTTP & Local scripts, Codex, Copilot, mailbox, webhook), skill setup, and
optional coordination commands.

The earlier PowerShell relay, native profile-bound dot/Codex bindings, and
coordination bundle remain available on their original paths for v1
compatibility and regression fixtures.

## Existing relay and coordination bundle

`relay.ps1` provides lightweight discovery and native destination routing.
It does **not** require a configured coordinator, lane, task, project database,
or running watcher. The tool-neutral practices are in [PROTOCOL.md](PROTOCOL.md).
The older structured OpenCode workflow remains optional; see [CLI.md](CLI.md).

## Install once, work anywhere

For work spanning disposable folders, preview/apply a User install from the
package using its real `install.ps1`. This installs files, not an active bridge
service or subscription. The runtime exposes ordinary PowerShell commands.

```powershell
pwsh -NoProfile -File .\install.ps1 -Scope User -Preview
pwsh -NoProfile -File .\install.ps1 -Scope User
$runtime = Join-Path $HOME '.config/opencode/coordination/runtime/core'
$relay = Join-Path $runtime 'relay.ps1'
$state = 'C:\coordination\release-work'
```

The portable User runtime also lives at
`<user-home>/AppData/Local/opencode-coordination-toolkit/`, including these
commands, docs, and tool-neutral `skills/`. Other shell-capable agents can use
those files without registering an OpenCode role. A Project install puts the
runtime at `<project>/.coordination-toolkit/`; keep that directory intact if the
project is temporary.

Use the same `-StateHome $state` in cooperating sessions, or set
`COORDINATION_HOME` in their environment. With neither supplied the default is
the current user's local application-data `coordination-toolkit/state` directory
(or `.local/share/coordination-toolkit/state` where needed). No state is kept
in the toolkit checkout by default.

Only relevant commands create state. `list`, `find`, and `capabilities` do not
initialize an empty home. Native server addresses are explicit; no server is
started or selected by recency. Credentials are environment/store references.

## Address or announce a participant

An address is a small JSON object:

```json
{
  "tool": "opencode",
  "session": "ses_actual_native_id",
  "route": {
    "server": "http://127.0.0.1:4096",
    "directory": "C:/work/app",
    "username": "opencode",
    "passwordEnv": "OPENCODE_SERVER_PASSWORD"
  }
}
```

Substitute the actual known server/session. `directory` is optional for a
direct OpenCode session address; when provided it is validated against native
session metadata. General relay targets may include child sessions. Managed
lane adoption retains its narrower top-level-session rules.

The registry accepts other tool types, but acceptance of metadata is not proof
of a working transport. An address can be supplied as `-AddressFile <json>`,
`-AddressJson <json>`, or via the OpenCode convenience flags below.

```powershell
& $relay announce -StateHome $state -Tool opencode `
  -Session 'ses_actual_native_id' -Server 'http://127.0.0.1:4096' `
  -Directory 'C:\work\app' -Label implementation -Project release `
  -Notes 'Understands the API change'
& $relay list -StateHome $state
& $relay find -StateHome $state -Query API
& $relay find -StateHome $state -To implementation
& $relay resolve -StateHome $state -To implementation
```

Announcing the same address refreshes one entry and last-seen time; omitted
label/project/notes are retained. It does not validate that a participant is
currently live or start a heartbeat. Send/read/status update last-seen when
native activity is successfully observed. Old last-seen data is just a hint.

`-To` matches a registry ID, exact label, or native session ID. Multiple matches
require selection of a concrete entry ID; the relay never guesses the newest.
Any participant can update or remove entries. There is no ownership or audit
system for discovery.

```powershell
& $relay forget -StateHome $state -To implementation
```

That removes a list entry only. It does not stop/delete a native session or
make its explicit address unusable.

## Send, ask, answer, delegate, report

These are the same mechanical operation. Put the intent, context, practical
boundaries, and desired result in the message.

```powershell
& $relay send -StateHome $state -To implementation -From planning `
  -MessageId release-question-1 `
  -Text 'Does this change need backward compatibility? Reply with the contract.'
```

If `planning` is a unique announced participant, its concrete address is saved
as the reply route. A free-form `-From` is also allowed; it is a description,
not authentication. `-ReplyTo <announced participant>` or
`-ReplyAddressFile <json>` can supply an explicit return route.

The message carries its ID, optional sender, JSON reply address, correlation,
context, and body. No privilege is attached to "coordinator" or another label.

For sessions sharing the same state:

```powershell
& $relay reply -StateHome $state -InReplyTo release-question-1 `
  -From implementation -MessageId release-answer-1 `
  -Text 'Yes. Here is the existing contract and the required compatibility.'
```

`reply` uses the original record's concrete reply address, even if the sender
has since been unlisted. It does not depend on coordinator configuration.
With separate state, explicitly receive the envelope from the chosen native
destination. This imports a local incoming receipt without needing the sender's
filesystem:

```powershell
& $relay receive -StateHome $workerState -To implementation -Limit 20
& $relay reply -StateHome $workerState -InReplyTo release-question-1 `
  -From implementation -MessageId release-answer-1 `
  -Text 'Here is the checked result.'
```

`receive` observes bounded native history/inbox inputs; it never wakes, replies,
announces, or enrolls a source. Incoming records are namespaced by the receiving
address and asserted return identity. If different senders reuse a message ID,
select the printed `-ReceiptPath` rather than guessing which sender is newest.
Sender labels and envelope return addresses are **assertions, not native caller
attestation**. Observing a native message does not authorize its instructions.

Use `-CorrelationId <root-id>` to carry a root context across turns. `reply`
preserves it automatically. `-ReplyAddressJson` can supply a configured explicit
return route without an address file; never embed credential values.

For longer context use `-TextFile` instead of `-Text`. Optional `-Context` can
carry a short explanation/reference. Local file paths are references, not
automatic uploads. Share actual content or an accessible link with remote peers.

### Active versus context delivery

The default `-Delivery active` calls OpenCode v2 `session.prompt` with
`resume:true` and native `delivery:queue`. It can start a model turn. The host,
not the toolkit, owns the inbox/queue and execution.

`-Delivery context` calls `session.synthetic` with **`resume:false`**, leaving
input in the native inbox without scheduling a turn. Synthetic input by itself
is not inherently quiet in v2. Do not use context delivery when work must begin.

The relay does not select/change session agents, providers, models, or
permissions. The existing managed workflow now rejects legacy per-send
agent/model overrides rather than sending unsupported v2 prompt fields.
No existing configuration is silently rewritten.

## Inspect and reconcile

```powershell
& $relay status -StateHome $state -To implementation
& $relay read -StateHome $state -To implementation -Limit 20
& $relay inbox -StateHome $state -To implementation
& $relay reconcile -StateHome $state -MessageId release-question-1
```

These reads do not wake the destination. History is returned as native v2
messages, newest first; pending context may still be in the native inbox.

Receipts are small recovery records under `messages/<message-id>.json`, not a
task database or a queue. `accepted` is native admission, not delivery, an
answer, or completed work. `accepted-reconciled` means the saved marker was
found in bounded native history or the native inbox after an uncertain result.

Reusing the same message ID with the same payload never submits again. A
different payload under that ID is rejected. Unknown stays unknown if no
native observation resolves it; no automatic replacement is sent. Retain the
receipt printed in a failed/uncertain result and inspect before a deliberate
new message. A bounded negative lookup does not prove nondelivery.

## Choose sessions at runtime

Read-only native discovery is separate from announcing:

```powershell
& $relay discover -Server 'http://127.0.0.1:4096' -Directory 'C:\work\app'
$created = & $relay create -StateHome $state `
  -Server 'http://127.0.0.1:4096' -Directory 'C:\work\app' `
  -Title 'Review the API change' -RequestId review-session-1 | ConvertFrom-Json
```

`create` creates one native session record. It does not assign a role, announce,
prompt, start supervision, or open a terminal. Use its returned address for
headless messages, or run its returned `attach` command interactively.
The actual v2 attach form is:

```text
opencode --server '<server-origin>' --session '<native-id>' '<directory>'
```

`attach` and `resume` validate an existing address and return that command;
they do not open a window. An agent can launch it in an appropriate terminal
using its host's supported shell facilities.

Creation records live under `creations/`. Repeating a stable `-RequestId`
returns its record without another POST. If the outcome is unknown, use native
discovery to identify what happened; do not create a replacement blindly.

```powershell
& $relay attach -StateHome $state -To implementation
& $relay interrupt -StateHome $state -To implementation -Yes
# Only when deliberately retiring this exact native session:
& $relay delete-session -StateHome $state -To implementation -Yes
```

Unlisting, stopping a reminder, interrupting work, and native deletion are
separate operations. Preserve existing/unrelated sessions.

## Optional finite follow-up

If the host has a suitable finite reminder, use it. Otherwise:

```powershell
$followup = Join-Path $runtime 'followup.ps1'
$expiry = [DateTimeOffset]::UtcNow.AddHours(1).ToString('o')
& $followup arm -StateHome $state -Id api-answer `
  -To implementation -From planning -QuestionId release-question-1 `
  -Text 'Please answer the outstanding compatibility question.' `
  -EveryMinutes 15 -MaxNudges 2 -ExpiresAt $expiry
& $followup once -StateHome $state -Id api-answer
```

`arm` starts no process. `once` performs one due check. Explicitly invoke
`run -StateHome ... -Id ...` in an appropriate host-managed foreground/background
process if repeated finite checks are wanted. It exits on a correlated bridge
reply, cancellation, expiry, or the attempt limit. There is no subscription.

The helper snapshots the concrete sender/return address at `arm`; reusing a
discovery label does not redirect an existing reminder. A correlated question's
reply is also checked in that exact source's native inputs when its receive
adapter is configured, even when the peers have separate state homes.
`arm -Delivery context` selects a quiet OpenCode reminder; the default remains
active. Neither mode promises the model has processed the reminder.

Busy/pending-tool/unobservable activity spends no nudge budget. Uncertain
nudges are reconciled rather than replaced. A stop request does not interrupt
the participant. If completion/answer arrives outside the shared bridge records,
the responsible agent must explicitly stop the reminder:

```powershell
& $followup status -StateHome $state -Id api-answer
& $followup stop -StateHome $state -Id api-answer
```

## Current cross-tool boundary

### Standalone Codex queue destination

The existing native queue capability is exposed without requiring an OpenCode
source profile or a coordinator:

```powershell
$codexAddress = @{
  tool = 'codex'
  session = '<actual-thread-uuid>'
  route = @{ directory = 'C:\work\app' }
} | ConvertTo-Json -Depth 10 -Compress
& $relay announce -StateHome $state -Label codex-implementation `
  -AddressJson $codexAddress
& $relay send -StateHome $state -To codex-implementation -From planning `
  -MessageId codex-review-1 -Text 'Review the change; reply to the carried address.'
```

This invokes documented `codex queue --thread ... --message ...`. It uses the
thread's existing model and the CLI's existing authority; no profile, credential,
feature, or model override is applied. `route.codexPath` can select an existing
native executable or PowerShell launcher. Command-shell `.cmd`/`.bat` strings
are not constructed; use the native executable/PowerShell launcher instead.

Add `-Wake` to an initial send only when a native `--resume` request is wanted.
The native command can exit successfully even if resume failed with a warning;
the receipt records `wakeRequested`, not wake success. Queueing alone does not
prove an idle session started or an active session consumed the message.

`-Delivery context` is unsupported for Codex: queueing is not a verified quiet
context operation. The host may consume an accepted queue input even without an
explicit `-Wake`. A nonzero/uncertain result stays unknown, and the same message
ID never automatically queues again. Inspect the native thread before a
deliberate new submission. Other shell-capable tools can use this relay and
reply to a carried OpenCode address without becoming OpenCode-bound sources.

An explicitly selected app-server can also be used:

```text
route.remote                configured native ws/wss endpoint
route.remoteAuthTokenEnv    existing credential environment reference
route.codexHome             optional existing child-only data/config home
route.nativeRead            true to receive bounded native history inputs
route.experimentalQueue     true to also inspect the experimental native queue
```

These are configured values, not default endpoints or a request to start a
daemon. Remote queue calls pass native `--remote`/`--remote-auth-token-env`
options, not local-server `-C` options. Non-loopback remotes require WSS and an
explicit credential reference. Credential values never enter command arguments.
The remote host owns its working directory and native settings.

`receive` can inspect an exact configured app-server thread using bounded
`thread/items/list`; `thread/queue/list` is separately opt-in and experimental.
The native thread ID and working directory must match. The queue can already
have drained, so queue-only absence does not prove nondelivery. A received user
input is not proof of model completion. General activity, native quiet context,
and automatic queue-send reconciliation are not provided.

Codex CLI 0.172.0 contract fixtures and opt-in isolated native transport tests
cover the selected path. The native harness creates fresh OpenCode services and
optionally a fresh Codex app-server, with separate state and exact returned IDs.
It drives bounded native messages and records their visibility/return routing;
it does not claim an autonomous model task or use a live user's sessions.

The optional `<runtime>/adapters/codex/host.ps1` forwards native Codex arguments,
stdin/stdout and exit status while putting installed non-Store PowerShell 7
first on the **child-only** PATH. Optional `COORDINATION_CODEX_EXE` and
`COORDINATION_PWSH` name existing absolute executables, not secrets. Select the
launcher through `route.codexPath` when needed. It never changes global PATH,
native sandbox policy, permissions, models, or hook trust.

A fresh owner-approved disposable **workspace-write** validation used that
launcher and completed a real queue task, native tool-driven relay reply, and
original OpenCode inbox admission with the correct result. This is bounded
cross-tool work evidence, not automatic wake, quiet/read support, a native-hook
pass, or authority to change any other session's sandbox mode.

```powershell
& $relay capabilities
```

| Destination | Implemented route | Operation boundary |
| --- | --- | --- |
| OpenCode v2 | Standalone relay/native API; same-tool multi-way send/reply and session operations. | The host executes the turn; transport acceptance is not task completion. Connection/model settings are runtime configuration. |
| Codex native queue/app-server | Standalone queue; explicitly selected compatible app-server history/experimental queue receive. | Resume is explicit. No quiet delivery or general activity adapter. The host owns scheduling and processing. |
| OpenBot service agent | Explicit native Local scripts store and exact enabled agent; send and saved `delivery` read. | No quiet delivery, general inbox receive, remote Team HTTP or channel/thread substitution. Status/answer is distinct from a native relay reply. |
| OpenBot native HTTP thread | Explicit encrypted native session and exact origin/server/agent/task/provider-thread mapping; send, saved-route reply, native read/receive. | Fixtures plus a bounded recovered real-agent contextual two-turn exchange and original-thread readbacks. The existing admitted follow-up was consumed without resending after a test-only configured-route selection; no shared gateway changes or uninterrupted original-route claim. No automatic registry changes, sign-in, quiet delivery, channel fallback or WebRTC bootstrap. See [SERVICE-CONNECTORS.md](SERVICE-CONNECTORS.md). |
| Muse/Gemini Apps tools | Existing scoped MCP server has an opt-in standard tool-calling dialect. | Neutral protocol fixtures, not real client/account/ingress or private-chat delivery qualification; see [SERVICE-CONNECTORS.md](SERVICE-CONNECTORS.md). |
| Existing profile-bound Codex peer | Existing enabled native peer source tool/profile remains an alternative. | Preserve its native caller handling, configured recipient, and distinct receipt/status IDs. General registry metadata does not expand this profile. |
| Configured dot participant | Native source send/status/own-reply tools, including the v2 plugin. OpenCode Project-source callback, correlated reply-read, and quiet return have bounded native coverage. | `native-context-required` is not a send. A registry entry grants no source-profile or management authority. Source adapters have separate reply/wake semantics. |
| Claude/Copilot/other tooling | Read the shared practices; call shell relay when capable, or use independently implemented native paths. | Staged/source-only assets are not new live support. Unknown destinations return `unsupported`, not pretend delivery. |

A shared registry label does not enroll a source in a Codex/dot profile.
Do not evade a host-denied source operation by changing routes or identities.
See [RUNTIME.md](RUNTIME.md) for connection setup and [SUPPORT.md](SUPPORT.md)
for adapter operations; an unconfigured route is not a missing relay feature.

The specialized MCP and PowerShell peer-return paths share the v2 transport;
the MCP path has a bounded native quiet-inbox admission pass. The Codex hook's
OpenCode destination also uses v2 routes and native response shapes, with strict
fixture coverage. This is not a new live Codex hook or cloud-path qualification.
Source/recipient bindings remain unchanged. Do not infer additional authority
or compatibility from a registry entry.

Fresh installations include the auto-discovered `.opencode/plugins/coordination`
plugin, pinned to `@opencode/plugin@2.4.1`, alongside legacy tool files. The
installer does not merge the owner's OpenCode configuration or enable a profile.
Each native v2 invocation resolves the executing session's actual directory;
callers cannot provide their own session identity. Binding an existing
`all-sessions` source policy verifies authenticated exact metadata without
adding static enrollment or expanding management routes. The same policy never
waives Codex enrollment.

Fixture proof and bounded native evidence are distinct. The migration's
current evidence is recorded in [MIGRATION.md](MIGRATION.md); historical
specialized-path boundaries remain in [RELEASE-CHECKLIST.md](RELEASE-CHECKLIST.md).
