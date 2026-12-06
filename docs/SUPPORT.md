# Supported capabilities

For the **Rust binary specifically**, use [the Windows capability inventory](RUST-WINDOWS.md).
Legacy binding evidence in this table does not automatically qualify the Rust code.

This table describes code and qualification scope, not whether a particular
user has configured a connection. Missing API addresses, credentials, enabled
profiles, or recipient subscriptions are runtime setup issues; see [RUNTIME.md](RUNTIME.md).

## Adapter matrix

| Path | Implemented operations | Verification and actual boundaries |
| --- | --- | --- |
| OpenCode v2 relay | Native discovery, explicit session creation, send/reply, bounded receive into independent state, active or quiet context, history/inbox/status, reconciliation, resume requests, attach command output, interrupt and deliberate deletion. | Fixtures, bounded worker/reviewer exchanges, and isolated native transport continuity. Received envelope identities remain assertions, not caller attestation. The host owns execution and terminal attachment. |
| Optional managed OpenCode workflow | Assignments, correlated questions/answers, report/acceptance, ownership revisions, finite supervision, handoff and conservative cleanup. | Local regression coverage and bounded native lifecycle exercises. Records are local coordination evidence, not cryptographic caller attestation or a lock against unrelated editors. |
| Codex standalone/native app-server | Queue to an explicit native thread; optionally request resume. An explicitly configured app-server can receive bounded native history; queue observation is separately experimental/opt-in. | CLI/schema fixtures and isolated native OpenCode/Codex assignment, follow-up, queue/history and return routing. Transport qualification is harness-driven, not autonomous task completion. No quiet-context, general activity or automatic queue-send reconciliation. |
| OpenCode/Codex profile-bound peer route | Native-bound source send/status, targeted queueing, correlated return through the configured native hook path. | Fixture coverage and a bounded native ask/answer exchange. Hook trust and exact source enrollment belong to runtime setup; broader lifecycle automation is not provided. |
| OpenCode source to dot | Native-bound own-message send/status/reply-read, callback delivery, correlated quiet return. | Fixture coverage and a bounded native Project-source roundtrip. This does not automatically qualify every installation scope or recipient transport. |
| Codex source to dot | Packaged native-hook candidate and passive own-reply reads. | Isolated fixtures; not yet end-to-end qualified. No automatic Codex wake from a reply. |
| GitHub Copilot CLI | Staged source-only extension/backend binding. | Isolated SDK/backend tests. Installed extension lifecycle and live delivery are not yet qualified. |
| Claude Code | Tool-neutral guidance may be read by the host. | No native toolkit source adapter or lifecycle integration. |
| OpenBot service | Exact enabled agent admission through an explicitly selected Local scripts store; saved native delivery status/answer read. | Versioned 0.81.3 contract and synthetic service/security fixtures. No live account/model qualification, quiet context, general history receive, remote Team transport or channel/thread substitution. |
| OpenBot native HTTP thread | Explicit native session/origin/server/agent/task/provider-thread binding; send, saved-route reply, bounded thread read/receive. | Native 0.81.3 fixtures plus a bounded real-agent contextual two-turn exchange/readbacks. Follow-up required recovery through an existing configured model route after upstream 429/404; no peer resend or uninterrupted original-route claim. No automatic MCP attachment, quiet context, channel fallback or WebRTC bootstrap. |
| Muse / Gemini Apps connector candidate | Existing MCP server can negotiate the standard `2025-11-25` tool-only dialect, retaining current ChatGPT/dot defaults. | Neutral stdio/loopback HTTP protocol and scoped-tool fixtures only. Real client login/tool calling, existing public ingress/auth and native private-chat delivery are separate, unverified gates. |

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
- Codex quiet delivery and general native activity observation are not implemented;
  app-server history/experimental queue receive does not certify model execution.
- Automatic native UI takeover, universal permission handling, and general
  cross-harness lifecycle control are not implemented.
- Copilot live extension lifecycle and Codex-to-dot end-to-end behavior need
  separate qualification before being advertised as supported.
- OpenBot WebRTC/channel access still needs a qualified host-bound client.
  The explicit native HTTP thread adapter has a bounded recovered two-turn
  exchange with same-session contextual answers and original-thread readbacks.
  The original model alias's upstream 429/404 was not repaired; only the
  isolated test temporarily used an already-configured working route. See
  [SERVICE-CONNECTORS.md](SERVICE-CONNECTORS.md).
- Muse/Gemini personal-service tool use and private-chat delivery are not
  established by a coding CLI, inference API, or local MCP fixture.
- The packaged runtime targets Windows/PowerShell 7; cross-platform hosting
  and broader concurrency hardening are not qualified.

Optional integrations do not block the basic OpenCode workflow.
