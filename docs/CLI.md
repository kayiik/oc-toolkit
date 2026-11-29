# CLI reference

This is the **optional managed OpenCode workflow**: configured
coordinator/lanes, assignments, control, and recorded acceptance. For ordinary
coordination and session-to-session communication without that setup, start
with [COMMUNICATION.md](COMMUNICATION.md) and `relay.ps1`.

Use the installed `coord.ps1` path. Examples below assume project-local installation and a shell at the project root. In project installs this reference is `<project>/.coordination-toolkit/docs/CLI.md`; the native-visible User core is `<user-home>/.config/opencode/coordination/runtime/core/docs/CLI.md` (legacy AppData core remains an operator-shell fallback). `-Root` is the coordination state root, and can be a separate durable directory. Session working directories are supplied separately. Neither a session ID nor a server address is inferred from a title or from recency.

All commands below target **OpenCode v2 coordination**. The runtime uses the
native v2 `/api` session routes; it does not fall back to the server's web UI
when an API route is wrong. Codex and Claude Code remain unsupported; Copilot
has a staged source-only binding and separate opt-in registration, not
coordinator commands or a running guard. The installed runtime has
`docs/NAMED-HARNESSES.md` for the exact Copilot preview and separate activation
gate. A fifth harness has not been selected.

## Initialize once

The owner must supply a running loopback OpenCode server URL, the **exact existing coordinator session ID and directory**, and a credential environment-variable *name*. The environment/store provides the value; never put a password on the command line or in the config. `init` validates that session and refuses to overwrite an existing `.coordination/config.json`:

```powershell
pwsh -NoProfile -File .\.coordination-toolkit\coord.ps1 init -Root . -CoordinatorSession ses_exact -CoordinatorDirectory "C:\work\control" -Server "http://127.0.0.1:4096" -PasswordEnv OPENCODE_SERVER_PASSWORD
```

To create a coordinator on an existing server, use the user-installed core and an independent state root. Substitute your actual server and working directory:

```powershell
$coord = Join-Path $HOME '.config\opencode\coordination\runtime\core\coord.ps1'
$state = 'C:\coordination\my-work'
pwsh -NoProfile -File $coord init-new -Root $state -CoordinatorDirectory 'C:\work\control' -Server 'http://127.0.0.1:4096' -PasswordEnv OPENCODE_SERVER_PASSWORD -Title 'Coordinator'
```

Run the returned `opencode attach` command in a separate terminal. Use the same `-Root $state` for subsequent commands and provide each lane's actual `-Directory`; store briefs and reports outside disposable projects too. `init-new` creates one session and never starts a server or retries creation. If its result is uncertain, inspect `.coordination/coordinator-creation.json` and the server, identify the exact session, and use `init -CoordinatorSession <id>` with the same server and directory. Do not repeat creation blindly. If there is no known running server, establish one deliberately before initializing.

## Sessions

Discover top-level candidates in one exact directory without changing routing:

```powershell
pwsh -NoProfile -File .\.coordination-toolkit\coord.ps1 discover -Root . -Directory "C:\work\repo" -Json
```

Adopt an exact session after reviewing its title, directory, role, and history:

```powershell
pwsh -NoProfile -File .\.coordination-toolkit\coord.ps1 adopt -Root . -Lane api -Role "API implementation" -Directory "C:\work\repo" -Session ses_exact
```

Create a genuinely new lane:

```powershell
pwsh -NoProfile -File .\.coordination-toolkit\coord.ps1 new -Root . -Lane docs -Role "Documentation" -Directory "C:\work\docs" -Title "Release documentation"
```

Both adoption and creation pin the session. Discovery never silently changes it.
Replacing a lane automatically excludes its prior session. Re-adopting that exact historical session requires the deliberate `-AllowExcluded` switch.

`new` records a creation intent before requesting a session. If creation or route validation fails, inspect `.coordination/lane-creation/<lane>.json` and the server before taking another action. Creation is never retried automatically. After identifying the exact session, run `adopt` with the recorded lane, role and directory; if the record contains a session ID, use that ID. A failed request can still have created a session.

