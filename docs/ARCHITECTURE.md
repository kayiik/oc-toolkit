# One toolkit: communication and coordination

The [Windows Rust implementation inventory](RUST-WINDOWS.md) supersedes
the first-checkpoint implementation status below. The target remains one
Rust runtime with thin native host bindings.

**Target design.** Communication moves messages. Coordination lives with the
participants. You can use the first without the second. Installing the second
teaches a participant how to use the first when working with others.

An application posts “the build is available” to two agents. One ignores it;
one sends “thanks.” That is a complete use of the toolkit. Tomorrow an agent
may use the same addresses to request a review. Only the participants need to
understand what a review entails. The channel does not change.

## What runs where

```text
 Participant A                                      Participant B
 CLI agent, service, person, …                       CLI agent, service, person, …
 [optional local coordination skills]               [optional local coordination skills]
            | chooses to send                                 ^ receives via its host
            v                                                 |
    CLI / native tool ──► messaging ──► destination adapter ──► inbox / session / endpoint
                              |
                       result back to A
                       (native receipt if available)

 If B chooses to reply: B becomes the sender; A must have a usable return route.
```

“Messaging” is a library in the caller's process or a short-lived executable,
not a server in the middle. A host-bound connector can expose the same operation
where a shell cannot. A recipient with an existing input API need not install
anything simply to receive. Two machines need neither a shared state directory
nor a toolkit-managed tunnel; they need a reachable, authorized route.

| Piece | Job | Where |
| --- | --- | --- |
| Messaging core | Resolve an address, hand a message to its adapter, return a result per destination. | Portable Rust library and one `oc-toolkit` command. CLI, skills and native bindings use the same operation contract; native identity stays in the host. |
| Adapter or host binding | Translate to the real send/read/status operation; use the host's credentials and report what it actually observed. | Beside the caller, or inside the participating host when native caller identity is required. |
| Coordination bundle | Short sender/receiver instructions plus optional tools for a particular way of working. | Installed into each **selected** agent host. One, both, or neither end can use it. |

The same participant can initiate, receive, review or hand off work. These are
roles in a situation, not install profiles. The host still owns its sessions,
permissions, models and execution. Sending text is not authority to start,
interrupt or supervise a session.

## The communications contract

The only required user inputs are **where** and **what text**. The toolkit
assigns an ID. A return name/address and a link to an earlier ID are optional.
No one needs to compose or parse a magic prefix; a text-only adapter can render
metadata into native text. `reply` is shorthand for another `send`, with the
return destination and earlier ID filled in when available. Without a known
return path, the caller can supply one explicitly or leave the message one-way.

```text
oc-toolkit send bob carol "The build is available."     # one result per destination
oc-toolkit inbox bob                                    # only if this route supports reading
oc-toolkit reply bob MESSAGE_ID "I'll check it."         # an ordinary new message
```

These are **target ergonomics**. The incremental Rust candidate accepts one
destination per `send`, using `--state DIR --to NAME`; receiver-local `reply`
uses `--receipt FILE`. See the [shared-route candidate](RUST-ROUTING.md).
Contacts are local, trusted mappings to endpoints, not proof of identity. A
host-bound sender gets its identity from the host, not from a `from` argument.

**An ACK is delivery evidence, not a compulsory agent turn.** Return the
strongest evidence available with the destination, message ID and native
reference, if any:

| What happened | What A can conclude |
| --- | --- |
| OpenCode's prompt API accepted the input and returned a message ID | The addressed session's service admitted it. No model-generated “received” is needed. |
| A native callback or inbox observation identifies the same input | Delivery was observed at that boundary. Report which boundary; do not claim that a human read it. |
| A webhook returned HTTP success | The endpoint accepted the request. Nothing more is known about downstream delivery. |
| The route has no receipt, or the outcome of a submission is uncertain | Receipt unconfirmed. Keep the ID; reconcile if supported, without silently resending. |
| The contact is invalid or the operation is unsupported before submission | No submission occurred for that contact. Other recipients have independent results. |

