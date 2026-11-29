# OpenCode to Codex peer source candidate

This source path uses OpenCode's native ToolContext and Codex's installed local
App Server queue protocol. A bounded native exchange has verified targeted
pickup and a correlated answer. Isolated fixtures and that bounded exchange
do not establish general busy handling or lifecycle control. Native hook trust
and source enrollment are runtime setup; see [SUPPORT.md](SUPPORT.md) for the
operation matrix.

## Installed tools

- `peer-message_send_message`: target alias, messageId, correlationId, kind,
  bounded body and optional replyTo. Answers require replyTo.
- `peer-message_get_message_status`: only the originating source's messageId.

The tools accept no sender ID, workspace, executable, recipient thread ID,
server endpoint or credential. OpenCode ToolContext supplies sessionID and
directory. Its installed client passes that context in process to the adapter;
there is no worker stdin/environment identity claim. An explicit enabled profile
must enroll that exact source ID/workspace and one recipient alias.

The installer creates `peer-message-registration.json` beside the OpenCode
client and tools. It names the installed adapter and its initially disabled
`adapters/opencode/peer-profile.json`. Project and explicit User installs use
their own absolute runtime paths. No development-checkout reference is needed.
The installer does not register/trust a Codex hook or edit Codex configuration.

After any OpenCode config-time tool installation/update, quit and restart
OpenCode when convenient; an already-running client keeps its loaded tools.
This development change does not restart a client.

## Explicit enrollment and native prerequisites

Review the installed disabled profile before enabling it. Supply:

1. The exact OpenCode source workspace and approved native source session IDs.
2. An absolute durable receipt directory preserved by project cleanup.
3. The absolute installed Codex executable, one recipient alias, its native
   thread UUID and exact workspace.

An existing local Codex daemon and already-loaded target thread are required.
The adapter invokes only `codex app-server proxy`; it does not start/restart a
daemon, guess a socket, resume history, create a session or substitute a target.
The source inspector reads that one exact thread with includeTurns=false and
checks its ID, workspace and current loaded status. Unloaded/error sessions,
approval waits and input waits are refused before queue submission. Native
source enrollment is an operator choice; it is never inferred from recency.

Before a new send, the adapter calls OpenCode's native permission handler for
`peer-message_send_message`, scoped to `<alias>:<thread UUID>`. A denied request
or cancellation cannot enqueue. The adapter does not approve the request or
change permission rules.

## Native transport and receipts

Read-only validation uses `thread/read`. Submission uses `thread/queue/add`
with a deterministic clientUserMessageId and one text input. The native queue
entry must echo the expected client ID and exact input before acceptance is
recorded. The message carries source, message/correlation IDs and reply-to.
Text travels over the proxy's stdin, not command arguments. The proxy's child
environment forwards standard path/home settings and an existing CODEX_HOME
reference only; it does not forward API keys or OpenCode passwords.

The private proxy is closed/reaped after the operation. It never stops the
shared daemon. No thread/queue/start, turn/start, steer, interrupt, resume,
settings update, model override or permission-policy write is issued.

Receipts are persisted before submission, keyed by native source/workspace and
message ID, with the exact recipient mapping pinned. Reuse with different
content or mapping is refused. Accepted receipts prevent duplicates after the
native queue entry has been consumed. Concurrent sends use one exclusive lock.

Unknown attempts permit bounded read-only `thread/queue/list` reconciliation
(at most five pages of 100 entries), not another add. A matching native client
ID plus exact input establishes accepted-reconciled. A missing/consumed entry,
disconnect or unsupported response stays uncertain. Source status cannot read
another source's receipt. Stale locks require explicit inspection/recovery.

Acceptance means native queue admission. It does not prove automatic pickup,
active-turn steering, a correlated recipient response or task completion. Real
pickup/busy behavior must be qualified on the selected installed native runtime
before this candidate is advertised as finished ordinary-session messaging.

## Evidence and remaining qualification

Inspected OpenCode 1.19.4 and its built-in customize-opencode guidance; inspected
the installed SDK ToolContext contract. Inspected Codex 0.166.0 CLI help and its
generated schemas: ThreadRead, ThreadQueueAdd/List, QueuedSubmission and native
activity flags. These are version-specific source/interface evidence.

Focused tests use fake native identities, an injected queue, and an actual
subprocess speaking fixture JSON-RPC. They test source/workspace/recipient
isolation, inactive/waiting refusal, permission denial/cancellation, admission,
concurrency, payload/mapping conflicts, uncertain outcomes and owned-proxy
cleanup. They do not connect a real daemon or send an agent message.

Commands:

```powershell
node --test tests/opencode-codex-peer.test.mjs tests/codex-native-hook.test.mjs
pwsh -NoProfile -File adapters/opencode/tests/install.ps1
```

Before release, qualify installed tool discovery, actual native proxy/queue
behavior and one correlated ordinary-session exchange under the required
authorization. Codex-to-OpenCode hook qualification and Codex-to-dot source
support remain separate gates; see CODEX-NATIVE-SLICE.md and CODEX-HOOK-REVIEW.md.

No paid model request, live agent message, hook activation, credential change,
model change or shared-daemon operation was performed by these fixtures.

Focused tests cover peer routing, native source callbacks, strict tool arguments,
permission forwarding, timeout reconciliation, and duplicate protection.
Installer checks cover complete peer registration and disabled-by-default
Project/User installation. Those fixtures do not start a native model session.
