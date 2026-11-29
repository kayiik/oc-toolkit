# Privacy and local data

The repository distributes reusable code, templates, and guidance. It must not
distribute a maintainer's sessions, private project names, live routes,
credentials, local operating history, or personal agent settings.

## What is stored

- Relay state can contain participant labels, native IDs, directories, messages,
  return addresses, receipts, and reconciliation records.
- The optional managed workflow stores briefs, assignments, reports, questions,
  ownership/control records, and supervision evidence.
- Enabled bridge integrations store their configured subscriptions, outbox,
  source messages, replies, and dispatch records.

These are working data. They may contain private source code or conversation
content. They are not automatically safe to publish merely because they are
JSON or contain no password.

The bridge's explicit collector processes deliberate source submissions.
If transcript collection is configured instead, it observes the selected
pinned-session events. Review the collection mode before enabling an integration.

## Where it lives

The relay defaults to local application-data state, outside the repository.
`-StateHome`/`COORDINATION_HOME` and integration profiles can select other
locations. `.coordination/` and `.dotbridge/` are local-only directories in this
checkout.

Protect those locations using your operating system's access controls. Message
bodies and most coordination records are ordinary local files, not an encrypted
vault. Windows DPAPI protects supported callback secrets at rest; that does not
encrypt every message or report.

## Credentials and profiles

Keep secret values in your secret manager or runtime environment. Configuration
may name an environment variable or store reference; it must not embed the value.
Distributed integration profiles start disabled and contain no enrolled personal
source sessions.

Installed registrations can contain absolute local paths. Configured profiles
can contain private endpoints or session identities even when their secrets are
referenced indirectly. Treat both as local configuration unless deliberately
sanitized for sharing.

The supplied agent presets inherit host permissions and leave model/provider
selection to the host. The repository is not a vehicle for distributing a
maintainer's personal reasoning settings or team-specific operating rules.

## Before opening an issue or publishing a fork

1. Share the smallest reproduction using synthetic sessions and fake credentials.
2. Remove message bodies, private paths, recipient endpoints, account identities,
   native session/message IDs, and local work reports from attachments.
3. Check tracked files as well as ignore rules; ignoring an already tracked
   file does not remove it from commits.
4. Inspect history, branches, tags, generated archives, and commit metadata.
   Cleaning the latest tree alone does not clean earlier commits.
5. If private history must stay private, publish a reviewed clean snapshot
   with a new history while preserving the original repository separately.

The repository ignore rules cover local state, activated development
registrations, credentials, and internal working notes. Do not force-add those
files. Runtime artifacts generated inside another project need equivalent local
ignore rules there.

See [SECURITY.md](../SECURITY.md) for vulnerability reporting.
