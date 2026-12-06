# Contributing

Start with the [README](README.md), [runtime architecture](docs/COORDINATION-DESIGN.md),
and the guide for the component you want to change.

## Development

The command runtime and fixture suite target Windows, PowerShell 7, and Node.js
24. Fixtures use loopback mock servers, fake credentials, and disposable
Project/User directories. They do not need a model account or an enabled cloud
integration.

Run the focused tests for your change. The main checks are:

```powershell
pwsh -NoProfile -File tests/run.ps1
pwsh -NoProfile -File tests/supervisor-regressions.ps1 -RuntimeRoot .
pwsh -NoProfile -File tests/coordination-release.ps1
pwsh -NoProfile -File tests/openbot-service.ps1
pwsh -NoProfile -File tests/openbot-team.ps1
pwsh -NoProfile -File tests/mcp-protocol.ps1
pwsh -NoProfile -File adapters/opencode/tests/install.ps1

$testFiles = @(Get-ChildItem tests, adapters/opencode/tests -Filter '*.test.mjs' -File |
  ForEach-Object FullName)
node --test --test-concurrency=1 $testFiles
```

Other focused PowerShell suites live in `tests/`. The CI workflow lists the
ordinary mock-only verification sequence. It is manual: select an authorized
Windows runner's JSON label array when dispatching it. It does not start on
pushes or pull requests.

### Opt-in native transport qualification

The ordinary fixtures never start installed native runtimes. With explicit
authorization, `tests/native-relay.mjs` can instead create disposable OpenCode
services and exact native sessions with isolated data/config/state. An optional
`--codex <executable>` replaces the first runtime with a fresh Codex app-server.
No existing server or native session is selected, and no provider credentials
are copied. The harness drives transport messages, not autonomous model work.

```powershell
node tests/native-relay.mjs --run-native `
  --opencode (Get-Command opencode).Source `
  --codex (Get-Command codex).Source `
  --evidence .coordination/native-evidence
```

Keep generated native IDs and transcripts in the ignored evidence directory.
The harness stops only its own development children and preserves its evidence,
including failures. Native queue admission does not promise an idle host stays
idle, processing succeeds, or a task is complete.

Service connector fixtures do not use OpenBot/Muse/Gemini accounts. Their
separate live and installation gates are in
[SERVICE-CONNECTORS.md](docs/SERVICE-CONNECTORS.md). Keep protocol fixtures neutral:
changing a fixture client's name does not prove that product called a tool.

## Changes and review

- Keep adapters consistent with the installed host API/CLI contract.
- Preserve existing data, configured profiles, and modified installed files.
- Use synthetic identities in fixtures. Do not add a real session, user path,
  callback endpoint, private work report, or secret to source or documentation.
- Keep runtime configuration separate from capability documentation.
- Agent presets should inherit host permissions and model choices unless an
  operation genuinely needs its own declared permission.
- When documentation is installed, update `package-files.json` and check both
  portable runtime and native-visible User-core copies.
- Distinguish fixture results from native integration results. A successful
  enqueue is not a completed model task.

Live integration tests are separate from the default suite. Run them only
against an explicitly selected test environment with authorization for its
accounts, messages, model use, and cleanup. Keep detailed local evidence out
of the repository and publish only a sanitized scope/result.

See the [release checklist](docs/RELEASE-CHECKLIST.md) before preparing a
distribution, and [SECURITY.md](SECURITY.md) for security-sensitive reports.
