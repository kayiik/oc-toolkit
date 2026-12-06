# Service connectors and qualification

Reuse the existing relay, configured native destinations, receipt keys, and MCP
server. No connector requires a new coordinator, gateway, account, or watcher.
This page distinguishes implemented contracts from live product qualification.

## OpenBot Local scripts adapter

The optional adapter targets the **OpenBot service**, not its underlying model
provider or coding CLI. It implements the official
[v0.81.3 Local scripts API](https://github.com/nightly-labs/openbot/blob/v0.81.3/docs/automation.md).
The owner must already have enabled Local scripts for the intended test agent.
The toolkit never enables it, creates an agent, answers approvals, or changes a
provider, model, account, permission, or conversation.

An address uses an exact native agent ID:

```json
{
  "tool": "openbot",
  "session": "agent-fixture",
  "route": {
    "kind": "agent",
    "transport": "local-scripts",
    "automationDir": "C:\\configured-test-profile\\automation"
  }
}
```

Replace the synthetic values in private configuration. `automationDir` must be
an explicit absolute path to the existing native store. There is no automatic
fallback to the user's live profile. The adapter reads the rotating `url` and
`token` files at request time, keeps the token in memory/request headers only,
requires literal `http://127.0.0.1:<port>`, disables proxies and redirects, and
limits each response to 1 MiB. There is no general URL or credential tool
argument. Store access grants no authority to message additional agents.

Use the ordinary optional participant registry and receipt operations:

```powershell
& $relay announce -StateHome $state -AddressFile $testAddress -Label service-agent
& $relay send -StateHome $state -To service-agent -MessageId service-question-1 `
  -CorrelationId bounded-review -Text 'Perform the authorized test.'
& $relay delivery -StateHome $state -MessageId service-question-1
```

`send` verifies the exact ID against the service's enabled-agent list; it does
not resolve display names. It carries the existing relay envelope and saved
reply address. Its persisted native retry key hashes the relay ID and payload,
so unrelated senders reusing a local message ID do not collide with OpenBot's
per-agent native deduplication. Native key retention is not an excuse to discard
the toolkit's durable receipt.

Three different observations must not be conflated:

1. `accepted`: the service returned native message/delivery IDs for that agent.
2. `delivery`: a GET using that saved address and delivery ID reports the native
   `queued`, `starting`, `running`, `completed`, `failed`, `interrupted`, or
   `cancelled` state, and possibly its turn's last answer.
3. A correlated native relay reply: a separately authorized agent tool must
   actually send one through the saved return route. A delivery answer is not
   automatically imported as such a reply or as general chat history.

Timeout, redirect, oversized response, or mismatched admission metadata leaves
an unknown receipt. The toolkit never repeats that POST, including on a later
invocation with the same key. Inspect the original receipt/native destination
before any deliberate new work. `-Delivery context`, general `receive`, and
channel/thread destinations are explicitly unsupported for this adapter.

### Exact native HTTP threads (bounded recovered two-turn exchange verified)

`bin/openbot-team.ps1` adds an explicit `team-http` thread destination to the
existing relay. It does not turn Local scripts into a thread API or infer an
HTTP endpoint from an OpenBot account/host.

```json
{
  "tool": "openbot",
  "session": "exact-native-task-id",
  "route": {
    "kind": "thread",
    "transport": "team-http",
    "server": "https://operator-configured-native-service.example",
    "serverId": "exact-native-server-id",
    "agentId": "exact-native-agent-id",
    "threadId": "exact-provider-thread-id",
    "sessionFile": "C:/private/native-client/session.json"
  }
}
```

The reference is the operator's existing encrypted native-service session record:
`endpoint`, `server_id`, `expires_at`, `token_dpapi`. Its origin/server/expiry
must match before unlocking it as the same OS user. Values are never added to
the address; this file format is an explicit store reference, not a claim of
an upstream portable CLI credential format. Remote origins require HTTPS; literal loopback HTTP is available
for local tests. Redirects, URL credentials, extra route fields, response-body
errors and unbounded reads are refused.

The adapter reuses the native 0.81.3 `/v1/identity` and
`/v1/agent-tasks/{list,read,send}` service interfaces. It checks the live server
identity and exact agent/task/provider-thread mapping; a task ID must not be
guessed from a provider thread ID. `send` and saved-route `reply` preserve the
existing envelope, payload-scoped native key and unknown/no-resend behavior.
`read` returns `{thread, conversation}`; `receive` imports only actual user
envelopes from that selected native thread, not assistant text or tool output.
Quiet context, a general native inbox and channel fallback remain unsupported.
Native task status alone never grants wake/approval authority.

Evidence includes synthetic HTTP/store coverage and a bounded real-agent
OpenBot 0.81.3 ↔ OpenCode two-turn exchange on Windows: the OpenBot model invoked a
restricted toolkit tool, OpenCode read the question and generated a saved-route
reply to the same native OpenBot thread, and OpenBot quoted the actual return.
The contextual follow-up omitted the original detail and was admitted to the
same OpenCode session. The original `free` model alias hit an upstream primary
HTTP 429 followed by fallback HTTP 404, leaving that follow-up queued.

A separately authorized recovery first confirmed the original native inbox ID
had not been consumed. It temporarily selected an already-configured, verified
tool-capable model route only in the isolated test configuration, then steered
that **same admitted inbox item**, without resending the peer question. The same
OpenCode session generated the correct contextual answer, submitted an actual
toolkit reply, and the original OpenBot thread received and read it back.
The test configuration was restored and its process stopped. **This qualifies
the bounded recovered two-turn exchange, not uninterrupted success of the
original model alias.** No shared gateway configuration, provider, credential
store, installation or deployment was changed.

The temporary test entry was created disabled and its exact-agent
`access.agents` restriction verified before enablement, then removed with its
access record after the bounded test. Existing entries/policies and shared
profiles were preserved. The private test endpoint negotiated the actually
observed native Codex client revision `2025-06-18` as well as host discovery
`2025-11-25`; this did not add a production bridge dialect or install a gateway.
No MCP entry was recreated for the already-admitted follow-up recovery.
The toolkit does not create/enable such an entry, create agents/threads,
change access or refresh native sign-in automatically.

### WebRTC and channel boundary

Current [Team API](https://github.com/nightly-labs/openbot/blob/v0.81.3/docs/architecture/team-api.md)
uses negotiated WebRTC `rpc`, `events`, and `files` channels for native remote
peers. The explicit HTTP adapter above requires a separately configured,
actually available native service; it does not reconstruct the remote peer's
HTTP/WebSocket bootstrap from `/v1/...` route names.

Reusable source exists in the upstream **private workspace** package
[`@openbot/team-client`](https://github.com/nightly-labs/openbot/tree/v0.81.3/packages/team-client):

- `remote-peer.ts`: `createRemoteTeamPeer` requires browser `RTCPeerConnection`,
  authenticated host/account bootstrap and host-bound native session state.
- `team-api-requests.ts`: `teamChannelsApi(request)` already supplies
  `listChannels`, `readChannel`, and `channelCommand`. A send has an
  `operationId`, exact `channelId`, nullable `recipientAgentId`, and optional
  native reply linkage.
- The same file has task/thread read/send helpers with exact `agentId` and
  `taskId`, stable `clientMessageId`, and optional native `replyToMessageId`.
  A task ID must not be guessed from a provider thread ID.
- Workflow contracts support `chat-channel` output and exact `channelId`, but
  invoking and reading those workflows still needs the native Team connection.
  Signal webhook acceptance alone is only an event-trigger receipt.

This source is not a separately published, qualified headless SDK. For WebRTC
and channel operations the missing runtime dependency remains an authenticated, exact-host
`TeamApiRequest`/native peer session (or an officially supported workflow with
correlated destination and reply readback). Reuse that client when available;
do not build another protocol, silently substitute agent chat, or borrow the
user's active account session. No native channel delivery is claimed, and the
bounded HTTP-thread result above does not qualify the WebRTC peer transport.

## Muse and Gemini Apps: tool calling, not private-chat access

Here **Muse** means the remote personal-agent service, and **Gemini** means
Gemini Apps. Neither a coding CLI nor an inference API qualifies these paths.

The existing `mcp/server.ps1` is the tool-calling candidate. Explicitly requested
`2025-11-25` negotiates its standard tool-only dialect; the existing/default
`2026-07-28` custom-event dialect is retained for current integrations. No other
older protocol is advertised as implemented. See [MCP.md](MCP.md).

The common management surface is:

| Tool | Effect and result |
| --- | --- |
| `sessions_list` | Read only the configured exact session/directory pins. |
| `session_read` | Read bounded native messages at one of those pins. |
| `session_send` | Write one bounded active/quiet native input using a required stable key; admission is not completion. |
| `session_reconcile` | Inspect the original native marker and update its local receipt; never resend. |

Configured limits, input schemas, explicit read/write annotations, and
errors/receipts are reused. Protocol negotiation adds no source enrollment,
global discovery, private-chat ID, callback permission, or dot-only reply
authority. A connector should begin read-only where the existing host's
authorization supports it; hiding a tool or setting an annotation is not an
authorization boundary. State-changing calls require the user's scoped consent.

- [Muse connector guidance](https://platform.muse.ai/docs) requires documented
  inputs/results, read/write and sensitive operations, permissions, side
  effects, status/errors, limits, and an authorized test/review flow.
- [Gemini Apps MCP standards](https://developers.google.com/connected-apps/mcp/server-optimization)
  currently cap protocol support at `2025-11-25` and require Streamable HTTP
  rather than the retired SSE transport. Public HTTPS ingress, authorization,
  resource/audience scope and actual client execution need separate validation.
- [Poppy](https://personalagentprotocol.org/docs/1.0/spec) is a separate optional
  workflow, not a prerequisite or evidence that native private chats are writable.

The local stdio/loopback HTTP fixtures do **not** prove that the existing public
front door can be reused by either product. Equally, lack of qualification does
not prove incompatibility. Do not reuse an OpenAI webhook URL as MCP ingress,
invent a public endpoint, deploy another gateway, or publish a connector
without corresponding authorization.

## Evidence and installation gates

| Gate | Current boundary |
| --- | --- |
| Separate relay state and configured identities | Synthetic two-runtime collision/return fixtures; disposable native OpenCode/Codex continuity. Actual peer-machine qualification is separate. |
| OpenBot exact-agent service contract | Synthetic admission, saved delivery readback, no-retry and credential-boundary tests; not a live service account/model test. |
| OpenBot explicit native HTTP thread contract | Synthetic thread/security checks plus a bounded real-agent contextual two-turn exchange and original-thread readbacks. Follow-up recovered from its original native inbox ID using an existing configured model route after upstream 429/404; no peer resend, gateway change or uninterrupted original-route claim. |
| MCP `2025-11-25` | Neutral stdio and loopback HTTP lifecycle, interleaved-session, pin/tool-call and header fixtures; not a real Muse/Gemini client. |
| Muse/Gemini tool calling | Account/connector approval, existing ingress/auth and actual invocation unverified. |
| OpenBot WebRTC/channels; Muse/Gemini private-chat delivery | Not qualified or advertised as an implemented standalone destination. |

For later installation review:

1. Review the exact local commits. Run the mock suite and disposable Project and
   fake-User install/update/uninstall tests; preserve modified/unmanaged files.
2. Verify protected live configuration hashes before/after. Do not install over
   a real User/Project runtime until that exact target/revision is authorized.
3. If authorized, run `tests/native-relay.mjs` against **fresh isolated** native
   services only, saving returned IDs privately and stopping only those children.
4. Qualify each actual peer machine with its configured identity and transport.
   Preserve OpenCode's loopback-only API rule; a machine address is not permission
   to weaken it. Check collision-free admission, saved-route return and stop.
5. For OpenBot, use an owner-selected test profile and already enabled exact
   agent. Separately authorize any model execution/cost. Record admission,
   delivery status, and a real native reply as distinct evidence.
6. For Muse/Gemini, first verify the **existing** ingress, supported protocol,
   authentication and least-privilege scoping. Then use an authorized test
   connector/client to list/call a pinned read-only tool, followed by a separately
   approved bounded write and correlated result. Login/2FA/review are human steps.
7. Keep native conversation IDs, credentials, transcripts and endpoint bindings
   in private evidence. A local fixture, an enqueued input, or a recorded final
   answer must never be relabeled as autonomous task completion or platform
   approval. Do not push, publish, or update live services as part of these tests.
