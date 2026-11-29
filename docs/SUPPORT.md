# Supported capabilities

This table describes code and qualification scope, not whether a particular
user has configured a connection. Missing API addresses, credentials, enabled
profiles, or recipient subscriptions are runtime setup issues; see [RUNTIME.md](RUNTIME.md).

## Adapter matrix

| Path | Implemented operations | Verification and actual boundaries |
| --- | --- | --- |
| OpenCode v2 relay | Native discovery, explicit session creation, send/reply, active or quiet context, history/inbox/status, reconciliation, resume requests, attach command output, interrupt and deliberate deletion. | Isolated fixtures and bounded native worker/reviewer exchanges. The host owns execution and terminal attachment; a returned attach command does not open a terminal. |
| Optional managed OpenCode workflow | Assignments, correlated questions/answers, report/acceptance, ownership revisions, finite supervision, handoff and conservative cleanup. | Local regression coverage and bounded native lifecycle exercises. Records are local coordination evidence, not cryptographic caller attestation or a lock against unrelated editors. |
| Codex standalone queue | Queue to an explicit native thread; optionally request native resume. | CLI-contract fixtures and a bounded native queue/pickup/relay-return exchange. No standalone quiet-context, queue-read, or activity adapter. Resume acceptance does not certify processing. |
| OpenCode/Codex profile-bound peer route | Native-bound source send/status, targeted queueing, correlated return through the configured native hook path. | Fixture coverage and a bounded native ask/answer exchange. Hook trust and exact source enrollment belong to runtime setup; broader lifecycle automation is not provided. |
| OpenCode source to dot | Native-bound own-message send/status/reply-read, callback delivery, correlated quiet return. | Fixture coverage and a bounded native Project-source roundtrip. This does not automatically qualify every installation scope or recipient transport. |
| Codex source to dot | Packaged native-hook candidate and passive own-reply reads. | Isolated fixtures; not yet end-to-end qualified. No automatic Codex wake from a reply. |
| GitHub Copilot CLI | Staged source-only extension/backend binding. | Isolated SDK/backend tests. Installed extension lifecycle and live delivery are not yet qualified. |
| Claude Code | Tool-neutral guidance may be read by the host. | No native toolkit source adapter or lifecycle integration. |

The OpenCode v2 source plugin is pinned to `@opencode/plugin@2.4.1`.
The standalone Codex queue contract was checked against CLI `0.172.0`.
Verify the installed host contract before adopting a different version.

## Inspect what the relay exposes

```powershell
pwsh -NoProfile -File '<installed-core>/relay.ps1' capabilities
pwsh -NoProfile -File '<installed-core>/relay.ps1' capabilities -Tool opencode
```

This reports the adapter interface; it is not a runtime connectivity check.
Use status/readiness for your configured route and inspect an actual correlated
reply when qualifying delivery.

`native-context-required` means a specialized source operation must run through
its enabled native tool. It does not mean that a source message was sent.

## What the toolkit deliberately leaves to the runtime

- Starting and operating an OpenCode API service or Codex host.
- Model/provider selection, host permission prompts, and interactive/headless execution.
- Account credentials, callback endpoints, subscriptions, and their renewal.
- Terminal windows and externally requested ongoing monitoring.

These are configuration and execution responsibilities, not unsupported
coordination features.

## Genuine feature gaps

- Native adapters for additional harnesses must be implemented and tested.
- The Codex standalone route has no quiet delivery or native queue-read/activity interface.
- Automatic native UI takeover, universal permission handling, and general
  cross-harness lifecycle control are not implemented.
- Copilot live extension lifecycle and Codex-to-dot end-to-end behavior need
  separate qualification before being advertised as supported.
- The packaged runtime targets Windows/PowerShell 7; cross-platform hosting
  and broader concurrency hardening are not qualified.

Optional integrations do not block the basic OpenCode workflow.
