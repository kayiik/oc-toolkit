# Codex native hook setup and review

Review the installed code and selected profile before registering or trusting
this optional native hook. Hook setup is separate from the basic standalone
Codex queue adapter. A setup preview does not send a live message.

## Exact code and behavior

In this checkout, inspect:

- `adapters\codex\native-hook.mjs`
- `adapters\codex\hook-peer.mjs`
- `adapters\codex\source-mcp.mjs`
- `adapters\peer-state.mjs`
- `adapters\dot\codex-source-client.mjs`
- `mcp\codex-source.ps1`
- `mcp\Dotbridge.psm1`
- `mcp\ExplicitMessaging.ps1`

For an ordinary installation use the corresponding files under that installed
runtime, not the checkout. The reviewed command must name absolute installed
paths and the explicit profile path. Inspect both code and profile; the hook
definition's trust hash is not a guarantee about mutable profile contents.

The synchronous hook matches only:

```text
PostToolUse
^mcp__coordination__prepare_(message|dot_request)$
```

Both MCP preparation tools send nothing. After successful preparation the hook
uses the native callback's session/workspace and validates the enrolled source.
`prepare_message` dispatches to one configured loopback OpenCode recipient.
`prepare_dot_request` performs one explicit bridge send, own-message status read,
or own correlated-reply read through the local PowerShell worker. The worker's
stdin envelope is serialization, not independent proof of native identity.
Codex dot replies are passive: the recipient records a reply with wake=false,
and the source explicitly reads it. No Codex turn is queued by a dot reply.
External reply text is labeled untrusted in the hook's additional context.
The hook does not handle
PermissionRequest, approve tools, change settings, create sessions, retry an
uncertain send or make dot a mandatory relay.

## Prepare review files

1. Inspect a copy of `hook-profile.template.json`. Keep enabled=false while
   preparing it. Populate only the intended native source IDs, exact source and
   recipient workspaces, durable receipt path, recipient ID/loopback endpoint,
   and the existing credential environment-variable NAME. Never paste its value.
   For dot-only use, `bridge.ps1 bind -Harness codex` can stage a disabled profile
   containing exact source/workspace and `dot.configPath`; peer recipient and
   peer receipt fields are needed only for `prepare_message`. Review the bridge
   enrollment and profile separately. See DOT-BRIDGE-PRODUCT.md.
2. Review an MCP entry named `coordination` that runs the installed
   `adapters/codex/source-mcp.mjs` with Node. Use installed absolute paths.
3. Review the corresponding PostToolUse entry below. Merge it into the chosen
   project's `.codex/hooks.json`; preserve existing entries. Likewise merge MCP
   configuration rather than replacing the project's `.codex/config.toml`.
   Do this only when native setup is authorized. Example files with `.example`
   suffixes are inert and are not a hook installation.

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

## Trust in the ordinary Codex CLI

1. In the chosen trusted project, open the ordinary Codex CLI. Confirm the
   intended workspace and native conversation through `/status`.
2. Enter `/hooks`. Find the new or modified **PostToolUse** entry whose matcher
   and absolute command are exactly the reviewed ones above. Inspect its source
   path, command, timeout, current hash and trust status. Do not trust all hooks
   as a shortcut.
3. The owner reviews and trusts that exact definition using Codex's hook UI.
   An agent must not approve it. Do not use `--dangerously-bypass-hook-trust` or
   edit trust stores. If managed policy refuses it, stop and report that refusal.
4. Confirm the intended MCP connection is available. Enable the profile only
   after enrollment/recipient/credential-reference review and the specific live
   qualification are authorized. Trust alone is not a direction to send.
5. Run only the then-authorized bounded native test. Verify the actual callback
   fields, successful-tool result shape, durable receipt, exact recipient and
   correlated response. A mock event or queue admission is not this evidence.

If Codex marks a changed hook untrusted/modified, review the new exact definition
again. The former single-tool matcher does not cover dot requests; expanding it
requires review of the new definition and its additional code/profile. Missing
registration, disabled enrollment or a disconnected recipient
should be reported as that precise prerequisite; do not invent an identity or
broaden access to make a test pass.

Official behavior reference: https://developers.openai.com/codex/hooks
