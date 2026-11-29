---
name: coordinate-lane
description: Participate in coordinated work as an implementer, reviewer, consultant, or peer. Use a supplied reply route; honor a structured task contract only when one is provided.
---

# Participate in coordinated work

The name is retained for compatibility; participation does not require a fixed
lane hierarchy. Understand the requested outcome, boundaries, useful context,
reply destination, and evidence expected. Read project instructions and preserve
existing work before changing anything.

## Ordinary peer work

- Read the installed `docs/COMMUNICATION.md` and `docs/PROTOCOL.md` beside
  `relay.ps1`. Check exact project `.coordination-toolkit/` paths first, then the
  visible User core under `.config/opencode/coordination/runtime/core/`, then the
  portable User runtime under `AppData/Local/opencode-coordination-toolkit/`.
- Use the shared durable `-StateHome`/`COORDINATION_HOME`. Announce yourself if
  discovery is wanted; an explicit address needs no announcement.
- Ask focused questions and resolve dependencies with the relevant participant.
  A coordinator is not a mandatory intermediary.
- Reply through the carried address or
  `relay.ps1 reply -InReplyTo <incoming id>` when using the same bridge state.
  Include a concise result, blocker, or question and useful evidence/context.
- Your local TUI text is not a message to another session. Send the result
  explicitly. Transport acceptance does not mean someone reviewed it.
- If a required route/capability is missing, name it and provide a practical
  fallback. Never guess a newest session or claim that a manual handoff was
  native delivery.

## When a structured assignment is provided

A brief containing a `coord.ps1` task ID and pinned return route has opted into
the managed workflow. Read that installed runtime's `docs/CLI.md` and
`docs/LIFECYCLE.md`. Preserve the task's scope and reporting contract:

1. Read the detailed brief and inspect current work before editing.
2. Ask the responsible session about consequential ambiguity; do not widen work
   or touch another participant's changes.
3. Use its exact `task-ask` and terminal `report` route for `done`, `blocked`, or
   `clarification`, with a unique absolute evidence path.
4. Stop active work after terminal reporting; a result still needs review.
5. Do not start a second guard. Its existing finite 30-minute assignment guard
   belongs to that selected workflow; no independent timer is implied.

## Existing native Codex/dot messages

Ordinary Codex queue destinations can use `relay.ps1`; acceptance is not
consumption, and `-Wake` is only an explicit resume request. Quiet context and
standalone native queue inspection are unavailable.

Keep using the actual enabled native binding. A dot notice, when requested, uses
`shared-message_send_message_to_dot`; retain `messageId`, then inspect own
`shared-message_get_message_status` and `shared-message_read_reply`.
`coord.ps1 report` and an ordinary relay message do not automatically send to dot.

Native source eligibility is determined by the configured profile. Access to
one message alone grants no session-history/control authority.
A separately authorized exact-message reply is distinct. Management remains pinned to its
existing routes. Profile/subscription setup needs its own requested scope and
authorization. Never borrow another identity or claim external platform approval
reply-to attribution from a local fixture.

## Follow-up and completion

Use a chosen native reminder or optional finite `followup.ps1` only when needed;
registration and ordinary messages create no watcher. Stop on a correlated
reply, cancellation, expiry, or count limit, and explicitly cancel any remaining
reminder when the work finishes. A nudge grants no new permissions or authority
for additional paid work.

Return a useful result, keep relevant project context current, and preserve
unrelated sessions, credentials, host permissions, models, and files. Creation,
resumption, interactive/headless execution, and retirement are runtime choices
within the operator's instructions, not privileges conferred by this skill.
