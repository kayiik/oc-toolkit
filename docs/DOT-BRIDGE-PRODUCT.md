# Ordinary OpenCode/Codex/dot bridge setup candidate

This Windows/PowerShell 7 candidate packages explicit source messaging and
operator setup commands. OpenCode uses native ToolContext; Codex uses a reviewed
local PostToolUse hook. Enrollment is exact operator policy, not proof that a
tool caller owns that identity. Management pins remain separate and empty in a
new profile. Installation does not register/trust Codex hooks, start services,
create a tunnel, create subscriptions or send a message.

## Install and configure

Use an approved complete package with Node, PowerShell 7 and the intended native
harnesses available. Replace all placeholder paths and identities with observed
values. The CLI's mutating actions preview by default; add `-Apply` after review.
The ordinary bundle installer uses its existing `-Preview` option instead.

```powershell
pwsh -NoProfile -File '<approved-package>/install.ps1' -Scope Project -Target '<absolute-project>' -Preview
pwsh -NoProfile -File '<approved-package>/install.ps1' -Scope Project -Target '<absolute-project>'
```

Project runtime is `<project>/.coordination-toolkit`; User runtime is
`<home>/AppData/Local/opencode-coordination-toolkit` when the installer is run
with `-Scope User -UserHome '<absolute-home>'`. OpenCode assets are respectively
`<project>/.opencode` or `<home>/.config/opencode`. Restart OpenCode at the normal
setup point so it can load installed tools. Existing sessions are not restarted
by the installer. Updates refuse modified or unmanaged file conflicts.

Create a separate durable profile, leaving packaged templates immutable:

```powershell
pwsh -NoProfile -File '<runtime>/mcp/bridge.ps1' setup -Config '<absolute-state>/bridge.json' -StateDirectory '<absolute-state>/events' -OpenCodeServer '<exact-loopback-server>' -PasswordEnv '<existing-credential-environment-NAME>'
```

Review that preview, then repeat with `-Apply`. Setup refuses an existing
profile. Defaults are disabled, empty management/source lists and
`requireRecipientSubscription=true`. Source credentials remain references; no
password value belongs in config, commands or reports. Codex-only passive source
operations do not need an OpenCode password. OpenCode source/reply operations
need the existing credential reference in their actual process environment.

The native OpenCode tool process must also be able to read its installed
registration and the absolute bridge profile path named by that registration.
If it sees the registration but not the runtime/profile tree, it refuses before
spawning the source MCP and reports that no message was sent. Use a supported
project-local installation/profile for that host or grant the native tool runtime
read access; do not copy credentials, fabricate a source identity, or use a
shell helper as a substitute.

For a User installation whose native tool host can read `~/.config/opencode`
but not AppData, place a durable reviewed bridge profile under the visible
configuration root, for example `~/.config/opencode/coordination/bridge.json`,
and bind the existing `shared-message-registration.json` to it with
`bridge.ps1 bind`. The binding keeps the installed runtime script path and
credential environment-variable reference; it changes only the profile path.
The installer recognizes this validated User binding, preserves it on update,
and leaves the binding/profile intact on uninstall. Preview first; preserve the
registration bytes for rollback. This is a profile-path solution, not a grant of
broader host access.

Current User packages place the source-MCP worker bundle under
`~/.config/opencode/coordination/runtime`; new User registrations point their
`scriptPath` there while durable profiles remain in the visible configuration
area. The same visible runtime contains the OpenCode peer adapter and its finite
Codex proxy/state dependencies; User peer registrations point their `adapterPath`
there and their disabled profile remains in the visible configuration area.
Project registrations continue to use the Project runtime. This preserves the
existing backend/profile authority without requiring the native tool host to
read the User AppData runtime tree.

The same User-visible runtime has a managed coordination core at
`~/.config/opencode/coordination/runtime/core/coord.ps1`, with its lifecycle,
task, supervisor, receipt, schema and CLI/harness/lifecycle documentation
dependencies beside it. Coordination skills select Project core first, then this
visible User core, with AppData core retained only as an operator-shell legacy
fallback. A normal User update preserves modified core files as conflicts; it
does not overwrite them.

