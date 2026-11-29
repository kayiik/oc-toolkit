# These are local operator/coordination records, not native caller attestation.
function Invoke-CoordLaneControl {
    param([string]$Operation,[string]$RoleName,[string]$Reason,[string]$EvidencePath,[int]$ExpectedRevision=-1,[string]$Recipient='')
    $config=Read-Config
    $control=Get-CoordControl $script:StateDir $config $RoleName
    if($Operation -eq 'lane-control'){return $control}
    if(Get-CoordProperty $control 'closed' $false){throw 'This lane closure is durable. Reopening/remapping requires a separately reviewed setup; no implicit resume is allowed.'}
    if(-not $Reason){throw '-Note is required for an ownership/control change.'}
    if(($control.revision -gt 0 -and $ExpectedRevision -ne $control.revision) -or ($ExpectedRevision -ge 0 -and $ExpectedRevision -ne $control.revision)){throw 'Stale control transition; inspect lane-control and preserve the current owner.'}
    $evidence=$null
    $closure=$null
    switch($Operation){
        'lane-pause' {$control.paused=$true}
        'lane-takeover' {$control.owner='human';$control.paused=$true}
        'lane-return' {$evidence=Get-CoordEvidence $EvidencePath;$control.owner='automation';$control.paused=$true}
        'lane-resume' {if($control.owner -ne 'automation'){throw 'Human control requires an evidence-backed lane-return before resume.'};$control.paused=$false}
        'lane-close' {
            $evidence=Get-CoordEvidence $EvidencePath;$outcomes=@()
            foreach($file in @(Get-ChildItem -LiteralPath (Join-Path $script:StateDir 'assignments') -Filter '*.json' -File -ErrorAction SilentlyContinue)){
                $existing=Read-Assignment $file.BaseName
                if($RoleName -ceq 'coordinator' -or [string]$existing.lane -ceq $RoleName){$outcomes+=@{taskId=[string]$existing.taskId;status=[string]$existing.status;result=(Get-CoordProperty $existing 'report' $null);obligations=@(Get-CoordOpenObligations $existing);finalReport=if(Get-CoordProperty $existing 'report' $null){'supplied'}else{'missing; not fabricated'}}}
            }
            $unfinished=@($outcomes|Where-Object {$_.status -notin @('closed','accepted') -or @($_.obligations).Count})
            $nextOwner=$null
            if($unfinished.Count){if(-not $Recipient -or $Recipient -ceq $RoleName){throw 'Unfinished lane work requires another exact -ToLane next owner.'};$next=Get-CoordRoleRoute $config $Recipient;$nextOwner=@{role=$Recipient;sessionId=[string]$next.sessionId;directory=[IO.Path]::GetFullPath([string]$next.directory)}}
            $closure=@{outcomes=$outcomes;nextOwner=$nextOwner;evidence=$evidence;dependentNotifications='manual required where obligations remain; no automatic notification is claimed';nativeSessionDeleted=$false}
            Set-ObjectProperty $control 'closed' $true;Set-ObjectProperty $control 'closure' $closure
            $control.owner='released';$control.paused=$true
        }
        default {throw 'Unsupported control operation.'}
    }
    $now=[DateTimeOffset]::UtcNow.ToString('o')
    $control.revision=[int]$control.revision+1
    $route=Get-CoordRoleRoute $config $RoleName
    $control.route=@{sessionId=[string]$route.sessionId;directory=[IO.Path]::GetFullPath([string]$route.directory)}
    $control.history=@($control.history)+@(@{at=$now;operation=$Operation;revision=$control.revision;owner=$control.owner;paused=$control.paused;reason=$Reason;evidence=$evidence;actor='explicit local operator action'})
    $path=Join-Path $script:StateDir "controls/$RoleName.json";Assert-CoordUnlinkedPath $path;Write-JsonAtomic $path $control
    $stopped=@()
    foreach($file in @(Get-ChildItem -LiteralPath (Join-Path $script:StateDir 'assignments') -Filter '*.json' -File -ErrorAction SilentlyContinue)){
        $task=Read-Assignment $file.BaseName
        if($RoleName -ceq 'coordinator' -or [string]$task.lane -ceq $RoleName){$stop=Stop-AssignmentSupervision $task.taskId;$stopped+=@{taskId=[string]$task.taskId;stopped=$stop.stopped;error=$stop.error}}
    }
    @{role=$RoleName;owner=$control.owner;paused=$control.paused;closed=[bool](Get-CoordProperty $control 'closed' $false);revision=$control.revision;supervision=$stopped;nativeExecutionStopped=$false;automaticInterventionDetection='unsupported; explicit takeover required';supervisionRestarted=$false;closure=$closure}
}

