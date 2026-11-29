# Codex native source candidate

This slice provides a native Codex source path without automatically activating
hooks, registering MCP, enrolling sessions or changing permissions. One bounded
OpenCode/Codex peer exchange has been verified. Codex-to-dot is not yet
end-to-end qualified.
Dot replies are read passively by the source; the bridge does not wake Codex.
Dedicated-test helper bindings are not native caller attestation.

## Supported binding and boundary

Codex's documented `PostToolUse` callback supplies `session_id`, `cwd`, `turn_id`
and `tool_use_id`, separately from model-supplied `tool_input`. Verify those fields
and hook trust behavior against the installed CLI contract. Bounded peer
coverage does not establish every callback shape or configure another runtime.

The small `coordination` MCP server exposes `prepare_message` with target alias,
message/correlation IDs, kind, body and optional reply-to. It accepts no source
identity and does not send anything. A reviewed synchronous PostToolUse hook:

1. For peer dispatch, matches `mcp__coordination__prepare_message`.
2. Requires a successful preparation result matching the exact request hash.
3. Uses the host callback's session/workspace and checks an explicitly enrolled
   source ID, exact source workspace and one configured recipient alias.
4. Verifies that exact OpenCode session and workspace at a loopback endpoint.
5. Persists the message intent before POST; returns a transport receipt as
   PostToolUse additional context. Acceptance does not mean recipient completion.

This is a reviewed local native-hook/process boundary. Hook input supplied by a
unit test or arbitrary shell process is not native attestation. Do not expose the
hook handler as a general tool accepting caller identity. Native callbacks use
the parent conversation ID for subagents, so this binds conversation authority,
not an independently addressable subagent.

The handler never handles PermissionRequest, emits an allow decision, rewrites
tool input, or changes native permission policy. If the MCP tool is denied, its
successful preparation result is absent and nothing is dispatched. Hook trust
is an explicit installation prerequisite authorizing this narrow dispatcher.

## Explicit setup after review

Use installed absolute paths. Copy `hook-profile.template.json` to an explicitly
chosen profile, keep it disabled until reviewed, and supply the source workspace,
enrolled native source session ID(s), durable receipt directory, recipient's
exact ID/workspace/loopback endpoint and existing credential environment name.
No credential value belongs in the profile. The hook process must already have
access to that existing credential reference; this code does not fetch secrets.

An MCP registration under the name `coordination` runs:

```toml
[mcp_servers.coordination]
command = "node"
args = ["C:/approved-install/adapters/codex/source-mcp.mjs"]
```

The separately reviewed Codex hooks.json entry uses:

```json
{
  "hooks": {
    "PostToolUse": [{
      "matcher": "^mcp__coordination__prepare_(message|dot_request)$",
      "hooks": [{
        "type": "command",
        "command": "node \"C:/approved-install/adapters/codex/native-hook.mjs\" \"C:/approved-state/codex-peer-profile.json\"",
        "timeout": 30
      }]
    }]
  }
}
```

These are review examples, not active configuration. Merge with existing
configuration rather than replacing it. Codex requires the owner to review and
trust the exact hook through `/hooks`; changed hooks require review again. Do
not use a hook-trust bypass. No hook or MCP registration is performed by the
toolkit bundle installer. A project config layer must itself be trusted.

## Delivery behavior

Receipts are keyed by native source, source workspace and message ID, with the
exact recipient mapping pinned in the saved identity. Different content or a
changed recipient mapping under an existing message ID is refused.
Accepted receipts remain authoritative after recent history rolls over.
Concurrent submissions use an exclusive per-message lock. Existing prepared,
attempted or unknown receipts permit reconciliation only, never another POST.
A marker found after an interrupted send records accepted-reconciled. Missing
evidence remains uncertain. Stale locks require explicit inspection/recovery;
there is no automatic lock removal or resend.

Only one configured local OpenCode recipient is supported by this hook slice.
The separate OpenCode-to-Codex source candidate now implements native recipient
metadata validation, queue admission and reconciliation; see
OPENCODE-CODEX-PEER.md. The dot source candidate now adds `prepare_dot_request`
for explicit send, own status and passive correlated-reply reads, with the same
native callback boundary. Ordinary setup/enrollment/binding/status/repair are
described in DOT-BRIDGE-PRODUCT.md. Further native qualification, lifecycle control
and a cross-harness supervisor remain separate work; no such supervisor is claimed.
Durable receipts and profile configuration must survive later cleanup.

## Acceptance still needed

- Verify ordinary owner-reviewed hook/MCP setup and additional native callback
  shapes beyond the bounded peer exchange. Unsupported shapes must be refused.
- Qualify the dot candidate with an explicitly selected test recipient and a
  real correlated own-source reply read. Native host policy remains in effect;
  do not bypass a denial through another route.
- Qualify broader lifecycle behavior before claiming ordinary two-way product
  support. The dot reply path provides passive reads, not automatic wake.

Focused command: `node --test tests/codex-native-hook.test.mjs`.
Tests use injected transports and a separate real loopback fixture; they do not
start a model, native session, production listener or connector.

### Fixture coverage

- Focused tests cover preparation/source-field refusal, native-event
  admission, route limits, history-rollover duplicate prevention, conflicting
  reuse, timeout reconciliation, unknown preservation, concurrent duplicate
  refusal, missing credentials/wrong route, MCP preparation and output redaction.
- The loopback fixture uses fake credentials and a disposable local listener,
  not a model account or native hook callback.
- The installer suite checks fake Project/User installs, preview, uninstall,
  modified-file preservation, obsolete-file handling, and retained state.
- Generated schemas and simulated hook events are not native caller proof.
  Runtime activation and end-to-end qualification remain separate from installing
  the source files. See [SUPPORT.md](SUPPORT.md) for current integration scope.

References:

- [Official Codex hooks](https://developers.openai.com/codex/hooks): native fields,
  tool coverage, PostToolUse result/context, hook review/trust and local execution.
- [Official App Server](https://developers.openai.com/codex/app-server): native
  protocol and generated schemas. The generated local protocol is evidence for
  the installed CLI; no app-server connection or model request was made.