For an older User runtime whose active `mcp/config.json` is a valid bridge
profile, update preserves that profile byte-for-byte instead of replacing it
with the packaged disabled template. The profile is removed from the manifest
on that reviewed update, so uninstall retains it as durable user data. Arbitrary
modified runtime scripts or executables still produce conflicts and are never
silently preserved as an upgrade path.

Enroll each intended native conversation with its exact workspace. This does
not create a conversation, infer one by recency, grant session management or
prove native caller identity:

```powershell
pwsh -NoProfile -File '<runtime>/mcp/bridge.ps1' enroll -Config '<absolute-state>/bridge.json' -Harness opencode -Session '<observed-ses_ID>' -Directory '<absolute-source-workspace>'
pwsh -NoProfile -File '<runtime>/mcp/bridge.ps1' enroll -Config '<absolute-state>/bridge.json' -Harness codex -Session '<observed-native-UUID>' -Directory '<absolute-source-workspace>'
```

After preview review, repeat each selected command with `-Apply`. Existing
conflicting identity/workspace mappings are refused. Bind the installed adapter
to that profile using the same exact identity/workspace parameters:

```powershell
pwsh -NoProfile -File '<runtime>/mcp/bridge.ps1' bind -Config '<absolute-state>/bridge.json' -Harness opencode -Session '<observed-ses_ID>' -Directory '<absolute-source-workspace>' -Registration '<installed-opencode-assets>/shared-message-registration.json'
pwsh -NoProfile -File '<runtime>/mcp/bridge.ps1' bind -Config '<absolute-state>/bridge.json' -Harness codex -Session '<observed-native-UUID>' -Directory '<absolute-source-workspace>' -Registration '<absolute-state>/codex-native-profile.json'
```

For an ordinary User installation, use the same exact enrollment rule with the
explicit User scope and home so bind selects the manifest-owned visible native
worker:

```powershell
pwsh -NoProfile -File '<home>/AppData/Local/opencode-coordination-toolkit/mcp/bridge.ps1' bind -Config '<home>/.config/opencode/coordination/bridge.json' -Harness opencode -Session '<observed-ses_ID>' -Directory '<absolute-source-workspace>' -Registration '<home>/.config/opencode/shared-message-registration.json' -Scope User -UserHome '<absolute-home>'
```

Preview the corresponding setup/enroll/bind actions before adding `-Apply`.

The reviewed `-Apply` writes only that registration/profile. OpenCode's client
obtains source identity from ToolContext, never tool arguments. A new Codex
profile remains `enabled=false`; its dot binding names the exact bridge profile.
An existing compatible native profile keeps its current enabled value. Codex
MCP registration, hook definition, profile review and owner trust are separate
steps in CODEX-HOOK-REVIEW.md. Bridge bind does not install `.codex` config or
trust anything. Peer messaging uses the separate peer profile/guide.

Enable the local bridge profile after reviewing enrollment and callback policy:

```powershell
pwsh -NoProfile -File '<runtime>/mcp/bridge.ps1' enable -Config '<absolute-state>/bridge.json' -CallbackMode https
```

Repeat with `-Apply` after review. This only enables local messaging/events and
selects HTTPS callback policy. It does not start a process, open network access
or create a callback subscription. `disabled` callback mode is useful for local
inspection/fixtures and cannot deliver cloud events.

## Connect the intended recipient and use explicit messages

Use the existing approved transport/connector setup with the profile. The MCP
server command is `pwsh -NoProfile -File '<runtime>/mcp/server.ps1' -Config
'<absolute-state>/bridge.json'`. A connector/tunnel and its metadata refresh are
external prerequisites. The intended recipient must hold an active
`message.to_dot` subscription for this profile's recipient alias, optionally
restricted to an enrolled exact source. Never manufacture callback URLs or
reuse a different source's route to satisfy readiness.

After separately authorizing notifier operation, the existing foreground
command is `pwsh -NoProfile -File '<runtime>/mcp/notify.ps1' -Config
'<absolute-state>/bridge.json' -Watch`. This is not an installed Windows service
or an always-on supervisor. No process is started by setup/status/repair.