function Invoke-CoordTaskAction {
    param([string]$Operation,[string]$Id,[string]$Actor,[string]$Recipient,[string]$QuestionId,[string]$Body,[string]$Reason,[string]$EvidencePath,[string]$DueAt,[int]$SourceRevision=-1,[int]$TargetRevision=-1,[switch]$ExecutionReleased)
    $task=Read-Assignment $Id
    $config=Read-Config
    $null=Get-CoordRoleRoute $config $Actor
    $null=Assert-CoordControl $script:StateDir $config $Actor $SourceRevision
    $now=[DateTimeOffset]::UtcNow.ToString('o')
    $questions=@(Get-CoordProperty $task 'questions' @())
    $open=@($questions|Where-Object state -eq 'open')
    if($Operation -eq 'handoff-accept'){
        if($task.status -ne 'handoff-ready' -or -not $task.PSObject.Properties['handoff']){throw 'An exact staged handoff is required.'}
        if($Actor -cne [string]$task.handoff.recipient.lane){throw 'Only the named successor role can acknowledge this handoff.'}
        $route=Get-CoordRoleRoute $config $Actor
        if([string]$route.sessionId -cne [string]$task.handoff.recipient.sessionId -or [IO.Path]::GetFullPath([string]$route.directory) -cne [string]$task.handoff.recipient.directory){throw 'Successor mapping changed; no silent remap is allowed.'}
        if(-not $ExecutionReleased -or -not $Reason){throw 'Explicit -ExecutionReleased and -Note must record the operator-confirmed native-work release; no native interrupt is implied.'}
        if(Get-CoordProperty $task.handoff 'acceptance' $null){throw 'This handoff acceptance is already durable.'}
        Set-ObjectProperty $task.handoff 'acceptance' @{at=$now;role=$Actor;ownershipRevision=(Get-CoordControl $script:StateDir $config $Actor).revision;evidence=(Get-CoordEvidence $EvidencePath);reason=$Reason;executionRelease='operator-confirmed; not natively attested';nativeExecutionStopped=$false}
        Write-JsonAtomic (Get-AssignmentPath $Id) $task
        return @{taskId=$Id;status='handoff-ready';recipientAcknowledgment='local operator evidence';nativeExecutionStopped=$false;successorDispatched=$false}
    }
    if([string]$task.status -in @('closed','stopped','handoff-ready','accepted') -and $Operation -ne 'task-answer'){throw 'This task is terminal or handed off; no dialogue or implicit restart is allowed.'}
    $taskControl=Get-CoordControl $script:StateDir $config ([string]$task.lane)
    if(($taskControl.paused -or $taskControl.owner -ne 'automation') -and $Operation -notin @('task-pause','task-answer')){throw 'The task lane is paused or human-controlled; dependent automation is suspended.'}
    if($Operation -notin @('task-answer') -and $Actor -cne 'coordinator' -and $Actor -cne [string]$task.lane){throw 'This role does not own the task or its acceptance.'}
    if($Operation -eq 'task-ack'){
        if($Actor -cne [string]$task.lane -or [string]::IsNullOrWhiteSpace($Body) -or $Body.Length -gt 1200 -or (Get-CoordProperty $task 'report' $null)){throw 'The assigned lane must give one short substantive acknowledgment or question; a result already acknowledges the assignment.'}
        if(Get-CoordProperty $task 'acknowledgment' $null){throw 'Acknowledgment is already recorded; do not acknowledge an acknowledgment.'}
        Set-ObjectProperty $task 'acknowledgment' @{at=$now;role=$Actor;text=$Body;provenance='local supplied acknowledgment; native caller not attested'}
        Write-JsonAtomic (Get-AssignmentPath $Id) $task
        return @{taskId=$Id;acknowledgmentRecorded=$true;transportAcceptedIsAcknowledgment=$false;notificationSent=$false}
    }
    if($Operation -eq 'task-pause'){
        if($task.status -notin @('active','waiting-answer') -or -not $Reason){throw 'Pause requires active/waiting-answer work and a reason.'}
        Set-ObjectProperty $task 'pause' @{at=$now;previousStatus=[string]$task.status;reason=$Reason;nativeExecutionStopped=$false}
        $task.status='paused';$task.updatedAt=$now;Write-JsonAtomic (Get-AssignmentPath $Id) $task
        $stop=Stop-AssignmentSupervision $Id
        return @{taskId=$Id;status='paused';supervisionStopped=$stop.stopped;supervisionError=$stop.error;nativeExecutionStopped=$false}
    }
    if($Operation -eq 'task-resume'){
        if($task.status -notin @('paused','waiting-answer','blocked') -or -not $Reason -or $task.dispatchState -notin @('accepted','accepted-reconciled')){throw 'Resume requires accepted paused/waiting/blocked work and a reason.'}
        if(@(Get-CoordOpenObligations $task).Count){throw 'The exact unanswered obligation still blocks this step. Record its answer or an owner disposition first.'}
        if(Get-CoordProperty $task 'report' $null){throw 'A submitted result needs review or a new bounded assignment.'}
        if($Actor -cne [string]$task.lane){$null=Assert-CoordControl $script:StateDir $config ([string]$task.lane) $TargetRevision}
        $task.status='active';$task.updatedAt=$now;$task.note=$Reason;Write-JsonAtomic (Get-AssignmentPath $Id) $task
        return @{taskId=$Id;status='active';supervisionRestarted=$false;nativeTurnStarted=$false}
    }
    if($Operation -eq 'task-accept'){
        if($Actor -cne 'coordinator' -or $task.status -ne 'done' -or -not (Get-CoordProperty $task 'report' $null) -or -not $Reason){throw 'Acceptance requires the coordinator, a submitted done report and an explicit review reason.'}
        if(@(Get-CoordOpenObligations $task).Count){throw 'Unanswered obligations require a recorded owner waiver or answer before acceptance.'}
        Set-ObjectProperty $task 'acceptanceReview' @{at=$now;role=$Actor;evidence=(Get-CoordEvidence $EvidencePath);reason=$Reason;resultEvidence=(Get-CoordProperty $task.report 'evidence' $null);provenance='explicit supplied review; not automatic test certification'}
        $task.status='accepted';$task.updatedAt=$now;$task.terminalAt=$now;Write-JsonAtomic (Get-AssignmentPath $Id) $task
        $stop=Stop-AssignmentSupervision $Id
        return @{taskId=$Id;status='accepted';supervisionStopped=$stop.stopped;supervisionError=$stop.error;nativeIdleIsAcceptance=$false}
    }
    Assert-TaskId $QuestionId
    $matching=@($questions|Where-Object {[string]$_.questionId -ceq $QuestionId})
    if($Operation -eq 'task-waive'){
        $inherited=@(Get-CoordOpenObligations $task|Where-Object {$_.kind -eq 'inherited-question' -and $_.questionId -ceq $QuestionId})
        if($Actor -ceq 'coordinator' -and $inherited.Count -eq 1 -and $Reason){
            $owner=Get-CoordRoleRoute $config $Recipient
            $disposition=@{at=$now;questionId=$QuestionId;originTaskId=[string]$inherited[0].taskId;reason=$Reason;evidence=(Get-CoordEvidence $EvidencePath);nextOwner=@{role=$Recipient;sessionId=[string]$owner.sessionId;directory=[IO.Path]::GetFullPath([string]$owner.directory)};mode='explicit manual inherited-obligation disposition'}
            Set-ObjectProperty $task 'inheritedDispositions' (@(Get-CoordProperty $task 'inheritedDispositions' @())+@($disposition))
            Write-JsonAtomic (Get-AssignmentPath $Id) $task
            return @{taskId=$Id;questionId=$QuestionId;state='disposition-recorded';obligationRetained=$true;taskResumed=$false}
        }
        if($Actor -cne 'coordinator' -or $matching.Count -ne 1 -or $matching[0].state -ne 'open' -or -not $Reason){throw 'A coordinator waiver requires the exact unanswered question and a reason.'}
        $owner=Get-CoordRoleRoute $config $Recipient
        $matching[0].state='waived';Set-ObjectProperty $matching[0] 'waiver' @{at=$now;reason=$Reason;evidence=(Get-CoordEvidence $EvidencePath);nextOwner=@{role=$Recipient;sessionId=[string]$owner.sessionId;directory=[IO.Path]::GetFullPath([string]$owner.directory)}}
        Write-JsonAtomic (Get-AssignmentPath $Id) $task
        return @{taskId=$Id;questionId=$QuestionId;state='waived';taskResumed=$false;obligationRetained=$true}
    }
    if($task.status -eq 'paused' -and $Operation -ne 'task-answer'){throw 'Task automation is paused; resume requires explicit reconciliation first.'}
    if([string]::IsNullOrWhiteSpace($Body) -or $Body.Length -gt 4000){throw 'Use one substantive body of 1-4000 characters.'}
    if($Operation -eq 'task-ask'){
        $destination=Get-CoordRoleRoute $config $Recipient
        Assert-CoordUnambiguousRoleRoute $config $Recipient
        Assert-CoordAskEdge $config $Actor $Recipient
        $sourceControl=Assert-CoordControl $script:StateDir $config $Actor $SourceRevision
        $targetControl=Assert-CoordControl $script:StateDir $config $Recipient $TargetRevision
        if([string]::IsNullOrWhiteSpace($Reason) -or [string]::IsNullOrWhiteSpace($DueAt)){throw 'A tracked ask requires -Note explaining the dependency and an explicit -DueAt.'}
        $due=[DateTimeOffset]::Parse($DueAt).ToString('o')
        $evidence=if($EvidencePath){Get-CoordEvidence $EvidencePath}else{$null}
        $identity=[ordered]@{questionId=$QuestionId;taskId=$Id;from=$Actor;to=$Recipient;text=$Body;reason=$Reason;dueAt=$due;evidencePath=if($evidence){$evidence.path}else{''};evidenceSha256=if($evidence){$evidence.sha256}else{''}}
        $hash=[Convert]::ToHexString([Security.Cryptography.SHA256]::HashData([Text.Encoding]::UTF8.GetBytes(($identity|ConvertTo-Json -Depth 10 -Compress))))
        if($matching.Count){if($matching.Count -ne 1 -or $matching[0].requestHash -cne $hash){throw 'Question ID was reused for another request.'};return @{taskId=$Id;questionId=$QuestionId;state=$matching[0].state;dispatchState=$matching[0].dispatchState;repeated=$true;resent=$false}}
        if($task.status -ne 'active' -or $open.Count){throw 'Resolve the current blocked step before opening another tracked ask.'}
        $source=Get-CoordRoleRoute $config $Actor
        $receipt=Join-Path $script:StateDir ("dispatch/ask-$Id-$QuestionId-"+[guid]::NewGuid().ToString('N')+'.json')
        $question=[pscustomobject]@{questionId=$QuestionId;taskId=$Id;from=$Actor;to=$Recipient;text=$Body;reason=$Reason;dueAt=$due;evidence=$evidence;requestHash=$hash;state='open';createdAt=$now;receipt=$receipt;dispatchState='pending';sourceRevision=$sourceControl.revision;targetRevision=$targetControl.revision;fromRoute=@{sessionId=[string]$source.sessionId;directory=[IO.Path]::GetFullPath([string]$source.directory)};toRoute=@{sessionId=[string]$destination.sessionId;directory=[IO.Path]::GetFullPath([string]$destination.directory)}}
        Set-ObjectProperty $task 'questions' (@($questions)+@($question));$task.status='waiting-answer';$task.updatedAt=$now
        Write-JsonAtomic (Get-AssignmentPath $Id) $task
        $replyCommand='pwsh -NoProfile -File '+(Quote-PowerShellLiteral $script:CoordEntry)+' task-answer -Root '+(Quote-PowerShellLiteral $script:Root)+' -TaskId '+(Quote-PowerShellLiteral $Id)+' -From '+(Quote-PowerShellLiteral $Recipient)+' -QuestionId '+(Quote-PowerShellLiteral $QuestionId)+' -SourceRevision '+[string]$targetControl.revision+' -TargetRevision '+[string]$sourceControl.revision+" -Text '<answer>'"
        $message="[coord question task=$Id question_id=$QuestionId from=$Actor to=$Recipient]`n$Body`nblocks: $Reason`ndue: $due`nreply: $replyCommand`nThe reply hint retains this ask's captured ownership revisions; no scope or ownership change is granted."
        $sent=Send-Message $config $destination.sessionId $destination.directory $message $false $receipt '' '' $null -SourceRole $Actor -ExpectedSourceRevision $SourceRevision -ExpectedTargetRevision $TargetRevision
        $question.dispatchState=[string]$sent.state;Write-JsonAtomic (Get-AssignmentPath $Id) $task
        return @{taskId=$Id;questionId=$QuestionId;state='open';dispatchState=[string]$sent.state;dependentStepBlocked=$true;recipientAcknowledgment=$false;resent=$false}
    }
    if($Operation -ne 'task-answer' -or $matching.Count -ne 1){throw 'Use the exact existing question ID and a supported dialogue action.'}
    $question=$matching[0]
    if($Actor -cne [string]$question.to){throw 'An answer must come from the exact question recipient role.'}
    $target=Get-CoordRoleRoute $config ([string]$question.from)
    $source=Get-CoordRoleRoute $config $Actor
    if([string]$source.sessionId -cne [string]$question.toRoute.sessionId -or [IO.Path]::GetFullPath([string]$source.directory) -cne [string]$question.toRoute.directory){throw 'Question recipient mapping changed; no new caller identity is invented for an answer.'}
    $canDispatch=$task.status -notin @('paused','closed','stopped','handoff-ready','accepted') -and -not $taskControl.paused -and $taskControl.owner -eq 'automation' -and [string]$target.sessionId -ceq [string]$question.fromRoute.sessionId -and [IO.Path]::GetFullPath([string]$target.directory) -ceq [string]$question.fromRoute.directory
    if($canDispatch){try{Assert-CoordUnambiguousRoleRoute $config ([string]$question.from);$null=Assert-CoordControl $script:StateDir $config ([string]$question.from) $TargetRevision}catch{$canDispatch=$false}}
    if(Get-CoordProperty $question 'answer' $null){if([string]$question.answer.text -cne $Body){throw 'A different answer is already durable.'};return @{taskId=$Id;questionId=$QuestionId;state=$question.state;dispatchState=$question.answer.dispatchState;repeated=$true;resent=$false}}
    if($question.state -ne 'open'){throw 'This question already has a recorded disposition.'}
    $receipt=Join-Path $script:StateDir ("dispatch/answer-$Id-$QuestionId-"+[guid]::NewGuid().ToString('N')+'.json')
    Set-ObjectProperty $question 'answer' ([pscustomobject]@{at=$now;role=$Actor;text=$Body;replyTo=$QuestionId;taskId=$Id;evidence=if($EvidencePath){Get-CoordEvidence $EvidencePath}else{$null};receipt=if($canDispatch){$receipt}else{$null};dispatchState=if($canDispatch){'pending'}else{'available-local-manual'};provenance='local supplied answer; native caller not attested'})
    $question.state='answered';Write-JsonAtomic (Get-AssignmentPath $Id) $task
    if(-not $canDispatch){return @{taskId=$Id;questionId=$QuestionId;replyTo=$QuestionId;state='answered';dispatchState='available-local-manual';nativeDeliveryAttempted=$false;taskResumed=$false;detail='Source is paused, terminal, remapped, ambiguous or at another ownership revision. Read the exact local answer; no native queue or automatic relay is claimed.'}}
    $sent=Send-Message $config $target.sessionId $target.directory "[coord answer task=$Id reply_to=$QuestionId from=$Actor]`n$Body" $false $receipt '' '' $null -SourceRole $Actor -ExpectedSourceRevision $SourceRevision -ExpectedTargetRevision $TargetRevision
    $question.answer.dispatchState=[string]$sent.state;Write-JsonAtomic (Get-AssignmentPath $Id) $task
    @{taskId=$Id;questionId=$QuestionId;replyTo=$QuestionId;state='answered';dispatchState=[string]$sent.state;taskResumed=$false;resent=$false}
}
