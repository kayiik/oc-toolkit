# Optional managed workflow walkthrough

This advanced guide covers managed assignments, reports, control, and lifecycle
checks. For ordinary coordination, start with [GETTING-STARTED.md](GETTING-STARTED.md);
no managed coordinator is required. Host services and credentials are
[runtime configuration](RUNTIME.md). Verify a native integration separately when
claiming its end-to-end behavior; a fixture or queue receipt is not that proof.

## Capability boundaries

| Path | Implemented candidate | Still requires qualification or manual action |
| --- | --- | --- |
| OpenCode coordination | Exact session/workspace API, durable intent, ask/answer, supplied acknowledgment, explicit result review, finite owned watcher, task/lane pause, revision-based takeover, targeted handoff | Bounded native assignment/ack/question/result acceptance and installed watcher start/stop passed. Ordinary first-pass discovery, automatic wake and native UI intervention remain unqualified. |
| OpenCode to Codex | Native ToolContext, exact thread check, queue admission and bounded reconciliation | Bounded native ask/answer coverage; broader busy/lifecycle behavior and automatic Codex supervision are not qualified. |
| Codex to OpenCode | Prepare-only MCP tool plus reviewed native PostToolUse dispatcher | The bounded qualification returned one correlated answer through the native source path. Owner hook trust, other callback shapes and broader reverse-exchange coverage remain separate gates. |
| OpenCode Project source to dot | One bounded native send, callback delivery, quiet reply and same-source readback passed; the temporary binding was restored | User-scope dot roundtrip, other sources/recipients, automatic wake and recurring subscription operation remain unqualified |
| Codex to dot | Native-hook source candidate; own-message status and passive correlated reply read | Active authorized recipient subscription, notifier/connector and real roundtrip; no automatic Codex wake |
| Codex lifecycle/control | Manual native UI and explicit recorded evidence | No automatic pause, takeover detection, native interruption or supervision claim |

Local CLI role/revision fields describe operator-controlled project policy;
they are not native caller attestation. OpenCode ToolContext and the reviewed
Codex callback remain the distinct native source boundaries. CLI lane controls
govern this project's coordinator CLI and supervisor. They do not intercept
human native-UI actions or separate peer/bridge source tools. While using those
paths, pause their automated caller explicitly and use native/manual control.

## Ordinary clean installation

1. Choose an approved complete source package, a project/state location and a
   quiescent setup window. Requirements: Windows, PowerShell 7, Node, the chosen
   native CLIs, an existing loopback OpenCode runtime, and existing credential
   environment/store references. Use existing open sessions; do not replace them.
2. Run `pwsh -NoProfile -File '<package>/install.ps1' -Scope Project -Target
   '<project>' -Preview`, inspect conflicts, then run without `-Preview`.
   For a durable user installation choose explicit `-Scope User -UserHome
   '<home>'`; runtime is `<home>/AppData/Local/opencode-coordination-toolkit`.
   Project runtime is `<project>/.coordination-toolkit`. Installed files survive
   toolkit cleanup. No installer command registers/trusts Codex hooks.
3. At the disclosed setup point restart OpenCode to load config-time assets.
   Initialize `coord.ps1 init` with the observed exact coordinator ID/workspace,
   actual existing server URL and credential NAME. Adopt exact existing workers
   with stable lane names. Verify different roles resolve to distinct intended
   sessions; no newest-session choice is permitted.
4. Review effective roles, allowed edges, supervision, file ownership and
   retention. Question edges default to coordinator/worker directions only.
   Explicit directed peer asks require reviewed `policy.peerEdges` entries such
   as `{"from":"reviewer","to":"implementer"}` in project config. This code
   does not add any edge to an existing project.
5. Configure the disabled peer profiles using OPENCODE-CODEX-PEER.md and the
   disabled bridge profile using DOT-BRIDGE-PRODUCT.md. Choose exact native
   IDs/workspaces, installed absolute paths and existing credential references.
   Review/trust the exact Codex hook through the owner's `/hooks` UI as described
   in CODEX-HOOK-REVIEW.md. Expanding the matcher requires review again. Agents
   cannot trust it or bypass trust.

## Correlated task communication

Use `'<runtime>/coord.ps1'` with the exact project `-Root`. Create a real brief
and `assign` with ownership, outcome, acceptance, summary and `-DetailPath`.
For new work include `-Step`, `-PlanRef`, `-FileRef` and `-DependsOn` where
applicable. These context fields are preserved in a targeted handoff.
Use `-OwnedFile` for exact declared write files. Conflicting managed claims are
rejected before dispatch; read-only FileRef entries remain shareable. Free-form
ownership, folders, unlisted files and external writers require manual review.

