# Coordination practices and earlier design rationale

The governing target is [One toolkit: communication and coordination](ARCHITECTURE.md).
This document retains the rationale and examples for the optional coordination
workflow. Its earlier implementation sequence and acceptance scenarios are
background for that workflow, not requirements to send a message.
[SUPPORT.md](SUPPORT.md) describes adapter capabilities.

## 1. Product definition

A small installable bundle that helps independent agentic sessions **coordinate
work across CLI and cloud tools**.

It provides:

- Skills for planning, delegation, consultation, review, handoff, progress,
  blockers, and completion across sessions.
- A simple way to find participants and exchange messages.
- Adapters that exercise each tool's supported communication and session
  operations.
- Enough shared context to continue a project without starting over.

**Communication is useful by itself. Coordination is an optional participant practice.**

For the coordination use case, a user starts in an ordinary agent session and
asks it to coordinate work. This does not require a control plane.

## 2. The governing separation

```text
                        Operator's goal
                              |
                 Coordination skills + project context
                              |
                 Agent sessions choose how to cooperate
                      /                     \
           Toolkit communication bridge    Direct native communication
             /           |          \       when useful and supported
        Tool adapter  Tool adapter  Tool adapter
             |           |          |
        CLI session   CLI session   Cloud conversation
```

These are separations of responsibility, not separate products or mandatory
processes. An adapter can be a small script. A project record can be a Markdown
file. A local relay call can run and exit.

| Concern | Responsibility | Not its responsibility |
| --- | --- | --- |
| Coordination skills | Help agents organize work, communicate intent, review results, and maintain continuity. | Implement every decision as a runtime rule. |
| Participant discovery | Resolve an optional name to a session address. | Establish authority, own sessions, or elect a coordinator. |
| Communication bridge | Resolve a destination, call its adapter, and return what the transport actually established. | Decide who should lead, approve work, or manufacture a reliable queue. |
| Tool adapter | Translate supported operations to the particular tool's native interfaces. | Promise capabilities that another tool happens to have. |
| Host tool | Own session execution, models, credentials, permissions, and its native inbox/lifecycle. | Conform to a session model invented by the toolkit. |

### Architectural decisions

1. **Any session can coordinate.** Coordinator, worker, reviewer, and consultant
   are situational responsibilities expressed in instructions and context.
2. **Communication does not depend on a coordinator.** Two peers can register
   and message each other before a project or coordinator exists.
3. **The bridge is a valid common route for both same-tool and cross-tool
   messages.** Native same-tool support is not a reason to bypass it. The bridge
   uses supported native mechanisms at its edges; direct native use remains an
   equally valid choice.
4. **Session creation is a runtime choice.** Reuse, create, resume, attach,
   interactive execution, and headless execution depend on the current task and
   the selected tool's actual capabilities.
5. **Agents supply the reasoning.** Skills teach coordination practices. The
   relay does not need an enforced task state machine to carry an assignment,
   question, answer, review, or result.
6. **Cooperative use is the default trust model.** No registry ownership system,
   membership approval, sender-role verification, or add/remove audit trail.

## 3. What normal use looks like

### A. Begin a project from an existing session

1. The operator invokes the coordination skill with a goal and constraints.
2. The current agent establishes the useful working arrangement: who is already
   involved, what needs doing, where context lives, and what counts as finished.
3. It contacts known sessions, searches announced participants, or starts
   additional sessions using the available tool interfaces.
4. Sessions exchange assignments, questions, findings, reviews, and results.
5. The responsible agent integrates those results and updates the project note.
6. Participants finish, remain available, or are stopped/unlisted as appropriate.

The operator's original session may do the coordinating. No new coordinator
session, coordinator registration, or toolkit initialization is required merely
to adopt that responsibility.

### B. Continue existing work

Resume the relevant native session directly, or ask a capable tool to resume it.
Read its project note and contact the relevant participants. If a different
session is taking over, give it the same context and tell the participants where
to direct future replies.

There is no special coordinator-migration protocol in the bridge.

### C. Consult a peer or cloud agent

An agent sends a question to a known or discovered destination, identifying
itself and a reply route. The recipient replies through the bridge or another
supported route. The consulting agent decides what to do with the answer.

If the recipient can create or resume another session, it may be asked to do so.
The relay itself does not pretend it can create a CLI session merely because a
message came from a cloud tool.

## 4. Addressing and discovery

### An address identifies a destination

