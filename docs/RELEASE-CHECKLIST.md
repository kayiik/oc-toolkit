# Release checklist

Use this checklist for the exact source and archive being published. A local
fixture pass, a native integration pass, and a published artifact are distinct.

## Repository and privacy

- [ ] Confirm the destination repository, visibility, license, and publication authority.
- [ ] Review tracked/untracked source, commit history, branches/tags, and author metadata.
- [ ] Exclude credentials, configured profiles, native IDs, local registrations,
  private working notes, and personal operating history.
- [ ] Use a reviewed clean-history snapshot if earlier commits contain private material;
  preserve the original development repository rather than rewriting it implicitly.
- [ ] Check the README's first-task path and all relative documentation links.
- [ ] Keep runtime setup separate from unsupported or unverified adapter operations.
- [ ] Do not distribute personal model preferences or agent permission overrides.

## Isolated checks

Run from the repository root with Windows, PowerShell 7, and Node.js 24:

```powershell
pwsh -NoProfile -File tests/run.ps1
pwsh -NoProfile -File tests/relay.ps1
pwsh -NoProfile -File tests/coordination-release.ps1
pwsh -NoProfile -File tests/supervisor-regressions.ps1 -RuntimeRoot .
pwsh -NoProfile -File tests/cli-runtime-correction.ps1
pwsh -NoProfile -File tests/opencode-peer-return.ps1
pwsh -NoProfile -File tests/bridge-dynamic-bind.ps1
pwsh -NoProfile -File tests/codex-host.ps1
pwsh -NoProfile -File tests/explicit-messaging.ps1
pwsh -NoProfile -File tests/mcp.ps1
pwsh -NoProfile -File adapters/opencode/tests/install.ps1

$testFiles = @(Get-ChildItem tests, adapters/opencode/tests -Filter '*.test.mjs' -File |
  ForEach-Object FullName)
node --test --test-concurrency=1 $testFiles
```

These are fixture tests, not requests to a live model or cloud account.
The optional manual CI workflow runs the mock-only checks without integration
secrets on an explicitly selected runner. Publication does not rerun suites.

## Distribution

- [ ] Build from the explicit package source manifest and include the selected license.
- [ ] Exclude the development repository's local state and configured profiles.
- [ ] Extract the archive into a clean directory and compare its source hashes.
- [ ] Run the installer regression with `-PackageRoot <extracted-package>`.
- [ ] Verify Project and fake-User preview/install/update/uninstall.
- [ ] Check installed documentation and inherited agent permissions.
- [ ] Verify modified-file, configured-profile, and unmanaged-guidance preservation.
- [ ] Check relative links and document the exact archive digest.

## Native integration checks, when claimed

Select a test runtime and authorize its accounts, model use, messages, and cleanup.
Do not make live integration tests an implicit side effect of CI or installation.

For each claimed route:

1. Record host versions and the tested operation, using sanitized public metadata.
2. Bind actual native session/workspace identity where the source adapter requires it.
3. Retain one request ID and distinguish admission, callback delivery, reply
   recording, native return acceptance, and completed work.
4. Reconcile an uncertain outcome before considering another send.
5. Verify the genuine correlated reply through the original source's supported path.
6. Stop only test-owned processes/sessions and preserve unrelated configuration.

Keep detailed transcripts and runtime identifiers in local evidence, not in the
public repository. Publish the operation, environment/version scope, outcome,
and unresolved capability gaps.

## Support claims

Update [SUPPORT.md](SUPPORT.md) only when the relevant implementation and
verification exist. Additional models, native permission decisions, automatic
UI takeover, new harnesses, and broader lifecycle operations are not qualified
by an unrelated message exchange. Credentials and a running host service are
runtime setup, not product limitations.
