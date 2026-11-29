---
name: session-communication
description: Announce, find, message, or reply to another agentic session without configuring a coordinator. Use the lightweight relay and the selected tool's verified native capabilities.
---

# Session communication

Find the installed `relay.ps1` and read its adjacent
`docs/COMMUNICATION.md`. Prefer a durable User runtime for work spanning
disposable folders; project-local installation remains supported. Other
tooling can read these same instructions from the installed runtime's `skills/`.

Use a shared `-StateHome` or `COORDINATION_HOME`. No coordinator, task record,
enforced lane role, peer-edge policy, or background watcher is required.

- `announce` optionally adds/refreshes a concrete address and label.
- `list`/`find` inspect the small participant list; `resolve` returns an address.
- `forget` removes a discovery row, not the native session.
- `send` targets a label/id, address file/JSON, or native session plus server.
  OpenCode v2 and documented Codex queue submission are implemented; their
  capabilities differ. Codex `-Wake` only requests `--resume`, not guaranteed
  wake/consumption. It has no quiet delivery or standalone native queue read.
- `reply` uses a received message's saved return address when state is shared.
- `reconcile` inspects an uncertain send without resubmitting it.
- `read`/`inbox`/`status` observe the implemented native adapter without waking.
- `capabilities` states which operations are standalone, require existing native
  context, or are unavailable. It does not grant access or activate a profile.

Include a sender label/return address when a reply is useful. Sender labels are
cooperative descriptions, not authentication. Use the same stable message ID
after uncertainty; accepted is not delivered, answered, or completed.

For `native-context-required`, no send occurred. Use the existing enabled
native tool with its real caller context and original profile constraints.
Otherwise use a documented native or manual fallback; report missing capability
honestly. Same-tool traffic may use either native messaging or the toolkit
bridge. The agents decide how to coordinate the work carried by those messages.
