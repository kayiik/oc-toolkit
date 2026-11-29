# Coordinator-optional migration

This release adds a lightweight relay and tool-neutral coordination guidance
without removing the existing managed workflow.

## What changed

- `relay.ps1` supports optional participant announcements, direct addresses,
  send/reply, observation, reconciliation, and supported native session operations.
  Ordinary messaging needs no coordinator, lane, assignment, or watcher.
- `opencode-session.ps1` shares the OpenCode v2 transport across the relay,
  managed workflow, MCP bridge, and PowerShell peer return.
- Active delivery uses the native prompt queue. Quiet context uses synthetic
  input with `resume:false`; synthetic input alone is not inherently quiet.
- Native v2 messages are normalized for existing managed clients, including
  top-level user text, typed content, history, and inbox observation.
- The Codex queue adapter uses the installed CLI's documented operation for an
  explicit thread, independently of coordinator/source enrollment.
- `followup.ps1` supplies optional finite follow-up. Arming records intent;
  explicitly running it starts checks.
- The v2 source plugin obtains the executing native session ID and resolves its
  directory through native metadata. Its three dot tools take no caller-identity
  arguments and do not replace an existing tool with the same name.
- The optional Codex PowerShell launcher affects only the selected child process.

## What stays compatible

Existing `.coordination/config.json`, assignments, control records, profiles,
receipts, and registrations are not converted automatically. The optional
`coord.ps1` workflow retains assignment/report/acceptance and its finite guard.
In-flight work keeps its exact reporting contract.

V2 chooses models and agents on sessions, not on individual prompts. Legacy
per-send overrides fail before dispatch instead of being silently translated.
Returned attach commands use the v2 `opencode --server ... --session ...` form.

Profile-bound peer/dot adapters retain their source and management boundaries.
A registry announcement does not enroll a native source or expand a profile.

## Adopt incrementally

1. Preview an update in the intended scope and review conflicts.
2. Preserve configured profiles and any in-flight assignment's return route.
3. Use a durable `-StateHome`/`COORDINATION_HOME` for new ordinary relay work.
4. Announce participants only when discovery labels are useful; direct addresses
   need no registry entry.
5. Opt into managed assignments or finite follow-up when the task needs them.
   Do not run a second reminder over an assignment's existing guard.

API addresses, credentials, host execution modes, and recipient connections
are [runtime configuration](RUNTIME.md), not migration limitations.

## Verification

The local suites cover relay routing, idempotency, native-shaped history/inbox
reconciliation, non-JSON/error responses, source identity binding, child-only
launching, and manifest-owned Project/User install/update/uninstall.

Bounded native exercises cover OpenCode worker/reviewer messaging, quiet inbox
admission, a Codex queue/pickup/return exchange, and a Project OpenCode-to-dot
correlated roundtrip. These results support those paths; they are not proof of
every model, recipient transport, installation scope, or host lifecycle action.

Private run identifiers, model choices, workspaces, and runtime recovery logs
are not part of this migration guide. See [SUPPORT.md](SUPPORT.md) for current
capabilities and [RELEASE-CHECKLIST.md](RELEASE-CHECKLIST.md) for repeatable checks.