Move the coordinator return route only after validating an exact replacement session:

```powershell
pwsh -NoProfile -File .\.coordination-toolkit\coord.ps1 succeed -Root . -Directory "C:\work\control" -Session ses_replacement
```

## Messaging

Send a detailed brief from a file:

```powershell
pwsh -NoProfile -File .\.coordination-toolkit\coord.ps1 send -Root . -Lane api -TextFile ".coordination\brief-api.md"
```

Send context without starting a turn:

```powershell
pwsh -NoProfile -File .\.coordination-toolkit\coord.ps1 send -Root . -Lane api -Quiet -Text "Hold integration; candidate changed."
```

Each submission creates `.coordination/dispatch/<unique>.json` with a marker and state:

- `prepared`: persisted before transport.
- `attempted`: request began.
- `accepted`: server returned success; queued, not necessarily processing.
- `accepted-reconciled`: a failed/timed-out request's marker was found; do not resend.
- `unknown`: delivery could not be established; inspect or run `reconcile` before deciding.

```powershell
pwsh -NoProfile -File .\.coordination-toolkit\coord.ps1 reconcile -Root . -ReceiptPath ".coordination\dispatch\<receipt>.json"
```

`send-session` is the explicit return route for a worker. Normal `send` appends the exact coordinator return address and reporting convention.

### Cooperative lane-to-lane rules

The coordinator can set `policy.peerEdges` in `<Root>/.coordination/config.json` to a list of directed edges, for example `[{"from":"api","to":"reviewer"}]`. Use exact registered lane names. An edge permits `api` to send to `reviewer`; add a second edge if the reverse direction is wanted. With no edge, lane-to-lane `send`, `send-session`, and tracked `task-ask` refuse before dispatch. A lane may still send to the registered coordinator. Lane-originated `send-session` requires an exact registered destination session and directory. Configure the file while coordination commands are idle and retain its other fields.

For example, a lane can use `send-session -Root '<state-root>' -From api -Session '<reviewer-session-id>' -Directory '<reviewer-directory>' -Text '<message>'`. The receipt reports transport acceptance, not completion. Tracked questions use `task-ask` and `task-answer` for correlation and the dependent step.

These checks are cooperative: `-From` is supplied by the caller and is not native identity authentication. The operator and agents must follow the agreed rules; direct harness access and a caller falsely claiming `coordinator` can bypass them. The coordinator can still use `send-session` for an explicitly validated non-registered route.

Existing configurations that name a lane `coordinator` or `supervisor` are rejected as ambiguous. A destination mapped to both a lane and the coordinator is rejected when a lane sends to that route. Inspect and correct such mappings deliberately; the toolkit does not remove any session.

## Assignments and finite supervision

Create the detailed brief first. Assignment intent, exact routes, brief hash and
the planned receipt are persisted before route validation and dispatch:

```powershell
pwsh -NoProfile -File .\.coordination-toolkit\coord.ps1 assign -Root . -Lane api -TaskId api-contract -Role "API worker" -Ownership "src/api only" -Outcome "validated contract" -Acceptance "targeted tests pass" -Constraints "no commits or deployment" -Summary "Implement the accepted API contract" -DetailPath (Resolve-Path ".coordination\briefs\api-contract.md")
```

An accepted assignment automatically arms and starts **one** finite guard with a four-hour expiry and 30-minute coordinator **and lane** cadence. Check the returned supervisor state and persisted expiry; if start fails, do not claim a running guard. Pass `-NoSupervision` only when deliberately choosing manual observation, or override the horizon with `-SupervisionExpiresAt <ISO-8601>` and optionally `-SupervisionMaxWakes <count>`. An assignment whose delivery is `unknown` is recorded as `blocked`; use `assignment-reconcile -TaskId <id>` to inspect its saved receipt/marker without resending. Recovery never automatically starts supervision. Reusing an existing task ID always refuses before dispatch.

