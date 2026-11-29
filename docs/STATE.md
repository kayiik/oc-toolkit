# State format

This section describes the optional managed `coord.ps1` workflow. Ordinary
relay state is separate: a small `participants.json`, `messages/` send-recovery
records, `creations/` request records, and optional `followups/` under the chosen
durable `-StateHome`/`COORDINATION_HOME`. It contains no required coordinator
route or task database. See [COMMUNICATION.md](COMMUNICATION.md).

Runtime state belongs to the coordinated project and is not part of the reusable package.

```text
.coordination/
  config.json          server reference, coordinator route, policy, pinned lanes
  HANDOVER.md          one authoritative cold-start and succession record
  dispatch/            unique transport receipts and delivery markers
  assignments/         bounded task ownership, dispatch, and lifecycle records
  lifecycle.lock       shared local task-transition / supervisor-cycle lock
  controls/            stable-role owner revisions, pause, handback and closure snapshots
  cleanup/releases/    explicit disposable report path/hash release decisions
  supervision/         finite assignment-scoped wake records, locks, and logs
  receipts/            supervised process receipts and logs
  reports/             unique worker completion/blocker details
  status/              one overwritten line per lane
```

`config.json` schema version 1 contains:

- `server`: URL, username, and password environment-variable name. No credential value.
- `coordinator`: exact session ID, exact directory, and role.
- `policy`: optional agent/model/variant and bounded timeout/stuck thresholds. They default to inherited runtime selection.
- `lanes`: name, role, exact directory, pinned top-level session ID, title, adoption time, and explicit exclusions.

Each `assignments/<task-id>.json` records the lane route, coordinator return route, ownership, outcome, acceptance conditions, detail path, dispatch receipt/state, and lifecycle state. A delivery result other than `accepted` or `accepted-reconciled` is recorded as blocked so supervision cannot wake a lane that may not have received its assignment.

Intent now starts as `prepared` before route validation/transport, includes the
brief hash and planned receipt, and becomes `dispatching` before POST. An
interrupted dispatch keeps that intent for explicit read-only transport
reconciliation. Task IDs cannot be reused. Closure/handoff records freeze prior
status, reason and evidence path/hash. `handoff-ready` is a staged recipient
record, not native execution stop or transferred ownership. See LIFECYCLE.md.

A terminal `report` persists its status, summary, detail path, and notification intent before any remote route validation. A validation failure is `pending-validation` with no receipt and needs an explicit `report-retry`; an uncertain receipt must be reconciled before any deliberate resend. This preserves local closure without sending to an unverified route.

Each `supervision/<task-id>.json` is an explicit finite runner record. It has coordinator/lane cadence, optional awaiting cadence, a required expiry, optional `MaxWakes`, an exact pending wake marker per route, and a runner lock. `armed` does not start a process; `running`, `stopped`, `terminal`, `exhausted`, and `blocked` are distinct durable states. Assignment dispatch creates and starts this record by default; `-NoSupervision` is the explicit opt-out.

Paths and IDs in runtime state are expected and project-specific. Distributable templates and agent prompts must not contain them.

For succession, validate the replacement coordinator's exact session and directory, update the coordinator record, update the handover, then send future work. Do not rewrite lane identities merely because a newer session exists.
