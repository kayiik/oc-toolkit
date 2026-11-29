# Roadmap

The current foundation is coordinator-optional communication and work guidance:
OpenCode v2 relay operations, optional finite follow-up, an opt-in managed
workflow, and separately configured peer/cloud adapters.

## Product priorities

- Keep the first task short: install, connect a runtime, exchange a result,
  and understand what was actually completed.
- Improve actionable connection diagnostics without guessing an API endpoint,
  changing a model, or enrolling an account automatically.
- Qualify additional host versions and native adapter operations independently.
- Add Codex native queue-read/activity support only when a documented interface
  can provide truthful results.
- Qualify the staged Copilot extension lifecycle and Codex-to-dot roundtrip
  before promoting their support status.
- Investigate additional platforms and concurrency hardening with isolated tests.

## Design commitments

The toolkit does not require a fixed coordinator topology, prescribe a model
provider, or turn runtime provisioning into a coordination feature. New
integrations remain optional. Configuration, supported operations, and
verification scope must be documented separately.

See [supported capabilities](docs/SUPPORT.md), [the design](docs/COORDINATION-DESIGN.md),
and [contributing](CONTRIBUTING.md).