```powershell
pwsh -NoProfile -File .\.coordination-toolkit\supervise.ps1 arm -Root . -Assignment api-contract -MaxWakes 4 -ExpiresAt ([DateTimeOffset]::UtcNow.AddHours(4).ToString('o'))
pwsh -NoProfile -File .\.coordination-toolkit\supervise.ps1 start -Root . -Assignment api-contract
pwsh -NoProfile -File .\.coordination-toolkit\supervise.ps1 status -Root . -Assignment api-contract
pwsh -NoProfile -File .\.coordination-toolkit\supervise.ps1 stop -Root . -Assignment api-contract
```

Direct `arm` does not start a watcher. Active supervision defaults to a 30-minute coordinator and 30-minute lane cadence, and always requires `-ExpiresAt`; `MaxWakes` is an optional additional bound. `once -ForceDue` is for a deliberate one-cycle check. The wake budget is shared across coordinator and lane sends. A runner skips busy sessions, tool/permission waits and unanswered accepted wakes; an idle active lane may be woken when due, but a tool-call or permission wait is not a completed answer. A terminal assignment stops active lane recovery.

For a longer post-completion check, use `coord.ps1 report ... -Status done`, then explicitly arm `-Phase awaiting -AwaitingCadenceMinutes <60-10080> -ExpiresAt <ISO-8601>`. Awaiting wakes the coordinator only and never revives lane work.

Workers close an assigned pocket through the durable return route:

```powershell
pwsh -NoProfile -File .\.coordination-toolkit\coord.ps1 report -Root . -TaskId api-contract -Status done -Summary "Targeted contract checks passed." -DetailPath (Resolve-Path ".coordination\reports\api-contract.md")
```

Use `-Status blocked` or `-Status clarification` with a unique absolute report path **immediately** if the worker cannot proceed or needs an owner decision. `report` records the terminal transition and stops any runner before validating or notifying the pinned coordinator. If route validation is unavailable, it returns `pending-validation` without sending; recover the route and use `report-retry` explicitly. If a message outcome is `unknown`, reconcile the recorded receipt before intentionally sending another notice. `report-retry` refuses to duplicate an accepted or uncertain receipt.

```powershell
pwsh -NoProfile -File .\.coordination-toolkit\coord.ps1 report -Root . -TaskId api-contract -Status blocked -Summary "Cannot proceed: exact owner decision needed." -DetailPath (Resolve-Path ".coordination\reports\api-contract-blocked.md")
pwsh -NoProfile -File .\.coordination-toolkit\coord.ps1 report-retry -Root . -TaskId api-contract
```

Inspect a persisted assignment without changing its status, timestamps, or report receipt:

```powershell
pwsh -NoProfile -File .\.coordination-toolkit\coord.ps1 assignment-status -Root . -TaskId api-contract
```

Omitting `-Status` returns the full schema-versioned assignment JSON and does not require a live server. A missing or invalid task ID fails instead of creating an assignment. **Supplying `-Status` is an update**, retaining the existing text result and accepting `active`, `done`, `blocked`, `clarification`, or `stopped`; add `-Note` when needed:

```powershell
pwsh -NoProfile -File .\.coordination-toolkit\coord.ps1 assignment-status -Root . -TaskId api-contract -Status active -Note "Resumed after owner clarification"
```

For worker completion use `report`: it persists the terminal report, stops
supervision and notifies the pinned coordinator. Reports are immutable;
`report-reconcile` recovers a saved notification receipt without resending or
reopening the task. Terminal direct status updates now also stop the matching
guard. Active updates require accepted initial dispatch, a reason and no report.
Stopped, closed and handoff-ready tasks cannot be reopened through this command.

`assignment-stop` saves a local reason and stops recovery without interrupting
native work. `assignment-close` freezes terminal review evidence.
`assignment-handoff` records an exact configured `-ToLane` and evidence as
handoff-ready without dispatch or ownership transfer. See the installed
[lifecycle guide](LIFECYCLE.md) for exact commands and recovery boundaries.