The adapter needs the native session identifier and whatever additional route
information that tool requires. For example:

```json
{
  "tool": "example-cli",
  "session": "native-session-id",
  "route": { "connection": "local-tool", "directory": "C:/work/app" }
}
```

This is illustrative data, not a new native API. Some tools need no directory;
others need a server, account, conversation, or connection reference. Credentials
stay in the consuming tool's existing store, not in participant records.

### Registration is optional

At startup, a session can be instructed to:

- Announce itself under a useful label.
- Refresh an existing announcement.
- Stay unlisted and use explicitly supplied addresses.

The initial registry is one small local file, not a database or discovery
service. An entry contains only:

| Field | Purpose |
| --- | --- |
| Address | Tool-specific destination, including native session ID. |
| Label, optional | A name humans and agents can use, such as `api-review`. |
| Notes/project, optional | Enough context to choose the relevant participant. |
| Last seen | Time of the latest announcement or observed bridge activity. |

Register, list/find, update, and remove are ordinary list operations. An agent
may remove another entry. Removal means **stop listing this address**, not stop
or delete its native session.

Labels are conveniences, not identities or permissions. If a label matches
several entries, return the candidates; the agent selects a concrete address.
Do not silently choose the newest session. An old last-seen value is a hint,
not proof that a session is dead.

No recurring heartbeat is required. Directly addressed sessions need no registry
entry. Store the registry outside disposable workspaces.

## 5. The bridge

### Minimal behavior

```text
send(destination, message, optional sender/reply information)
    -> resolve the destination, if it is a label
    -> select the destination's adapter
    -> submit using a supported native mechanism
    -> return the transport outcome and any native reference
```

This is an operation contract, **not implemented command syntax**.

The source may be a shell-capable CLI agent, an agent tool call, or an existing
cloud connector. All can use the same destination routing. Tool X does not need
a bespoke X-to-Y integration for every other tool if a bridge entry path and
Y's delivery adapter already exist.

### Message shape

The only essential inputs are **destination and body**. Useful metadata is
small:

```json
{
  "to": "api-review",
  "from": { "label": "release-planning", "address": "sender-address" },
  "body": "Review the API change; reply with findings and evidence.",
  "replyTo": "sender-address",
  "inReplyTo": "earlier-message-reference",
  "context": "project-note-or-work-reference"
}
```

All fields other than `to` and `body` are optional. `sender-address` above stands
for an address of the form in section 4, not a second addressing system.
Sender labels describe who is speaking; they are not cryptographic identity.
If there is no reply route, a recipient can ask for one.

Assignments, questions, answers, and results travel through this same mechanism.
Their meaning is in the message and the coordination practices, not separate
privileged bridge operations.

### Multi-way communication

Every participant can address every reachable destination. Same-tool peers,
cross-tool peers, and a temporary coordinator use the same routing concept.
There is no mandatory coordinator relay hop, fixed lane topology, or peer-edge
allowlist in this target communication core.

Using supported send/receive interfaces on both ends makes an integration
possible, not automatically connected: the adapter still needs a usable route.
Cloud reachability, credentials, and the host's delivery constraints must
actually be satisfied.

### Outcomes and uncertain sends

Return the strongest observation available, not a fictional universal delivery
guarantee:

| Observation | What it establishes |
| --- | --- |
| Submitted/accepted | The native endpoint accepted the request. |
| Delivered | The endpoint provides evidence it reached the destination. |
| Read/answered | A supported read signal or correlated response was observed. |
| Failed before submission | The request was not submitted; a corrected attempt is possible. |
| Unknown | A timeout/failure leaves submission or delivery uncertain. |
| Unsupported/unavailable | The requested operation or usable route does not exist here. |

These are not stages every adapter can observe. A correlated answer is evidence
of an answer, not proof that the requested work is correct or complete.

Use native message references or idempotency keys when available. Keep a small
send record/marker only where needed to reconcile an uncertain operation. Such
records are transport recovery data, not a participation audit or task ledger.
Inspect the native reference, history, or correlated reply before retrying.
If a tool cannot reconcile, say so and leave a possible duplicate to an explicit
decision. Do not silently resend.

The toolkit does not create a shadow inbox, durable delivery broker, or retry
worker. A host's native inbox or queue remains that host's capability.

## 6. Coordination skills

The bundle's tool-neutral skills are the main user experience. Tool-specific
installation wrappers explain how to invoke them and the local adapters.

