---
name: coordinate-work
description: Coordinate work across agentic sessions: plan, discover or start participants, delegate, consult, review results, hand off, and finish. A coordinator is a responsibility, not required bridge configuration.
---

# Coordinate work

Help the operator achieve an outcome across sessions, not merely exchange
messages. Any current session can coordinate, consult, implement, or review.
Do not require a dedicated coordinator, fixed lanes, task database, or supervisor
before useful work can begin.

## Start from the actual work

Read the project's instructions and preserve its existing work. Establish the
objective, constraints, relevant context, participants, and satisfactory result.
Ask only consequential questions; own routine implementation choices.

Use existing sessions when useful. Create, resume, attach interactively, or run
headlessly according to the selected tool's real capabilities and the current
task. Do not impose one execution mode or silently choose the newest session.
Session launch is a host operation, not something a cloud message magically
executes on a computer.

## Locate the installed bundle

Read `docs/COMMUNICATION.md` and `docs/PROTOCOL.md` beside the installed
`relay.ps1`. Use the exact project path
`<project>/.coordination-toolkit/relay.ps1` if present; otherwise check the
native-visible User core at
`<user-home>/.config/opencode/coordination/runtime/core/`, then the portable
User runtime `<user-home>/AppData/Local/opencode-coordination-toolkit/`.
Read or test exact paths; a hidden-directory Glob miss is not proof of absence.
Other agents can read the installed runtime's `skills/` and docs directly.
Do not substitute the toolkit checkout for an installed command reference.

Use a durable shared `-StateHome` or `COORDINATION_HOME`, independent of temporary
work folders. `relay.ps1` needs no `init` or coordinator configuration.

## Assemble and coordinate

- Announce a session only if discovery is wanted. Otherwise use an explicit
  address. List/find participants by useful labels, notes, or project context.
- Send an outcome, boundaries, necessary context, and a usable reply address.
  `-From` can name an announced participant; its concrete return address is then
  included automatically.
- Resolve overlapping edits and dependencies through communication. Participants
  may consult each other directly; no coordinator hop or peer-edge policy is
  required by the general relay.
- Use `relay.ps1 reply -InReplyTo <incoming message id>` when the sessions share
  the bridge state; otherwise use the carried explicit reply address.
- Inspect returned work and evidence. Distinguish participant claims from checks
  you performed. Review and integrate the result, not just its completion text.
- Leave a concise shared project note for longer efforts: goal, plan, contacts,
  who is doing what, decisions, open questions, evidence, and next action.
  Reuse an existing suitable note. Cloud participants need actual content or a
  reachable link, not merely a local file path.

## Communication and finite follow-up

Same-tool messages may use the bridge even when direct native messaging is
available. Both are valid paths. Use implemented adapters; do not invent
capabilities by analogy with another CLI.

Accepted means native admission, not delivered/read/answered/completed. Retain
the message ID/receipt and reconcile uncertain sends before deciding to retry.
Use the same stable ID after an uncertain outcome; never silently create a
replacement. Context delivery uses `resume:false`; active input can start work.

Choose follow-up only when useful. A native finite reminder is fine.
`followup.ps1 arm` records an optional bounded reminder and starts no process;
`once` checks once, and `run` explicitly runs finite checks. Set expiry/count,
stop on a correlated reply or cancellation, and explicitly stop reminders when
the work is done. An idle session is not finished; unknown activity is not idle.
Keep toolkit follow-up finite and avoid acknowledgement-only loops. Ongoing
monitoring, when requested, is separately configured runtime automation.

## Optional managed OpenCode workflow

For work that explicitly benefits from durable assignments, control revisions,
and recorded acceptance, the existing `coord.ps1` remains available. Read its
installed `docs/CLI.md` and `docs/LIFECYCLE.md`; do not guess its flags.
It requires configured coordinator/lane routes. `assign` still starts its
finite four-hour, 30-minute guard unless `-NoSupervision` is chosen. That is a
property of this optional workflow, not a prerequisite for ordinary delegation.
When a brief supplies its task ID and exact report route, honor that contract
and use `report`/`task-ask`/`task-answer`/`task-accept` as appropriate.

## Preserve existing native Codex/dot bindings

For ordinary Codex destinations the relay invokes the documented native queue.
It does not require OpenCode source enrollment or claim native source identity.
No quiet delivery or queue-read guarantee is provided. `-Wake` explicitly
requests native `--resume`; acceptance does not prove resume or consumption.
Keep uncertain receipts and inspect the native thread before a new send.

The existing profile-bound peer path remains an alternative with its own
IDs and restrictions: `peer-message_send_message` with correlated own-status.
Dot still reports `native-context-required`, which is not a send.
Use its actual enabled source tool and reviewed recipient:
`shared-message_send_message_to_dot`,
`shared-message_get_message_status`, and `shared-message_read_reply`.
Keep the returned native IDs and inspect only the source's own correlated reply.

Native source eligibility is determined by the configured profile, including
authorized sessions beyond management pins. Access to a message alone grants no session history,
management, or wake access; a separately authorized exact-message reply is a
distinct operation. The pinned management/session-control routes do not expand
with a registry announcement. External platform approval reply-to attribution
belongs to the platform, not a local fixture.

Missing tools/profiles/routes are runtime setup needs. Explain the missing
configuration separately from an unsupported operation. When setup is requested,
use its documented preview/configuration path within the operator's authority.
Never borrow identities, evade a host-denied action through another route, or
relabel a manual relay as authenticated native delivery.

## Finish without collateral changes

Summarize reviewed outcomes and remaining work. Stop selected reminders and
unlist participants when useful. Unlisting is not interruption or deletion.
Native stopping/deletion is deliberate and scoped. Preserve unrelated sessions,
files, credentials, host permissions, and model settings; do not infer authority
to publish, push, deploy, or expand access from a coordination request.
