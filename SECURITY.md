# Security

## Reporting

Do not include credentials, private conversation content, production profiles,
or exploit details in a public issue.

Use GitHub private vulnerability reporting when it is enabled for the
repository. If no private reporting channel is available, ask the maintainer
for one without posting sensitive details. Rotate an exposed credential through
its owning system; deleting a public file alone is not remediation.

Security fixes are evaluated against the current source. No response-time SLA
or independent security certification is claimed.

## Trust boundaries

- The OpenCode transport requires an authenticated loopback API and refuses
  credentials embedded in URLs and HTTP redirects.
- Participant labels are cooperative descriptions, not authentication.
- Native source tools derive the caller context from the host, not prompt
  arguments. Own-message access does not grant session-management access.
- Management routes and separately enabled source policies are independent.
- HTTPS callbacks validate public destinations, pin resolved addresses for the
  request, preserve TLS hostname validation, and reject redirects.
- Profiles and runtime secrets are supplied by the operator. Installation does
  not enable an external account or trust a native hook automatically.

Host permissions, operating-system access controls, and model execution remain
part of the selected runtime's security model. Do not expose a native API or the
local bridge transport to an untrusted network without a separate review.

See [privacy and local data](docs/PRIVACY.md) before sharing diagnostics.