The assigned worker records one substantive `task-ack -TaskId '<task>' -From
'<lane>' -Text '<understanding>'`, or asks a blocking question. A result itself
acknowledges the assignment. Acknowledgments never trigger another acknowledgment
or a notification prompt. Supplied local records do not attest native authorship.

```powershell
pwsh -NoProfile -File '<runtime>/coord.ps1' task-ask -Root '<project>' -TaskId '<task>' -From '<owner-lane>' -ToLane '<permitted-role>' -QuestionId '<stable-question-id>' -Text '<one question>' -Note '<why this step depends on it>' -DueAt '<explicit ISO timestamp>'
pwsh -NoProfile -File '<runtime>/coord.ps1' task-answer -Root '<project>' -TaskId '<same-task>' -From '<exact-recipient-role>' -QuestionId '<same-question-id>' -Text '<answer>' -DetailPath '<optional real evidence>'
```

One open blocking question is allowed per task. The task becomes waiting-answer.
The ask and answer keep task/question correlation and exact saved reverse routes.
The answer is durable before dispatch. Repeating the same identity never sends
again; conflicting reuse refuses. An unknown result remains unknown: inspect
its saved receipt/native marker with `reconcile`, or use the named operator for
manual confirmation. Never change question/message identity merely to retry.
Native turn idleness or generic assistant text does not answer the ledger ask.
If the original source is paused, terminal, remapped or at a changed ownership
revision, the answer can be recorded as `available-local-manual` without a native
prompt. Read that exact local answer through assignment-status and preserve
correlation when manually handing it to the named current owner. It is not a
native queue or a delivery receipt, and it never reopens closed work.

Read the exact answer/evidence, then explicitly `task-resume -TaskId '<task>'
-From '<owner or coordinator>' -Note '<what was resolved>'`. Resume does not
start a native turn or a watcher. If an obligation is explicitly deferred,
coordinator `task-waive` requires the question ID, reason, evidence and exact
`-ToLane` next owner. A done result cannot ignore an unanswered question.

The existing finite supervisor can watch active or waiting-answer tasks. An open
ask never causes a lane nudge. At its deadline, at most one correlated escalation
to the coordinator is permitted, within the same shared wake budget and lease.
The local wake intent and budget consumption are saved before transport. A
prepared-local attempt with a missing/uncertain receipt cannot be replaced by
blind rearming. Inspect its exact receipt and native marker; if observation is
unavailable, retain manual mode rather than submit a consequential duplicate.
Busy/approval/pending-tool waits still suppress delivery. No mutual watcher or
acknowledgment loop is created. The watcher must actually be started and alive;
status reports manual/unavailable when it is absent, with owner, scope, lease,
last successful check and process identity evidence.

Workers submit evidence with `report -Status done|blocked|clarification`.
`done` is a submitted result. The coordinator inspects actual criteria/evidence
and uses `task-accept -TaskId '<task>' -From coordinator -DetailPath '<review>'
-Note '<acceptance reason>'` to mark accepted. Process exit, native idle and
transport acceptance never mark accepted automatically.

## Pause, human takeover and handback

`task-pause` records the current task step/reason and stops its watcher; it
does not interrupt native work. `task-resume` reconciles questions before making
it active. To control an entire stable role use:

```powershell
pwsh -NoProfile -File '<runtime>/coord.ps1' lane-control -Root '<project>' -Lane '<role>'
pwsh -NoProfile -File '<runtime>/coord.ps1' lane-takeover -Root '<project>' -Lane '<role>' -Note '<human takeover reason>'
```

`coordinator` names the coordinator control scope; another exact configured lane
limits takeover to that lane. Takeover records human ownership, increments the
revision, pauses automatic sends and stops only affected guards. After the first
revision, control transitions require `-SourceRevision '<current>'`. Lane pause
uses `lane-pause`; it preserves the owner. Automatic intervention detection is
unsupported: explicitly take over before using a conflicting native UI action.
Already accepted native work must be handled in that UI; these commands do not
cancel it, drain queues or kill an adopted harness.

Handback is `lane-return` with a real `-DetailPath` covering changed files,
decisions and next action, plus reason/current revision. It records automation
ownership but stays paused. Then `lane-resume` with the new revision permits
automation again. Neither command restarts a watcher or native turn. Subsequent
sends/asks/reports and `supervise.ps1 arm` must carry current `-SourceRevision`
and `-TargetRevision` for their actual source/target roles. Old watcher epochs
remain stale; deliberately re-arm one finite watcher after reviewing current work.
New assignment acknowledgment/question/report hints and question reply hints
carry the ownership revisions captured for that exact exchange. Reply hints
reverse source/target revisions. They do not silently refresh after another
takeover; review the handback before replacing a stale hint.