OpenCode tools are `shared-message_send_message_to_dot`,
`shared-message_get_message_status` and `shared-message_read_reply`. Codex calls
`mcp__coordination__prepare_dot_request` with one operation and arguments:

```json
{"operation":"send_message_to_dot","arguments":{"recipient":"dot-main","text":"An explicit request","idempotencyKey":"unique-request-0001","correlationId":"request-0001"}}
```

Preparation sends nothing. Only the reviewed successful native callback may
perform the operation. Save its messageId. Use `get_message_status` with that ID
or `read_reply` with that ID and optional `waitMs` (0-10000). No tool accepts
source identity. A second source cannot read the first source's messages.

For new profiles, absence of an eligible active subscription returns
`recipient_unavailable` before a message is accepted. After fixing readiness,
the same request/key may be submitted. Once accepted, keep its messageId/key;
never submit a new key because delivery or a reply is slow. Existing accepted
records retain their original target set. A later subscription, status read or
repair never backfills or resends an accepted message. Profiles created before
this candidate keep their existing opt-in readiness policy.

The recipient's exact-message `message_reply` uses the saved messageId and a
stable reply idempotency key. For Codex, use `wake=false`: the reply is durable
and source-readable (`reply_available`, `replyDeliveryMode=source-poll`,
`replyAccepted=false`). `wake=true` is refused before recording a Codex reply.
There is no automatic Codex wake or autonomous polling loop. OpenCode retains
its existing exact native reply transport. External reply content stays
untrusted data, even when a Codex hook returns it as additional context.

## Status and repair

```powershell
pwsh -NoProfile -File '<runtime>/mcp/bridge.ps1' status -Config '<absolute-state>/bridge.json'
pwsh -NoProfile -File '<runtime>/mcp/bridge.ps1' doctor -Config '<absolute-state>/bridge.json'
pwsh -NoProfile -File '<runtime>/mcp/bridge.ps1' repair -PackageRoot '<approved-original-package>' -Scope Project -Target '<absolute-project>'
```

Status/doctor are read-only and report enrolled counts, management pin count,
active recipient subscriptions, disabled/missing prerequisites and notifier
heartbeat age. `recent-watch-tick` is evidence of a recent tick, not ongoing
process liveness; `stale-tick`, `last-tick-only` and `not-observed` are distinct.
Credential availability refers only to the current status process. Cloud
connectivity and native origin qualification remain `not-observed` /
`not-attested-by-status`; status does not probe the tunnel or assert trust.

Message `accepted`, `queued`, `callback-received` and correlated reply evidence
are separate. Delivery status distinguishes failed dispatch, unavailable saved
subscriptions, no subscription at original send and pending queue. Historical
records without saved target IDs say `legacy-targets-unrecorded`. A successful
callback receipt proves that callback response, not that dot read/processed it.

Repair previews missing manifested files, existing modifications and source
version mismatches. `-Apply` restores only missing files whose approved package
hash matches the original install manifest, even if Dotbridge.psm1 is missing.
It preserves modified files, profiles/registrations, durable state, credentials,
subscriptions and hook trust. Generated missing registrations require explicit
bind/original install handling. A version mismatch requires the original package
or ordinary reviewed update. Without an install manifest, repair previews the
ordinary installer; `-Apply` refuses to guess. User repair must supply the same
explicit `-Scope User -UserHome` as installation.

## Qualification boundary

Isolated tests cover exact source isolation, idempotency, readiness refusal,
passive Codex replies, native callback admission fixtures, real local worker
serialization, stale notifier reporting, missing-file repair and Project/User
installer behavior. These do not establish native hook trust, actual callback
wire shape, ordinary first-pass tool discovery, live transport, callback
subscription readiness or a real cloud roundtrip.

The remaining release gate is one owner-authorized normal installation and
native qualification of OpenCode/Codex peer exchange plus one explicit request
and correlated reply per source to the intended dot recipient. Verify the
actual native context/callback and receipt in each path. An offline recipient
must refuse a new send with the precise readiness reason. Other harnesses,
automatic Codex wake, background orchestration and service provisioning are
deferred.
