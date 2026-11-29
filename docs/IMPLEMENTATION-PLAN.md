# Implementation structure and extension points

The toolkit separates reusable coordination guidance, message transport, and
host execution. Start with [COORDINATION-DESIGN.md](COORDINATION-DESIGN.md)
for the architecture and [SUPPORT.md](SUPPORT.md) for supported operations.

## Components

- `relay.ps1` owns lightweight participant addresses, message records, replies,
  and uncertain-send reconciliation.
- `opencode-session.ps1` adapts the OpenCode v2 API for several toolkit clients.
- `codex-queue.ps1` reuses documented native queue submission.
- `coord.ps1` and lifecycle/task helpers provide the optional managed workflow.
- `followup.ps1` and `supervise.ps1` provide their respective opt-in finite checks.
- Native source adapters bind specialized sends and own-reply reads to host context.
- Installers map explicit source files into manifest-owned runtime locations.

## Extending the toolkit

1. Identify the exact host operation and its supported API/CLI contract.
2. Keep addresses, credentials, models, and account lifecycle in runtime configuration.
3. Implement truthful admission/reconciliation/reply semantics for that adapter.
4. Test source isolation, duplicate/unknown outcomes, and modified-file preservation.
5. Qualify native behavior independently before adding an end-to-end support claim.

Use fake homes, workspaces, credentials, and loopback services for default tests.
Native integration tests are additional, explicitly selected checks.

## Runtime responsibility is not a feature gap

An existing service executes API requests; the toolkit need not provision that
service to communicate through it. An attach command is handed to the host
terminal. Closing a managed assignment does not implicitly delete its native
session. These are operation boundaries, not missing deployment features.

Actual extension work includes additional native adapters, Codex queue
observation, cross-platform qualification, and broader lifecycle automation.
See the [roadmap](../NEXT-STEPS.md).