“Work finished” is ordinary text from B. Tracking it as a completion report
belongs to a coordination practice. A receipt, reply, and acceptance of work
are three different observations. Each route advertises capabilities
independently: accepting input does not imply inbox access, callback support,
ability to wake the recipient, or a return route.

## What the coordination bundle contains

Keep one set of portable instructions, with only a short invocation note
specific to each host:

| Asset | When a participant uses it |
| --- | --- |
| `session-communication` | A thin usage card for addresses, sends, optional replies and native receipts. Can be installed *without* coordination. |
| `coordinate-work` | When initiating work: state the outcome and boundaries; name a return route if a response matters; decide what evidence to review. |
| `coordinate-lane` | When participating: interpret the actual request, act within its scope, and report a result or blocker when useful or requested. The existing name is retained for compatibility; no lane registration is implied. |
| Optional managed tools | A team that wants durable assignments, handoffs, acceptance or bounded follow-up can explicitly select those tools. They call messaging for delivery; they do not define its protocol. |

For “FYI,” B may do nothing. For “please review this change,” B's skill may
guide it to inspect the change and send findings; A's skill may guide it to
evaluate them. On a service with no skills facility, its existing behavior
stands. There is no requirement to train every endpoint.

## Installation: one binary, selected integrations

1. **Get the binary for the machine.** Target distribution is one executable
   per OS/architecture, with the skills and host install mappings embedded in
   the same release. Put it on `PATH` or use its absolute path. No host config
   change is needed to use it as a plain CLI. Configure only the contacts
   you intend to use; credentials remain in the host store or an environment
   reference.
2. **Choose a CLI, bundle and scope.** `communication` places the usage card;
   `coordination` includes that card plus the two coordination skills.
   Project scope writes to the selected repository; user scope makes the
   skills available across that user's projects. Installing into a host does
   not register any of its sessions as reachable contacts.
3. **Preview, apply, verify.** The plan lists exact paths and any already
   discoverable copies. A manifest records the files this install owns.
   Apply is repeatable; upgrades replace unchanged owned files; conflicts
   and user edits are reported. Removal preserves edits, contacts, native
   credentials and unrelated host settings. Report how that host discovers
   or reloads skills; do not restart an existing agent to prove it.
4. **Enable a native binding only if the route requires it.** This is separate
   from copying skills. Use the installed host's supported plugin, hook or
   connector mechanism and its existing permissions. A hosted chat receives
   no workstation skill files.

Example **installer design**, not shipped syntax:

```text
oc-toolkit host install opencode --bundle coordination --scope project --preview
oc-toolkit host install opencode --bundle coordination --scope project --apply
oc-toolkit host install codex --bundle communication --scope user --preview
oc-toolkit host status opencode --scope project
oc-toolkit host uninstall opencode --bundle coordination --scope project --preview
```

`host status` should answer two different questions: **“Which skills are in
place?”** and **“Which communication operations are configured here?”** For
example: `coordination skills: present; outbound CLI: available; inbound
session route: not configured`. A file on disk does not prove a running agent
loaded it. A configured contact does not prove its current reachability.

For example, a project-scoped OpenCode coordination install would own
`.opencode/skills/session-communication/SKILL.md`,
`.opencode/skills/coordinate-work/SKILL.md`, and
`.opencode/skills/coordinate-lane/SKILL.md`. On a colleague's machine a
Codex communication-only install would place just
`.agents/skills/session-communication/SKILL.md` in the chosen project.
Each host invokes its local binary or an enabled native tool; no machine
needs the other's skill files. Track ownership per host, scope and bundle
so removing one selection cannot remove a shared card another still uses.
Where no skill loader exists, the same short guidance can be supplied as
ordinary instructions; there is nothing to auto-install in that host.

### Where each host gets its files