| Practice | What the agent should do |
| --- | --- |
| Establish/continue work | Understand the objective, relevant context, constraints, participants, and next useful action. |
| Assemble participants | Reuse or start suitable sessions; announce them only when discovery is wanted. |
| Delegate and divide work | Explain the outcome, boundaries, dependencies, reply destination, and completion expectations. Avoid conflicting edits through communication. |
| Consult and synchronize | Send focused questions, exchange updates, and settle dependencies without acknowledgement-only loops. |
| Review and integrate | Inspect returned work/evidence; distinguish another agent's claim from something independently checked. |
| Hand off and resume | Leave a concise project note and contact routes; tell participants who is now handling the work. |
| Finish and clean up | Summarize outcomes and remaining work; stop chosen work/follow-ups and unlist participants when useful. |

These are reusable practices, not a required sequence. A two-peer consultation
needs no project setup ceremony. A longer effort may benefit from explicit tasks,
owners, shared plans, review, and acceptance.

### Project continuity

A longer project normally keeps one shared Markdown note containing:

- Objective, constraints, and current plan.
- Relevant participants and contact addresses.
- Who is handling what, dependencies, and open questions.
- Decisions, useful results/evidence references, and the next action.

Use an existing project file if one already serves this purpose. The note can
live in a durable workspace independent of temporary execution folders. Remote
participants receive the relevant content or a link they can actually access;
a local path is not automatically readable by a cloud agent.

No task database, mandatory ownership lock, coordinator authority record, or
runtime-enforced acceptance transition is required. The existing structured
workflow can remain an optional recipe for work that benefits from it.

### Follow-up is bounded and chosen for the work

An agent can nudge an idle participant mid-work or follow up on an overdue
reply. Agree the useful cadence and a finite count/deadline. Stop when the
question is resolved, work finishes, the operator cancels, or the limit is met.

Use native scheduling/nudge features or an existing optional finite helper when
available. A relay call itself does not start a watcher. If activity is unknown,
do not claim the destination is idle. If a nudge capability is missing, use a
manual reminder or report that limitation; do not invent background execution.

## 7. Tool adapters and session operations

Implement only the operations a particular tool actually supports. Do not
require a large plugin framework or one implementation per tool pair.

| Operation family | Examples of capabilities, independently optional |
| --- | --- |
| Communication | Submit a message, receive an incoming prompt, record quiet context, return a correlated reply, inspect a send. |
| Session handling | Identify/list, create, resume, attach/open interactively, run headless. |
| Runtime control | Inspect activity, nudge an existing session, interrupt/stop, remove a disposable session. |

A tool may receive prompts but lack quiet delivery, or resume a session but lack
active-session injection. Those distinctions matter. "Supports messages" must
not imply "can wake", "supports attach", or "can prove read".

For each implemented operation, record its supported tool version, native
interface, prerequisites, observable outcome, and evidence:

- **Live-tested:** the specified operation was exercised against the real tool.
- **Fixture-tested:** adapter logic was tested without that live integration.
- **Documented, not integrated/tested:** a possible seam, not bundle support.
- **Unsupported or currently unavailable:** explain the missing operation or
  dependency and offer a practical fallback if one exists.

Evidence applies per operation/version, not to an entire brand. A matrix row is
not a promise to implement another adapter.

### Creation and resumption stay with the executing tool

An operator or shell-capable agent can launch another session using that tool's
documented interface. An adapter may make this convenient; it is not compulsory.
Choose interactive/headless and new/resumed execution at runtime. Do not assume
resuming a conversation also sends a message to an already running process.

A cloud participant may request a launch through a reachable, capable local
participant/connector. Without such an executor the bridge reports "unavailable";
it cannot execute on a computer merely by knowing a session ID.

### Fallbacks

When supported, direct native messaging is a valid fallback to a bridge route,
and a bridge route is a valid standard path even when direct native messaging
exists. If neither is available, provide the exact destination and message for
manual relay. Label that action manual; do not claim a native delivery pass.

## 8. Installation, deployment, and boundaries

- Install shared runtime/skills where cleaning a project will not remove them.
  Project-local instructions and context may reference that installation.
- Keep participant discovery and useful send-recovery records outside disposable
  execution folders. A participant can opt out of discovery.
- Ship local command/tool entry points first. Reuse existing connectors for
  remote participation; do not require an always-on service for local messaging.
- Use a persistent listener only where an implemented remote delivery path
  actually needs one. That listener is a transport component, not a coordinator.