## Targeted handoff, closure and cleanup

Use `assignment-stop`, then `assignment-handoff` with exact `-ToLane`, summary,
reason and real handoff evidence. The snapshot retains the current step, plan,
files, dependencies, asks, submitted result, receipts and actual session mapping.
The receiving role inspects that snapshot and operator-confirmed native-work
release, then records:

```powershell
pwsh -NoProfile -File '<runtime>/coord.ps1' handoff-accept -Root '<project>' -TaskId '<old-task>' -From '<named-successor>' -ExecutionReleased -DetailPath '<handoff-review>' -Note '<native-work release and remaining obligations>'
```

Execution release is explicit manual evidence, never invented native quiescence.
An authorized `assign` to the same exact recipient with a new TaskId and
`-PredecessorTaskId '<old-task>'` claims that successor ID durably before sending.
A different successor cannot claim it, including after an interrupted write.
The new intent retains the old context and unresolved obligations for inspection;
no broad rediscovery/replan or silent session replacement occurs.
A claimed successor whose intent is missing is an explicit recovery stop:
inspect the claimed task/receipt and restore reviewed evidence. Repeating assign
does not recreate that potentially delivered intent. Inherited unanswered asks
keep the new task blocked until an explicit coordinator task-waive disposition
names their original task/question, evidence and next owner, then task-resume
continues only that recorded step. Waiver preserves the obligation record.

Close with hashed review evidence using LIFECYCLE.md. Unresolved obligations
must retain a named next owner and manual dependent-notification steps where
no qualified route exists. Cleanup previews; only explicitly released,
unchanged, unreferenced report copies are eligible for deletion. Source, current
plan, installed toolkit, real evidence and handoff/control records survive.

`lane-close -Lane '<role>' -DetailPath '<closure review>' -Note '<reason>'`
withdraws the role from new assignments. If unfinished work remains, an exact
different `-ToLane` next owner is required. The closure snapshot retains supplied
and missing final reports, unanswered obligations and manual notification work;
it stops only affected guards, keeps the native session and cannot silently
reopen through lane-resume. Task close and lane close are distinct operations.

## Validation areas

| Area | What to validate |
| --- | --- |
| Assignments and results | Correlated questions, reports, explicit acceptance, and closure. Local ledger provenance is not cryptographic caller attestation. |
| Supervision and control | Finite owned runner, busy/wait suppression, pause, stale-revision refusal, takeover, return, and resume. |
| Handoff and cleanup | Explicit release/claim, successor acceptance, scoped stop, and evidence-preserving cleanup. Native UI takeover is a separate operation. |
| Stale state and write claims | Local lock, atomic records, captured revisions, and declared exact paths. Unlisted editors remain outside those claims. |
| Installation and adapters | Clean Project/fake-User update/uninstall, native source isolation, and independently qualified host operations. |

## Additional native integration qualification

The basic installer/fixture suite does not require a cloud connection or live
model. For an integration claim, use an explicitly configured test runtime:

1. Record versions, observed binding, receipts, and relevant evidence locally.
   Publish only sanitized scope/results, not native identities or transcripts.
2. Exercise the intended OpenCode/OpenCode or OpenCode/Codex exchange and its
   actual correlated reply. A different execution mode or fixture is not a
   substitute for the operation being claimed.
3. Busy suppression is observed. Exercise native pending-permission waits,
   unknown delivery and a supported/manual fallback while keeping correlation.
   Qualify actual Codex queue pickup and the native callback result shape. Do
   not claim queue admission is a response.
4. End the coordinator turn and observe the real finite watcher; verify the
   single overdue-ask escalation, lease expiry, watcher death/unavailable status,
   pause, stale revision refusal, human takeover/handback and scoped stop.
5. Resume one exact handoff with its existing session, then close with an
   unresolved obligation and named owner. Manually notify dependents if required.
   Preview/apply cleanup and verify protected hashes and installation usability.
6. For dot, use the selected configured recipient transport and notifier;
    verify one explicit
   source request and correlated own-source read per claimed source adapter.

Cross-machine automation, automatic Codex lifecycle control, automatic human-UI
intervention detection, native queue draining and evidence archive/pruning are
not claimed. Manual qualification steps remain manual until observed evidence
supports a narrower automated capability.