Each skills root below contains `<skill-name>/SKILL.md`. These are proposed
installer targets using documented host conventions, not assertions that all
installers or live message paths already exist. If multiple CLIs discover the
same directory, preview shows that overlap. Reuse an identical copy or report
a conflict; do not create duplicate skills merely to record another host.

| Host | Project / user skills root | Messaging and current boundary |
| --- | --- | --- |
| [OpenCode](https://opencode.ai/docs/skills/) | `.opencode/skills/` / `~/.config/opencode/skills/` | Existing bundle supports project/user install. Native session API needs its configured server and exact session. Special source-bound routes still need their host tool. |
| [Codex CLI](https://developers.openai.com/codex/skills/) | `.agents/skills/` / `~/.agents/skills/` | Target installer copies skills here. Configured native thread queue and profile-bound peer paths exist, with different read/return capabilities. Skills do not enable a hook. |
| [Claude Code](https://code.claude.com/docs/en/skills) | `.claude/skills/` / `~/.claude/skills/` | Target: skills and, if permitted, outbound use of the executable. No toolkit adapter for injection into an arbitrary Claude session is claimed. |
| [GitHub Copilot CLI](https://docs.github.com/en/copilot/how-tos/copilot-cli/customize-copilot/add-skills) | `.github/skills/` / `~/.copilot/skills/` | Target: skills and permitted CLI use. The existing source extension is staged/fixture-tested, not a qualified live inbox. |
| OpenBot | No general CLI skill path assumed. | Address an exact authorized service/agent/thread. A recipient can reply if it has an enabled return mechanism; sending to it does not install one. |
| ChatGPT/dot | No local CLI skill installation. | Use the enabled, source-bound connector. Its send, delivery status and correlated reply operations remain scoped to that route; a generic webhook is not a replacement. |

For a new host, first decide whether it can **load guidance**, **invoke a send**
and **be addressed**. Implement only the supported pieces. A CLI that can load
skills but cannot receive native input is still useful. An API endpoint that
can receive but cannot run skills is equally valid.

## Migration of this repository

**Today:** Rust is the implementation language for the toolkit runtime. See
[docs/RUST-WINDOWS.md](RUST-WINDOWS.md) for the standalone Rust binary, shared
directory/router, packaged MCP server, skill/runtime setup, and optional
coordination commands. Earlier PowerShell scripts and host bindings remain as
compatibility fixtures. The earlier Go `ocmsg` prototype was retired in favor
of the Rust runtime and is excluded from this release.

**Next, in order:**

1. **Review the first unified path before advertising a new installer.** An existing
   coordination send and a plain CLI send now call the same Rust messaging
   operation for OpenCode in the opt-in candidate. Keep the legacy command as a compatibility entry point.
   Preserve existing receipt IDs, old reply addresses, correlation, quiet vs.
   active delivery, and uncertainty handling; do not map these away to fit
   the prototype. Unknown routes stay on their existing implementation until
   they have parity. Never try both implementations for one uncertain send.
2. **Make skills use the toolkit contract, not PowerShell snippets.** Bind
   source-only tools inside their real host context and normalize their
   results at the edge. Keep already-working dot/Codex bindings and specialized
   managed tools intact while the shared messaging operations migrate.
3. **Ship the portable installer incrementally.** First OpenCode project/user,
   then Codex and OpenBot skill placement, then other documented hosts as
   fixtures pass. Expose one `oc-toolkit` command/release. Retire a legacy
   transport only after its callers and receipt recovery have migrated.
   Installing skills alone must never imply adapter parity.

**Small acceptance gate:** a plain notice works with no coordination files;
fan-out returns separate results, including a partial failure; native
acceptance needs no second message; an optional reply reaches the right
return route. A coordination skill must send through the same operation.
In disposable project/user homes, prove install, repeat install, upgrade
and uninstall preserve user edits, and show separately whether the host
can discover the skill. Reuse existing native evidence; reserve new live
checks for materially changed native paths. No installer, daemon or managed
workflow is a prerequisite for the first notice.