- Do not add a broker, global task queue, subscriptions, policy engine, mandatory
  heartbeat, or new harness to satisfy this design.
- Preserve host authentication, permission decisions, credential storage, and
  tool constraints. Cooperative registry design does not mean bypassing them.
- Removing a registry entry, cancelling work, interrupting execution, deleting a
  native session, and uninstalling the bundle are distinct actions.

## 9. Fit with the existing implementation

The current checkout contains valuable components, but it couples an OpenCode
coordinator/lane workflow to communication more tightly than this target needs.

| Existing area | Target treatment |
| --- | --- |
| `bin/coord.ps1` OpenCode session/transport code | Reuse its supported native operations behind a destination adapter; simple messaging must not require coordinator initialization. |
| Coordinator/lane config | Retain as an optional managed-work arrangement; do not make it the general participant registry. |
| `bin/task-actions.ps1` and `bin/lifecycle.ps1` | Keep useful structured workflow features optional. Do not impose them on ordinary messages or all harnesses. |
| `bin/supervise.ps1` | Reuse finite follow-up where appropriate, but remove automatic supervision as a universal prerequisite for delegation. |
| Coordination skills | Separate tool-neutral practices from OpenCode command instructions and mandatory configured-role assumptions. |
| Codex/dot adapters | Preserve working paths and their bounded evidence. Dot becomes an addressable participant, not the universal destination or control plane. |
| Other staged adapters | Retain their actual status; do not activate or expand them just to populate a capability table. |
| Installer and documentation | Keep a small portable bundle, independent runtime paths, honest commands, and operation-specific evidence. |

The protocol is tool-neutral. OpenCode v2 can remain the first concrete adapter;
that implementation fact does not define the product or grant newer cross-tool
qualification. Earlier native proofs remain historical evidence within their
recorded boundaries.

## 10. Small implementation sequence

1. **Separate practices from mandatory topology.** Rewrite core guidance around
   the workflows above. Keep existing executable behavior documented until it is
   actually changed; do not merely relabel it as a generic bridge.
2. **Decouple basic communication.** Add the small participant list and direct
   address route. Reuse the OpenCode adapter for same-tool bridge delivery with
   no configured coordinator, assignment, or supervisor.
3. **Connect already supported participants.** Put existing Codex/dot paths
   behind the same destination concept where their capabilities permit. Missing
   optional integrations must not block a usable local coordination bundle.
4. **Prove coordination, not just transport.** Exercise the acceptance scenarios
   below in an ordinary external workspace with disposable participants.
5. **Package the coherent product.** Installable guidance, small scripts,
   implemented adapters, capability limitations, and one operator walkthrough.
   Update visual documentation to show this target only as it becomes real.

No new framework, adapter expansion campaign, or separate qualification product
is required. Do not re-run historical proof except where a changed path needs it.

## 11. Acceptance scenarios

| Scenario | Required result |
| --- | --- |
| Two peers, no coordinator | Two sessions announce or use explicit addresses, send and reply through the bridge without project/task initialization. |
| Ordinary multi-session project | Start from an existing session, invoke the skill, reuse/create participants, delegate, resolve a question, review a result, and finish the work. Coordination is evident in the outcome, not just accepted messages. |
| Multi-way routing | Three participants can each address the others by destination. Where a second working tool is available, include it; otherwise report the exact untested cross-tool boundary. |
| Native or bridge route | Same-tool communication works through the bridge; direct native communication remains documented where available. |
| Runtime lifecycle choice | Reuse one session and create/resume another in a supported mode. No universal headed/headless policy or new-coordinator requirement. |
| Minimal discovery | Announce, find, refresh, and remove work like ordinary list operations. An unlisted explicit address still works; unlisting does not terminate the session. |
| Uncertain send | A timed-out submission is reconciled where supported, or explicitly reported unknown without an automatic duplicate. |
| Bounded follow-up | An unresolved question or idle work can receive a chosen finite follow-up, which stops at resolution/cancellation/limit. No new registry heartbeat or permanent subscription appears. |
| Durable continuity | Clean up the disposable work folder; installed tools and shared context remain. Another chosen session can continue from the note and contact routes. |
| Honest integration limits | Unsupported launch, wake, reply, or inspection requests do not masquerade as success. Manual fallbacks stay labelled manual. |

For this optional workflow, success is participants organizing useful work.
For communications alone, passing a notice to its destination and reporting
the available receipt is already a complete outcome.
