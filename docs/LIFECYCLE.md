# Durable assignment lifecycle

These commands manage local OpenCode coordination records. They do not add
Codex coordination, interrupt native turns, certify worker claims or grant
permission for external actions. Use the installed `coord.ps1` and the actual
project `-Root`; no route is inferred by recency.

## Intent and recovery

`assign` saves the immutable task ID, exact lane/coordinator routes, ownership,
outcome, acceptance, constraints, brief path/hash and planned dispatch receipt
before validating routes and submitting. States progress through `prepared`,
`dispatching`, then `active` on acceptance or `blocked` on an uncertain result.
A validation failure preserves intent with `validation-failed` and sends nothing.
Reusing a task ID refuses before transport, including after an interrupted run.

```powershell
pwsh -NoProfile -File '<runtime>/coord.ps1' assignment-reconcile -Root '<project>' -TaskId '<task>'
```

Reconcile reads only the saved receipt and exact route/marker. Acceptance may
restore an interrupted task to active; missing receipt or marker is not proof
of nondelivery and never resends. It does not start supervision. Inspect and
explicitly arm/start the existing finite supervisor if needed. A stopped,
reported, closed or handoff-ready task is never reactivated by this command.

`report` records immutable report path/hash and status before notifying its
coordinator, and persists the notification receipt path before transport. A
repeated report cannot overwrite evidence or duplicate delivery. An offline
route with no attempted transport remains `pending-validation`; use the
existing `report-retry` after recovery. Once a receipt is planned or attempted,
reconcile instead of resending:

```powershell
pwsh -NoProfile -File '<runtime>/coord.ps1' report-reconcile -Root '<project>' -TaskId '<task>'
```

This updates notification evidence without reopening terminal task state or
sending another message. Accepted notifications stay accepted even after the
bounded native history rolls over. Uncertainty remains explicit.

## Stop, close and prepare a handoff

```powershell
pwsh -NoProfile -File '<runtime>/coord.ps1' assignment-stop -Root '<project>' -TaskId '<task>' -Note '<reason>'
pwsh -NoProfile -File '<runtime>/coord.ps1' assignment-close -Root '<project>' -TaskId '<task>' -Summary '<review result>' -DetailPath '<absolute review evidence>' -Note '<close reason>'
pwsh -NoProfile -File '<runtime>/coord.ps1' assignment-handoff -Root '<project>' -TaskId '<task>' -ToLane '<exact configured lane>' -Summary '<remaining work>' -DetailPath '<absolute handoff evidence>' -Note '<handoff reason>'
```

Stop is local, works without a server, saves its reason and prevents further
supervisor wakes. Close/handoff require a terminal report or a prior local stop;
active work cannot be silently transferred. Close records its prior status,
review evidence path/hash and reason. It is administrative closure, not a
successful-test claim. Handoff records the exact configured recipient route
and evidence, becomes `handoff-ready`, and sends nothing. It explicitly keeps
`ownershipTransferred=false`, `recipientDispatched=false` and
`nativeExecutionStopped=false`. Check actual native work and settle exclusive
ownership before deliberately creating any successor assignment. The candidate
supports a local `handoff-accept` record by that exact recipient, requiring
hashed review evidence and explicit operator confirmation of execution release.
This is manual release evidence, not native quiescence attestation. A new
`assign -PredecessorTaskId <old-id>` links one exact successor intent before
dispatch, preserves context/claims/unresolved obligations, and rejects another
claim. A claimed handoff with missing successor state requires inspection and
restoration of reviewed evidence; it never authorizes a replacement submission.

Close/handoff decisions are immutable; generic status changes and late reports
cannot rewrite them. A late correlated answer can still be retained locally,
without a native prompt or task restart. Stopped tasks cannot reactivate implicitly.
Explicit active status for a blocked/clarification task requires accepted
initial dispatch, a reason and no terminal report. It never starts supervision.
Every terminal `assignment-status` update now also stops its existing guard.

`task-ack`, `task-ask`, `task-answer`, `task-waive` and `task-resume` separate
understanding, dependency resolution and resumed work. `report -Status done`
submits a result; only an explicit coordinator `task-accept` records acceptance
with hashed review evidence. A generic native answer/idle state is not acceptance.
`task-pause` is reversible, unlike terminal stop. Lane pause/takeover/handback
advance control revisions; stale ordinary status writes, reports, sends and
guards are refused. `lane-close` withdraws the role from new assignments and
preserves outcomes, missing reports and named owners for unfinished obligations.
See RELEASE-WALKTHROUGH.md for exact commands and manual/native boundaries.

Assignments can declare exact `-OwnedFile` write paths in their workspace.
Conflicting managed claims refuse before dispatch; an accepted targeted handoff
can inherit the predecessor claim. Read-only `-FileRef` references grant no write
ownership. Free-form ownership descriptions, unlisted paths, folder scopes and
external writers still require manual ownership review.

Lifecycle changes and supervisor cycles share a local project file lock. An
in-flight cycle finishes before stop obtains the lock; after stop returns no
new cycle can dispatch for that terminal task. Independent native work continues
until explicitly stopped through its harness. Runner termination checks the
matching token, PID and exact process start identity before killing; old or
unverifiable lock metadata is reported, and unrelated processes are preserved.
Upgrade a running legacy supervisor only in a quiescent window: these source
changes do not replace the functions already loaded by a legacy process.

## Evidence and cleanup

Cleanup previews by default. Age alone never releases evidence. Assignment,
dispatch, supervisor and detached-process records/logs remain retained, including
uncertain markers and completed-task evidence. Reports referenced by any retained
JSON record remain protected. Unreadable reference records fail cleanup closed.

Only redundant/consumed, unreferenced direct files in this project's
`.coordination/reports` may be explicitly released. Release records the current
path/hash and reason, and removes nothing:

```powershell
pwsh -NoProfile -File '<runtime>/coord.ps1' evidence-release -Root '<project>' -DetailPath '<absolute redundant report copy>' -Note '<why it is disposable>'
pwsh -NoProfile -File '<runtime>/coord.ps1' evidence-release -Root '<project>' -DetailPath '<absolute redundant report copy>' -Note '<why it is disposable>' -Yes
pwsh -NoProfile -File '<runtime>/coord.ps1' cleanup -Root '<project>'
pwsh -NoProfile -File '<runtime>/coord.ps1' cleanup -Root '<project>' -Yes
```

Applied cleanup deletes only released reports older than seven days, still
unreferenced and byte-identical to the release hash. Modified files, unreleased
files and linked paths are protected/refused. It never recursively deletes a
directory or touches session history, subscriptions, credentials, services,
supervisor state or live native work. Release ledgers remain as audit evidence.
Automatic evidence archive/pruning and remote retention are deferred.
