# Host adapter contract

This contract separates coordination intent, transport behavior, native source
identity, and host execution. It does not require a dedicated coordinator or
prescribe a team workflow. See [SUPPORT.md](SUPPORT.md) for implemented adapters
and [RUNTIME.md](RUNTIME.md) for configuration.

## Ordinary relay addresses

An address names a tool, a native session/thread, and the route needed by its
adapter. Optional labels, project notes, and sender descriptions aid discovery;
they are not authentication or permission grants.

An adapter must declare which operations it actually implements:

- Discovery and exact identity/directory observation.
- Active send versus quiet context delivery.
- Admission, native history/inbox observation, and uncertain-send reconciliation.
- Reply routing and correlation.
- Session creation, resume, attach command output, interrupt, or deletion where
  supported by the host.

Do not infer one operation from another. A queue API is not automatically a
native queue-read API, and returning an attach command does not open a terminal.

## Native source identity

Specialized own-message tools require caller context supplied by the native
host, not a session ID typed in a prompt or passed as a model argument.
Bind the native source and exact workspace through the adapter's verified host
interface, then recheck the backend route and configured source policy.

For OpenCode, source authorization can include native-bound OpenCode sessions beyond the pinned management sessions.
Message status and reply reads are restricted to the originating session and
its correlated message. Access to one message alone grants no general history,
discovery, session control, or management authority.

The separately authorized `message_reply` operation targets the recorded exact
source route. Quiet return and active wake are distinct operations. Source
authorization does not broaden the management allowlist.

The native OpenCode tools are:

- `shared-message_send_message_to_dot`
- `shared-message_get_message_status`
- `shared-message_read_reply`

Codex hook and staged Copilot SDK paths have separate identity and reply
contracts; they cannot borrow OpenCode's caller identity.

## Truthful delivery states

1. Persist intent and a stable message/idempotency key before dispatch.
2. Distinguish transport admission from delivery, reply recording, native return
   acceptance, and completed model work.
3. Treat a timeout as uncertainty. Inspect the original marker/receipt before
   considering a retry; do not silently submit a replacement key.
4. Preserve source/reply correlation across a resumed host turn.
5. Do not interpret silence, idle status, a pending permission, or an unfinished
   tool call as completed work.

An external platform approval reply-to attribution belongs to that platform.
The toolkit cannot claim it from ordinary message text or a local synthetic
fixture without structured correlation emitted by the actual integration.

## Optional managed work

The `coord.ps1` workflow adds local assignments, reporting contracts, acceptance,
ownership revisions, and finite guards. Its ledger fields describe
operator-controlled coordination state, not independent cryptographic identity.
Ordinary peer messages do not need that ledger.

Declared write claims do not lock out unrelated editors. Native UI takeover,
permission approval, and host lifecycle changes require their own supported
interfaces and authorization.

## New adapter verification

Use isolated fixtures for two-origin/workspace matching, cross-read denial,
duplicate/unknown outcomes, bounded text/hops, reply routing, and preservation
during install/update/uninstall. Then qualify the actual native operation in
an explicitly selected runtime before advertising end-to-end support.

Keep private native identities and detailed execution history in local evidence;
public documentation should contain synthetic examples and sanitized results.
