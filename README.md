# oc-toolkit

Help your agent sessions work together: divide a task, ask another session a
question, review a result, or hand work over without losing context.

The toolkit adds **coordination skills and a lightweight message relay** to
tools you already use. It is not another agent harness, model service, or
required manager process. Any session can coordinate; peers can also talk
directly.

Use it when you want to:

- Have an implementation session and an independent reviewer work on one change.
- Ask another session about a related repository or dependency.
- Bring an explicitly configured Codex or dot participant into the conversation.
- Continue a longer task with shared context and clear replies.

## Start here

1. Clone or download [kayiik/oc-toolkit](https://github.com/kayiik/oc-toolkit).
2. Install the bundle into a project, or install it once for your user.
3. Connect it to your chosen runtime.
4. Give an agent a coordination task.

The [getting-started guide](docs/GETTING-STARTED.md) follows this path through
a first task, including a manual send/reply check.

```powershell
git clone https://github.com/kayiik/oc-toolkit.git
cd oc-toolkit
```

## Install

The packaged command runtime targets **Windows and PowerShell 7**. The primary
native adapter targets **OpenCode v2**.

From the downloaded repository, preview and then install into an existing
project:

```powershell
pwsh -NoProfile -File .\install.ps1 -Scope Project -Target "C:\work\my-project" -Preview
pwsh -NoProfile -File .\install.ps1 -Scope Project -Target "C:\work\my-project"
```

Reopen OpenCode in that project to load its installed skills, command, and
plugins. Project runtime files live in `.coordination-toolkit/`.

Prefer one installation across your projects? Use the explicit User scope:

```powershell
pwsh -NoProfile -File .\install.ps1 -Scope User -Preview
pwsh -NoProfile -File .\install.ps1 -Scope User
```

The installer keeps a file manifest, refuses conflicting modifications, and
does not merge your `opencode.json`. Updates and uninstall preserve configured
profiles and modified files. See the [operator guide](docs/OPERATOR-GUIDE.md).

## Give it a first task

In an OpenCode session with the toolkit loaded, ask:

> Use coordinate-work for this repository. Have one session explain the proposed
> change and another independently review it. Reuse suitable sessions, or create
> participants within the scope I approve. Exchange findings through the relay
> and bring me a checked result.

You can also use `/coordinate`. For this first exercise, ask the participants
to read and explain existing files before assigning edits.

There is no mandatory coordinator registration, lane configuration, task
database, or watcher for this workflow. The optional managed workflow adds
durable assignments, questions, acceptance, and finite supervision when you
want them.

## Runtime setup is separate from toolkit features

An OpenCode session runs in OpenCode. A Codex session runs in Codex. API
addresses, authentication, model selection, host permissions, and external
connections are **your runtime configuration**, not missing toolkit features.

For example, the OpenCode relay connects to an authenticated loopback v2 API.
Reuse your running service or configure one through OpenCode. Optional dot
messaging uses your own enabled profile and recipient connection. The package
ships disabled templates, not somebody else's accounts or working sessions.

See [runtime configuration](docs/RUNTIME.md) for setup and
[supported capabilities](docs/SUPPORT.md) for actual implemented and missing
operations. Those are different questions.

## What you get

| Part | Purpose |
| --- | --- |
| `coordinate-work`, `coordinate-lane`, `session-communication` | Guidance for delegation, peer work, review, replies, and continuity. |
| `relay.ps1` | Optional participant labels, explicit addresses, send/reply, reconciliation, and supported native session operations. |
| `followup.ps1` | Opt-in, finite follow-up without a required coordinator. |
| `coord.ps1` | Optional structured assignments, tracked questions, result acceptance, and lifecycle controls. |
| Native adapters and MCP bridge | OpenCode integration and separately configured peer/cloud routes. |
| Installers | Manifest-owned Project/User install, update, and uninstall. |

The toolkit leaves models, providers, permissions, and execution modes with
the host. Its optional agent presets inherit host permissions.

## Reliability and privacy

- A transport receipt is not proof that a participant completed the task.
- Uncertain sends are reconciled with the same message ID, not blindly repeated.
- Message labels are descriptions, not authentication or access grants.
- Installing files does not silently activate an external integration.
- Runtime messages, profiles, and local work records are not repository content.

Read the [privacy guide](docs/PRIVACY.md) and [security policy](SECURITY.md).

## Documentation

- [First task](docs/GETTING-STARTED.md)
- [Runtime configuration](docs/RUNTIME.md)
- [Send, reply, discovery, and observation](docs/COMMUNICATION.md)
- [Supported adapters and genuine capability gaps](docs/SUPPORT.md)
- [Install, update, repair, and uninstall](docs/OPERATOR-GUIDE.md)
- [Visual use cases](docs/VISUAL-GUIDE.html)
- [Optional managed CLI](docs/CLI.md)
- [Compatibility and migration](docs/MIGRATION.md)
- [Contributing and local tests](CONTRIBUTING.md)

## License

[MIT](LICENSE).