The candidate also has `task-ack`, `task-ask`, `task-answer`, `task-waive`,
`task-pause`, `task-resume` and `task-accept`, plus revision-based `lane-control`,
`lane-pause`, `lane-takeover`, `lane-return`, `lane-resume` and `lane-close`.
Questions block until an exact answer or owner disposition is inspected. A done
result is distinct from explicit acceptance. `-OwnedFile` claims prevent exact
managed write conflicts; read-only `-FileRef` entries grant no ownership.
Use `-Step`, `-PlanRef` and `-DependsOn` for targeted context continuity. See
[RELEASE-WALKTHROUGH.md](RELEASE-WALKTHROUGH.md) for installation, ask/reply,
control/handoff and the separate native qualification gate.

## Observe and control

```powershell
pwsh -NoProfile -File .\.coordination-toolkit\coord.ps1 status -Root .
pwsh -NoProfile -File .\.coordination-toolkit\coord.ps1 read -Root . -Lane api
pwsh -NoProfile -File .\.coordination-toolkit\coord.ps1 monitor -Root . -Json
pwsh -NoProfile -File .\.coordination-toolkit\coord.ps1 activity -Root . -Session ses_exact -Directory "C:\work\repo" -Marker "wake marker"
pwsh -NoProfile -File .\.coordination-toolkit\coord.ps1 attach -Root . -Lane api
pwsh -NoProfile -File .\.coordination-toolkit\coord.ps1 abort -Root . -Lane api -Yes
```

`status`, `read`, and `monitor` do not wake a session. `monitor` checks the pinned lane and all current children, including resumed older helpers. It flags stuck tools, `finish=length`, and assistant errors. A lane with no children is valid: the API children route returns JSON `[]`, and `monitor -Json` reports the lane. A malformed empty HTTP body is not an empty child list; investigate a resulting error instead of treating it as healthy. `abort` requires `-Yes` and targets only the pinned lane.

For a direct dot message, use the installed `shared-message_send_message_to_dot` source tool **only when that source is enabled and the task calls for it**. Retain its returned `messageId`; use `shared-message_get_message_status({messageId})` then `shared-message_read_reply({messageId,waitMs:0})` for your own correlated reply. `accepted` means stored, `delivered` means callback received, and `pending` means wait/read again—never blindly resend a new key. `coord.ps1 report` is a separate OpenCode coordinator notification, not a dot message. If the source tool/profile is absent, report the missing capability through the assigned return route; do not invent an endpoint or identity.

The attach action emits one line in the verified form:

```text
opencode --server '<url>' --session '<exact id>' '<exact directory>'
```

The CLI relies on `OPENCODE_SERVER_PASSWORD`; it does not print or pass a password.

## Status and detached work

Workers overwrite one short status line:

```powershell
pwsh -NoProfile -File .\.coordination-toolkit\coord.ps1 lane-status -Root . -Lane api -Item "targeted tests" -Next "write report" -Blocker "none" -Jobs "receipt path" -Eta "10m"
```

Run a supervised command detached from the foreground tool timeout:

```powershell
& .\.coordination-toolkit\coord.ps1 run-detached -Root . -Directory "C:\work\repo" -CommandPath "pwsh" -CommandArgument @('-NoProfile','-File','.\test.ps1')
```

The returned receipt path records a snapshot of Git HEAD, status, and hashes for modified/untracked files. Read it without polling after the recorded process exits:

```powershell
pwsh -NoProfile -File .\.coordination-toolkit\coord.ps1 receipt -Root . -ReceiptPath ".coordination\receipts\<receipt>.json"
```

The coordinator must inspect the exit code and log content. `succeeded` is process evidence, not automatic certification of the claimed product outcome.
Command arguments are recorded in the receipt for reproducibility. Never pass secrets as command-line arguments; use the consuming system's environment or credential store.

## Cleanup

```powershell
pwsh -NoProfile -File .\.coordination-toolkit\coord.ps1 cleanup -Root .
```

Cleanup previews and retains dispatch/process/supervisor evidence. A report
becomes eligible only after explicit `evidence-release -DetailPath <absolute>
-Note <reason> -Yes`, if unreferenced and older than seven days. `cleanup -Yes`
deletes only eligible byte-identical report copies; default cleanup removes
nothing. Referenced or modified evidence is retained. See LIFECYCLE.md. External
schedules remain lifecycle-managed by the scheduler that created them.
