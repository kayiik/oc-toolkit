# Operator guide

For a first task, start with [GETTING-STARTED.md](GETTING-STARTED.md).
This page covers installation, updates, optional integrations, repair, and removal.
API services and credentials are [runtime configuration](RUNTIME.md);
[SUPPORT.md](SUPPORT.md) describes actual adapter capabilities.

## Install or update

Project scope is the default. From the repository/package directory:

```powershell
pwsh -NoProfile -File .\install.ps1 -Scope Project -Target '<project>' -Preview
pwsh -NoProfile -File .\install.ps1 -Scope Project -Target '<project>'
```

For a reusable installation across projects:

```powershell
pwsh -NoProfile -File .\install.ps1 -Scope User -Preview
pwsh -NoProfile -File .\install.ps1 -Scope User
```

`-UserHome '<home>'` explicitly selects a different home, for example in an
isolated installer test. The target directory/home must already exist.

Review the preview before applying. The installer refuses modified or unmanaged
conflicts, retains valid configured profiles, and removes only unchanged obsolete
managed files during updates. There is no force-overwrite option.

Reopen OpenCode after installing/updating config-time skills, commands, and
plugins. Existing native sessions retain their history.

## Installed locations

| Scope | Location |
| --- | --- |
| Project runtime | `<project>/.coordination-toolkit/` |
| Project OpenCode assets | `<project>/.opencode/` |
| User portable/operator runtime | `<home>/AppData/Local/opencode-coordination-toolkit/` |
| User native-visible coordination core | `<home>/.config/opencode/coordination/runtime/core/` |
| User OpenCode assets | `<home>/.config/opencode/` |

The visible core contains `relay.ps1`, `coord.ps1`, and their adjacent reference
docs. The portable/operator runtime also contains integration management such
as `mcp/bridge.ps1`. Both include relevant installed documentation.

## Ordinary coordination

Invoke `coordinate-work` or `/coordinate` from an existing session. Any session
can coordinate. The participant registry is optional, and direct addresses work
without configured coordinator/lane/task state.

```powershell
pwsh -NoProfile -File '<installed-core>/relay.ps1' help
pwsh -NoProfile -File '<installed-core>/relay.ps1' list -StateHome '<durable-state>'
pwsh -NoProfile -File '<installed-core>/relay.ps1' capabilities
```

Use an actual authenticated API route and native session identities. Keep shared
state outside disposable working folders. Other shell-capable agents can read
the portable runtime's `skills/` copies and use supported relay operations.

See [COMMUNICATION.md](COMMUNICATION.md) for the command interface.

## Optional managed work and integrations

- [CLI.md](CLI.md): opt-in coordinator/lane configuration, assignments, tracked
  questions, reports, acceptance, and finite supervision.
- [OPENCODE-CODEX-PEER.md](OPENCODE-CODEX-PEER.md): separately configured native peers.
- [CODEX-HOOK-REVIEW.md](CODEX-HOOK-REVIEW.md): native hook trust and setup.
- [DOT-BRIDGE-PRODUCT.md](DOT-BRIDGE-PRODUCT.md): preview-first profile setup,
  binding, enablement, and recipient readiness.
- [NAMED-HARNESSES.md](NAMED-HARNESSES.md): other host bindings and activation.

Profiles start disabled. Configure only the routes/accounts intended for the
installation. An ordinary coordination request does not silently enable an
external integration, trust a hook, or change a host's permissions.

## Status and repair

```powershell
pwsh -NoProfile -File '<operator-runtime>/mcp/bridge.ps1' status -Config '<profile>'
pwsh -NoProfile -File '<operator-runtime>/mcp/bridge.ps1' doctor -Config '<profile>'
pwsh -NoProfile -File '<operator-runtime>/mcp/bridge.ps1' repair -PackageRoot '<package>' -Scope Project -Target '<project>'
```

`repair` previews by default. Add `-Apply` only after reviewing that result.
It requires a selected package and does not guess or overwrite configured
profiles. Keep secret values out of command arguments and diagnostics.

## Uninstall

Run from a retained package/repository directory:

```powershell
pwsh -NoProfile -File .\uninstall.ps1 -Scope Project -Target '<project>' -Preview
pwsh -NoProfile -File .\uninstall.ps1 -Scope Project -Target '<project>'
```

For User scope, use `-Scope User` and the same `-UserHome` if you originally
selected one. Uninstall removes unchanged manifest-owned files and preserves
modified files, configured profiles, and coordination state for review.
It does not terminate your native sessions or operate an external account.
