# Host adapters and activation

The coordination skills are tool-neutral. Native operations depend on the
adapter and host interface, not on a fixed coordinator topology.
See [SUPPORT.md](SUPPORT.md) for the operation matrix and
[RUNTIME.md](RUNTIME.md) for connection configuration.

## OpenCode

OpenCode v2 is the primary native transport. The lightweight relay supports
ordinary messaging without a managed coordinator. The optional `coord.ps1`
workflow adds assignments, control revisions, result acceptance, and finite
supervision.

The installed source plugin exposes `shared-message_send_message_to_dot`,
`shared-message_get_message_status`, and `shared-message_read_reply` when its
profile is configured. Caller identity comes from native execution; own-message
access does not grant access to arbitrary native session history or management.

## Codex

The standalone relay can queue a message to an explicit Codex thread and request
resume. This reuses the installed CLI's current authority and thread settings.
It does not invent an immutable source identity for an arbitrary CLI call.

The separately configured native-hook peer/source path binds an enrolled
conversation and workspace. A bounded OpenCode/Codex native exchange has been
verified; Codex-to-dot is not yet end-to-end qualified. Dot replies to Codex
are passive own-source reads, not an automatic wake.

Read [OPENCODE-CODEX-PEER.md](OPENCODE-CODEX-PEER.md),
[CODEX-NATIVE-SLICE.md](CODEX-NATIVE-SLICE.md), and
[CODEX-HOOK-REVIEW.md](CODEX-HOOK-REVIEW.md) before enabling that path.

## GitHub Copilot CLI

GitHub Copilot CLI has a **staged source-only binding**. Isolated SDK/backend
fixtures cover source identity, native hook/tool pairing, cross-origin read
denial, idempotency, and uncertain acknowledgments. Its actual CLI extension discovery/reload and live delivery remain **unverified**.

Normal bundle installation stages the adapter and a disabled template. It does
not register a Copilot extension. Explicit project registration uses:

```powershell
pwsh -NoProfile -File '<project>/.coordination-toolkit/adapters/copilot/install-extension.ps1' -Target '<project>' -ConfigPath '<absolute profile path>' -Preview
pwsh -NoProfile -File '<project>/.coordination-toolkit/adapters/copilot/install-extension.ps1' -Target '<project>' -ConfigPath '<absolute profile path>'
pwsh -NoProfile -File '<project>/.coordination-toolkit/adapters/copilot/uninstall-extension.ps1' -Target '<project>' -Preview
```

User registration additionally requires `-Scope User`, `-UserHome`, and an
explicit CLI-verified `-ExtensionsRoot`. Registration/uninstall use their own
ledger and retain modified files. Activation/reload remains a host operation.

The packaged extension imports `joinSession` itself and exports
`registerCopilotSource({ configPath, backendPath })`. Pass absolute profile/backend
paths, not a replacement `joinSession` or caller identity. Its source-only SDK
tools are `send_message_to_dot`, `get_message_status`, and `read_reply`.
Quiet return is not supported by this candidate; explicitly authorized active
enqueue is not a completed task or a coordinator report.

## Claude Code and additional tools

Claude Code has no native toolkit source binding. Shell-capable tools may read
the portable skills and invoke implemented relay operations, but that does not
create a native adapter or source-identity attestation.

Before adding a native source adapter, independently verify native caller and
workspace identity, the reply transport, two-origin isolation, uncertain-send
reconciliation, and install/uninstall behavior. Never derive authenticated
source identity from prompt text, a supplied session ID, or the newest local
history entry. See [HARNESS-CONTRACT.md](HARNESS-CONTRACT.md).
