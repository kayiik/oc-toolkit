# Coordination practices

**Communication moves messages. Coordination lives with the participants.**
The channel carries a message and reports whatever receipt the route provides.
The sender and receiver each use lightweight skills, instructions, or tools to
decide how to act in context. A notice may need no action; an assignment may
call for work and a report. Those expectations belong to the participants,
not the channel. Any participant can coordinate when the situation calls for it.

## Organize the work

1. Understand the objective, constraints, existing work, useful participants,
   and what a satisfactory result looks like.
2. Reuse a suitable shared project note. For longer work record goals, plan,
   contacts, work in progress, decisions, blockers, evidence, and next action.
   Keep it outside disposable folders when continuity matters.
3. Reuse, resume, or start sessions according to each host's actual interfaces.
   Interactive/headless is a runtime choice. Announce only participants that
   should be discoverable; direct addresses work without registration.
4. Delegate clear outcomes with context, practical boundaries, and a reply
   destination. Consult peers directly where useful; no fixed intermediary.
5. Resolve dependencies, inspect returned work/evidence, and integrate results.
   Another agent's claim is not something you independently verified.
6. Report the reviewed outcome and remaining work. Stop chosen reminders,
   update context, and unlist/retire participants as appropriate.

These are practices, not an enforced task state machine. A quick consultation
does not require project initialization or a task ledger.

## Communicate clearly

Use [the communication reference](COMMUNICATION.md). A message needs destination
and body; sender, reply address, context, and correlation make cooperation
easier. Same-tool messages can use the bridge or a verified direct native path.
The toolkit routes by destination, using the selected adapter.

`accepted` means native admission, not read/answered/completed. Keep message IDs
and receipts. Reconcile uncertain sends before any intentional retry; absence
from a bounded history window is not proof of nondelivery. Do not silently
submit a fresh key. Do not turn acknowledgments into acknowledgment loops.

Labels are conveniences, not authority. A stale last-seen value is not proof of
death. Removing an announcement does not stop a process or delete a session.
Host authentication and permissions still apply; the registry adds no ownership
or membership approval system.

## Follow up deliberately

Use an existing native finite reminder or the optional `followup.ps1` helper
when a reply is overdue or idle work needs a nudge. Specify an interval and a
finite count/deadline. The helper stops on correlated reply, cancellation,
expiry, or budget; explicitly cancel it when work finishes through another
route. Busy, pending-tool, and unobservable activity do not authorize a nudge.
Unknown sends are reconciled, not replaced. `arm` starts no process; `run` is an
explicit choice. Ordinary discovery and messages create no watcher.

## Optional structured OpenCode workflow

The existing `coord.ps1` commands remain for work that benefits from a configured
coordinator/lane arrangement, durable assignments, tracked questions, control
revisions, evidence retention, and explicit result acceptance.

That workflow still requires `.coordination/config.json`. Its accepted `assign`
starts one four-hour guard with 30-minute coordinator/lane cadence unless
`-NoSupervision` is chosen. A supplied structured brief must use its exact
task/report contract. Terminal reporting stops its guard; acceptance is separate.
Do not duplicate its runner with an unrelated reminder.

See [CLI.md](CLI.md), [LIFECYCLE.md](LIFECYCLE.md), and
[RELEASE-WALKTHROUGH.md](RELEASE-WALKTHROUGH.md) for that opt-in workflow.
These requirements do not apply to ordinary relay messages or all harnesses.

## Preserve the host and evidence

Preserve unrelated work, branches, sessions, credentials, model settings, and
host permission decisions. Coordination is not authority for publication,
deployment, destructive cleanup, access expansion, or a paid campaign.
Keep credential values in their existing stores and refer to names/locations
only. Label fixture, bounded-live, and unsupported behavior honestly.
