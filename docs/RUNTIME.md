# Runtime configuration

The toolkit coordinates work through existing tools. The host runs sessions,
models, native queues, permissions, and terminals. An API address or credential
is connection configuration, not a missing toolkit feature.

This page covers setup. [SUPPORT.md](SUPPORT.md) covers implemented operations
and actual capability gaps.

## OpenCode

The packaged command runtime targets Windows and PowerShell 7. Its native
OpenCode transport uses the v2 API. The source plugin declares its supported
SDK version in `adapters/opencode/plugins/coordination/package.json`.

### Service

Reuse the OpenCode service you already operate, or start an explicitly selected
loopback service. For example, after configuring the host's authentication:

```powershell
opencode serve --hostname 127.0.0.1 --port 4096
```

This is an example binding, not a toolkit-assigned port. Keep it in a separate
terminal or use the host's service management. Consult your installed
`opencode serve --help` and the [OpenCode CLI documentation](https://opencode.ai/docs/cli/).
The toolkit installer does not change the host service.

The relay accepts a loopback `http` or `https` origin, optionally ending in
`/api`. It refuses embedded credentials, redirects, and non-loopback origins.
Use a separately secured integration for a remote/cloud participant rather
than exposing the native API.

### Authentication

Provide the server credential through your existing secret store or process
environment. The default reference is `OPENCODE_SERVER_PASSWORD`; the default
Basic authentication username is `opencode`.

Use `-PasswordEnv <environment-name>` and `-Username <username>` when your
runtime uses other names. The environment reference must be available in the
process running the relay. No password value belongs in an address, prompt,
tracked profile, issue, or log.

### Sessions and directories

Use actual native session IDs and their directories. The relay validates a
supplied directory against native metadata; a label does not substitute for
that identity. `discover` lists candidates from the selected server.

The host's existing model, provider, and permissions remain in effect. Agent
presets supplied by this toolkit inherit host permissions. They do not impose
a private model preference or question-tool policy.

### Shared relay state

Cooperating sessions can use the same `-StateHome` or `COORDINATION_HOME`.
Without an override, relay state lives in the user's local application-data
`coordination-toolkit/state` directory, outside the repository.

Choose a durable location for work spanning temporary folders. State contains
participant addresses, message bodies, and receipts; protect it as working data.
Read-only discovery/capability commands do not create an empty registry.

## Codex

The standalone adapter uses the installed Codex CLI's queue operation for an
explicit thread. Configure the CLI and any selected executable/launcher through
your runtime environment. The optional PowerShell host affects only that child
process; it does not rewrite global PATH, model settings, sandbox policy, or ACLs.

Queue submission, explicit resume requests, and profile-bound native peer
messaging are distinct operations. See [COMMUNICATION.md](COMMUNICATION.md) and
[OPENCODE-CODEX-PEER.md](OPENCODE-CODEX-PEER.md).

## Optional dot messaging

Use your own recipient connection and an explicitly enabled source profile.
The package contains disabled templates, not a tunnel, account, subscription,
or credential belonging to someone else.

The setup sequence is:

1. Create/review a profile from the supplied template.
2. Select its API, state directory, native source policy, and credential references.
3. Bind the installed native source adapter and enable the intended route.
4. Configure the recipient transport, callback subscription, and notifier in
   your execution environment.
5. Check readiness and perform one correlated send/reply test from the actual
   native source.

See [DOT-BRIDGE-PRODUCT.md](DOT-BRIDGE-PRODUCT.md) for the preview-first commands.
Subscription renewal and process supervision follow your runtime's lifecycle.
They are not a capability gap and are not configured by copying a development
machine's state.

Source-message access and MCP session-management allowlists are separate.
Announcing a relay participant does not enroll it in either policy.

## Optional managed workflow

Only the managed `coord.ps1` workflow needs a coordinator/lane configuration.
Its finite supervision defaults are configurable product behavior, not a
required team working style. See [CLI.md](CLI.md).

There is no managed-workflow setup step for ordinary relay messages.
