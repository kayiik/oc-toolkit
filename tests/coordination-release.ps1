Set-StrictMode -Version Latest
$ErrorActionPreference='Stop'
$root=Split-Path -Parent $PSScriptRoot;$coord=Join-Path $root 'bin/coord.ps1';$supervisor=Join-Path $root 'bin/supervise.ps1'
$temp=Join-Path ([IO.Path]::GetTempPath()) ('coord-release-'+[guid]::NewGuid().ToString('N')+" owner's work");[IO.Directory]::CreateDirectory($temp)|Out-Null
$probe=[Net.Sockets.TcpListener]::new([Net.IPAddress]::Loopback,0);$probe.Start();$port=([Net.IPEndPoint]$probe.LocalEndpoint).Port;$probe.Stop()
$env:COORD_TEST_PASSWORD='test-only';$checks=0;$server=$null
function Check([bool]$Value,[string]$Name){if(-not $Value){throw "FAIL $Name"};$script:checks++;"PASS $Name"}
function Save($Path,$Value){[IO.File]::WriteAllText($Path,($Value|ConvertTo-Json -Depth 40),[Text.UTF8Encoding]::new($false))}
function Task([string]$Id){Get-Content -Raw -LiteralPath (Join-Path $temp ".coordination/assignments/$Id.json")|ConvertFrom-Json -Depth 40 -DateKind String}
function Posts([string]$Session){(Invoke-RestMethod "$base/test/post-count?session=$Session" -NoProxy).count}
function New-Task([string]$Id,[string]$Lane='worker',[switch]$Watch,[int]$Revision=0,[string]$Predecessor=''){
    $claim=if($Predecessor){@()}else{@((Join-Path $temp "$Id-owned.txt"))}
    & $coord assign -Root $temp -Lane $Lane -TaskId $Id -Role fixture -Ownership 'one fixture file' -Outcome verified -Acceptance 'local assertions' -Summary 'exact fixture step' -DetailPath $brief -Step 'inspect retry evidence' -PlanRef $brief -FileRef @($brief) -OwnedFile $claim -DependsOn @('fixture prerequisite') -SourceRevision 0 -TargetRevision $Revision -NoSupervision:(-not $Watch) -PredecessorTaskId $Predecessor|ConvertFrom-Json
}
function Arm([string]$Id,[int]$Revision=0){& $supervisor arm -Root $temp -Assignment $Id -ExpiresAt ([DateTimeOffset]::UtcNow.AddHours(1).ToString('o')) -MaxWakes 2 -SourceRevision 0 -TargetRevision $Revision|Out-Null}
function Native-Hint([string]$Session,[string]$Pattern){
    $headers=@{Authorization='Basic '+[Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes('mock-user:test-only'))}
    $messages=Invoke-RestMethod ($base+'/api/session/'+$Session+'/message?directory='+[uri]::EscapeDataString($temp)) -Headers $headers -NoProxy
    $lines=@($messages|Where-Object {$null -ne $_ -and $_.PSObject.Properties['parts']}|ForEach-Object {$_.parts|Where-Object type -eq text|ForEach-Object {([string]$_.text) -split "`n"}})
    $line=@($lines|Where-Object {$_ -match $Pattern}|Select-Object -Last 1)
    if($line.Count -ne 1){throw 'Expected one generated native hint.'}
    [regex]::Replace([string]$line[0],$Pattern,'',1)
}
function Invoke-FixtureHint([string]$Hint,[string]$ExpectedAction,$Replacements){
    # Parse the generated public command as data. Never eval native/tool text.
    $tokens=$null;$errors=$null;$ast=[Management.Automation.Language.Parser]::ParseInput($Hint,[ref]$tokens,[ref]$errors)
    if($errors.Count -or $ast.EndBlock.Statements.Count -ne 1 -or $ast.EndBlock.Statements[0] -isnot [Management.Automation.Language.PipelineAst] -or $ast.EndBlock.Statements[0].PipelineElements.Count -ne 1){throw 'Unsupported hint grammar.'}
    $command=$ast.EndBlock.Statements[0].PipelineElements[0]
    if($command -isnot [Management.Automation.Language.CommandAst] -or $command.Redirections.Count){throw 'Unsupported hint command.'}
    $arguments=@();foreach($element in $command.CommandElements){
        if($element -is [Management.Automation.Language.StringConstantExpressionAst]){$arguments+=[string]$element.Value}
        elseif($element -is [Management.Automation.Language.CommandParameterAst] -and $null -eq $element.Argument){$arguments+='-'+$element.ParameterName}
        elseif($element -is [Management.Automation.Language.ConstantExpressionAst] -and $element.Value -is [int]){$arguments+=[string]$element.Value}
        else{throw 'Hint contains executable syntax instead of literal arguments.'}
    }
    if($arguments.Count -lt 5 -or $arguments[0] -cne 'pwsh' -or $arguments[1] -cne '-NoProfile' -or $arguments[2] -cne '-File' -or [IO.Path]::GetFullPath($arguments[3]) -cne [IO.Path]::GetFullPath($coord) -or $arguments[4] -cne $ExpectedAction){throw 'Hint escaped the exact fixture entry point/action.'}
    for($i=5;$i -lt $arguments.Count;$i++){
        if($Replacements.ContainsKey($arguments[$i])){$arguments[$i]=[string]$Replacements[$arguments[$i]]}
        elseif($arguments[$i].StartsWith('<')){throw 'Unresolved hint placeholder.'}
    }
    $rootIndex=[Array]::IndexOf($arguments,'-Root');$taskIndex=[Array]::IndexOf($arguments,'-TaskId')
    if($rootIndex -lt 0 -or $arguments[$rootIndex+1] -cne $temp -or $taskIndex -lt 0 -or $arguments[$taskIndex+1] -cne 'hint-epoch'){throw 'Hint escaped its exact fixture task/root.'}
    $start=[Diagnostics.ProcessStartInfo]::new();$start.FileName=(Get-Command pwsh).Source;$start.UseShellExecute=$false;$start.CreateNoWindow=$true;$start.RedirectStandardOutput=$true;$start.RedirectStandardError=$true
    foreach($argument in $arguments[1..($arguments.Count-1)]){$start.ArgumentList.Add($argument)}
    $process=[Diagnostics.Process]::Start($start)
    if(-not $process.WaitForExit(15000)){$process.Kill();throw 'Fixture hint process timed out.'}
    $output=$process.StandardOutput.ReadToEnd();$errorOutput=$process.StandardError.ReadToEnd()
    if($process.ExitCode -ne 0){throw ('Generated hint failed: '+$errorOutput)}
    $output|ConvertFrom-Json
}
try{
    $psi=[Diagnostics.ProcessStartInfo]::new();$psi.FileName=(Get-Command pwsh).Source;$psi.UseShellExecute=$true;$psi.WindowStyle=[Diagnostics.ProcessWindowStyle]::Hidden
    foreach($arg in @('-NoProfile','-File',(Join-Path $PSScriptRoot 'mock-server.ps1'),'-Port',"$port",'-FreshDirectory',$temp,'-FreshPeerSession','ses_fixturepeer0003','-IntentRoot',$temp)){$psi.ArgumentList.Add($arg)}
    $server=[Diagnostics.Process]::Start($psi);$base="http://127.0.0.1:$port";$ready=$false
    for($i=0;$i -lt 40;$i++){try{$null=Invoke-RestMethod "$base/health" -NoProxy -TimeoutSec 1;$ready=$true;break}catch{Start-Sleep -Milliseconds 100}}
    if(-not $ready){throw 'Fixture server unavailable'}
    $null=& $coord init -Root $temp -CoordinatorSession ses_fixturecoord0001 -CoordinatorDirectory $temp -Server $base -ServerUsername mock-user -PasswordEnv COORD_TEST_PASSWORD
    $null=& $coord adopt -Root $temp -Lane worker -Role implementer -Directory $temp -Session ses_fixtureworker0002
    $null=& $coord adopt -Root $temp -Lane reviewer -Role reviewer -Directory $temp -Session ses_fixturepeer0003
    $brief=Join-Path $temp 'plan-and-evidence.md';[IO.File]::WriteAllText($brief,'fixture plan, changed-file and evidence review')
    $configPath=Join-Path $temp '.coordination/config.json'
    $reserved=$false;try{$null=& $coord adopt -Root $temp -Lane coordinator -Role fixture -Directory $temp -Session ses_fixturepeer0003}catch{$reserved=$true}
    Check $reserved 'reserved coordinator role cannot be adopted as a lane'
    $originalConfig=Get-Content -Raw -LiteralPath $configPath
    try {
        $bad=$originalConfig|ConvertFrom-Json -Depth 25;$bad.lanes[0].name='coordinator';Save $configPath $bad
        $badName=$false;try{$null=& $coord status -Root $temp}catch{$badName=$true}
        Check $badName 'an existing config with a reserved lane name fails closed'
        $bad=$originalConfig|ConvertFrom-Json -Depth 25;$bad.lanes[0].sessionId=$bad.coordinator.sessionId;$bad.lanes[0].directory=$bad.coordinator.directory;Save $configPath $bad
        $badRoute=$false;try{$null=& $coord send-session -Root $temp -From reviewer -Session ses_fixturecoord0001 -Directory $temp -Text denied}catch{$badRoute=$true}
        Check $badRoute 'an ambiguous lane/coordinator destination fails closed before sending'
    } finally { [IO.File]::WriteAllText($configPath,$originalConfig,[Text.UTF8Encoding]::new($false)) }
    $assigned=New-Task dialogue
    $goodConfig=Get-Content -Raw -LiteralPath $configPath
    try {
        $aliased=$goodConfig|ConvertFrom-Json -Depth 25;$aliased.coordinator.sessionId=$aliased.lanes[1].sessionId;$aliased.coordinator.directory=$aliased.lanes[1].directory;Save $configPath $aliased
        $ambiguousAsk=$false;try{$null=& $coord task-ask -Root $temp -TaskId dialogue -From worker -ToLane coordinator -QuestionId ambiguous -Text question -Note dependency -DueAt ([DateTimeOffset]::UtcNow.AddMinutes(10).ToString('o'))}catch{$ambiguousAsk=$true}
        Check ($ambiguousAsk -and -not (Task dialogue).PSObject.Properties['questions']) 'an aliased coordinator destination refuses a tracked question before mutation'
    } finally { [IO.File]::WriteAllText($configPath,$goodConfig,[Text.UTF8Encoding]::new($false)) }
    $scopeConflict=$false;try{$null=& $coord assign -Root $temp -Lane reviewer -TaskId conflicting-files -Role fixture -Ownership exact -Outcome tested -Acceptance pass -Summary scope -DetailPath $brief -OwnedFile @((Task dialogue).context.ownedFiles) -NoSupervision}catch{$scopeConflict=$true}
    Check ($scopeConflict -and -not(Test-Path -LiteralPath (Join-Path $temp '.coordination/assignments/conflicting-files.json'))) 'conflicting exact declared file ownership is refused before intent or dispatch'
    Check (-not (Task dialogue).PSObject.Properties['acknowledgment'] -and (Task dialogue).status -eq 'active') 'transport admission does not fabricate acknowledgment or result acceptance'
    $blankAck=$false;try{$null=& $coord task-ack -Root $temp -TaskId dialogue -From worker -Text " `t "}catch{$blankAck=$true}
    Check ($blankAck -and -not (Task dialogue).PSObject.Properties['acknowledgment']) 'whitespace cannot count as a substantive acknowledgment'
    $ack=& $coord task-ack -Root $temp -TaskId dialogue -From worker -Text 'I understand the exact fixture scope'|ConvertFrom-Json
    $ackAgain=$false;try{$null=& $coord task-ack -Root $temp -TaskId dialogue -From worker -Text again}catch{$ackAgain=$true}
    Check ($ack.acknowledgmentRecorded -and -not $ack.notificationSent -and $ackAgain) 'one substantive acknowledgment is recorded without ack-of-ack messaging'
    $due=[DateTimeOffset]::UtcNow.AddMinutes(10).ToString('o');$before=Posts ses_fixturepeer0003
    $peerDenied=$false;try{$null=& $coord send-session -Root $temp -From worker -Session ses_fixturepeer0003 -Directory $temp -Text denied}catch{$peerDenied=$true}
    Check ($peerDenied -and (Posts ses_fixturepeer0003) -eq $before) 'generic lane-to-lane send requires an explicit directed peer edge'
    $namedDenied=$false;try{$null=& $coord send -Root $temp -From worker -Lane reviewer -Text denied}catch{$namedDenied=$true}
    Check ($namedDenied -and (Posts ses_fixturepeer0003) -eq $before) 'named lane send applies the same directed peer rule'
    $unknownDenied=$false;try{$null=& $coord send-session -Root $temp -From worker -Session ses_unknownfixture -Directory $temp -Text denied}catch{$unknownDenied=$true}
    Check $unknownDenied 'lane send refuses an unregistered target'
    $denied=$false;try{$null=& $coord task-ask -Root $temp -TaskId dialogue -From worker -ToLane reviewer -QuestionId question-one -Text 'Which evidence is needed?' -Note dependency -DueAt $due}catch{$denied=$true}
    Check ($denied -and (Posts ses_fixturepeer0003) -eq $before -and -not (Task dialogue).PSObject.Properties['questions']) 'unconfigured directed peer ask refuses before transport and task mutation'
    $config=Get-Content -Raw -LiteralPath $configPath|ConvertFrom-Json -Depth 25;$config.policy|Add-Member -NotePropertyName peerEdges -NotePropertyValue @(@{from='worker';to='reviewer'});Save $configPath $config
    $null=New-Task ambiguous-answer
    $null=& $coord task-ask -Root $temp -TaskId ambiguous-answer -From worker -ToLane reviewer -QuestionId alias-reply -Text question -Note dependency -DueAt $due
    $goodConfig=Get-Content -Raw -LiteralPath $configPath
    try {
        $aliased=$goodConfig|ConvertFrom-Json -Depth 25;$aliased.coordinator.sessionId=$aliased.lanes[0].sessionId;$aliased.coordinator.directory=$aliased.lanes[0].directory;Save $configPath $aliased
        $beforeAnswer=Posts ses_fixtureworker0002
        $localAnswer=& $coord task-answer -Root $temp -TaskId ambiguous-answer -From reviewer -QuestionId alias-reply -Text 'preserved answer'|ConvertFrom-Json
        $repeatAnswer=& $coord task-answer -Root $temp -TaskId ambiguous-answer -From reviewer -QuestionId alias-reply -Text 'preserved answer'|ConvertFrom-Json
        Check ($localAnswer.dispatchState -eq 'available-local-manual' -and $repeatAnswer.repeated -and (Posts ses_fixtureworker0002) -eq $beforeAnswer) 'an ambiguous return retains one local answer without sending'
    } finally { [IO.File]::WriteAllText($configPath,$goodConfig,[Text.UTF8Encoding]::new($false)) }
    $before=Posts ses_fixturepeer0003
    $peerSend=& $coord send-session -Root $temp -From worker -Session ses_fixturepeer0003 -Directory $temp -Text 'permitted peer context'|ConvertFrom-Json
    Check ($peerSend.state -eq 'accepted' -and (Posts ses_fixturepeer0003) -eq ($before+1)) 'configured directed peer send reaches its exact registered route'
    $reverseDenied=$false;try{$null=& $coord send-session -Root $temp -From reviewer -Session ses_fixtureworker0002 -Directory $temp -Text denied}catch{$reverseDenied=$true}
    Check $reverseDenied 'a directed peer edge does not authorize its reverse'
    $return=& $coord send-session -Root $temp -From worker -Session ses_fixturecoord0001 -Directory $temp -Text 'coordinator return'|ConvertFrom-Json
    Check ($return.state -eq 'accepted') 'lane can report to its coordinator without a peer edge'
    $before=Posts ses_fixturepeer0003
    Arm dialogue
    $blankAsk=$false;try{$null=& $coord task-ask -Root $temp -TaskId dialogue -From worker -ToLane reviewer -QuestionId question-one -Text " `t " -Note dependency -DueAt $due}catch{$blankAsk=$true}
    $blankReason=$false;try{$null=& $coord task-ask -Root $temp -TaskId dialogue -From worker -ToLane reviewer -QuestionId question-one -Text question -Note " `t " -DueAt $due}catch{$blankReason=$true}
    Check ($blankAsk -and $blankReason -and (Posts ses_fixturepeer0003) -eq $before -and -not (Task dialogue).PSObject.Properties['questions']) 'whitespace-only questions or dependency reasons cannot create an ask or send a message'
    $ask=& $coord task-ask -Root $temp -TaskId dialogue -From worker -ToLane reviewer -QuestionId question-one -Text 'Which evidence is needed?' -Note dependency -DueAt $due|ConvertFrom-Json
    $repeat=& $coord task-ask -Root $temp -TaskId dialogue -From worker -ToLane reviewer -QuestionId question-one -Text 'Which evidence is needed?' -Note dependency -DueAt $due|ConvertFrom-Json
    Check ($ask.dependentStepBlocked -and (Task dialogue).status -eq 'waiting-answer' -and $repeat.repeated -and (Posts ses_fixturepeer0003) -eq ($before+1)) 'one stable ask persists its dependency and deduplicates without a second send'
    $conflict=$false;try{$null=& $coord task-ask -Root $temp -TaskId dialogue -From worker -ToLane reviewer -QuestionId question-one -Text changed -Note dependency -DueAt $due}catch{$conflict=$true};Check $conflict 'conflicting question identity is rejected'
    $premature=$false;try{$null=& $coord report -Root $temp -TaskId dialogue -Status done -Summary premature -DetailPath $brief}catch{$premature=$true};Check $premature 'a done report cannot bypass an unanswered question'
    $early=& $supervisor once -Root $temp -Assignment dialogue -ForceDue|ConvertFrom-Json
    Check (@($early.woke).Count -eq 0 -and $early.skipped -contains 'waiting_for_question_deadline') 'unanswered ask does not nudge before its deadline even with ForceDue'
    $task=Task dialogue;$task.questions[0].dueAt=[DateTimeOffset]::UtcNow.AddMinutes(-1).ToString('o');Save $assigned.assignment $task
    $null=Invoke-RestMethod "$base/test/session-state?session=ses_fixturecoord0001&type=busy" -NoProxy
    $busy=& $supervisor once -Root $temp -Assignment dialogue -ForceDue|ConvertFrom-Json
    Check (@($busy.woke).Count -eq 0) 'overdue question escalation respects busy or approval-waiting coordinator'
    $null=Invoke-RestMethod "$base/test/session-state?session=ses_fixturecoord0001&type=idle" -NoProxy
    $escalated=& $supervisor once -Root $temp -Assignment dialogue -ForceDue|ConvertFrom-Json
    $onceMore=& $supervisor once -Root $temp -Assignment dialogue -ForceDue|ConvertFrom-Json
    Check (@($escalated.woke).Count -eq 1 -and $escalated.woke[0] -eq 'coordinator' -and @($onceMore.woke).Count -eq 0 -and $onceMore.skipped -contains 'question_already_escalated') 'one correlated overdue escalation uses the finite owner budget without lane nudges or loops'
    $wakeEvidence=Invoke-RestMethod "$base/test/wake-intent-observations" -NoProxy
    Check (@($wakeEvidence)[0].budgetCount -eq 1 -and @($wakeEvidence)[0].pendingState -eq 'prepared-local' -and @($wakeEvidence)[0].receiptExisted) 'mock observes durable wake intent and consumed finite budget before POST acceptance'
    $resumeBlocked=$false;try{$null=& $coord task-resume -Root $temp -TaskId dialogue -From worker -Note premature}catch{$resumeBlocked=$true};Check $resumeBlocked 'dependent work cannot resume while the exact ask is unanswered'
    $wrong=$false;try{$null=& $coord task-answer -Root $temp -TaskId dialogue -From coordinator -QuestionId question-one -Text wrong}catch{$wrong=$true};Check $wrong 'a role other than the saved recipient cannot answer'
    $replyBefore=Posts ses_fixtureworker0002
    $blankAnswer=$false;try{$null=& $coord task-answer -Root $temp -TaskId dialogue -From reviewer -QuestionId question-one -Text " `t "}catch{$blankAnswer=$true}
    $blankResume=$false;try{$null=& $coord task-resume -Root $temp -TaskId dialogue -From worker -Note premature}catch{$blankResume=$true}
    Check ($blankAnswer -and $blankResume -and (Task dialogue).questions[0].state -eq 'open' -and (Posts ses_fixtureworker0002) -eq $replyBefore) 'whitespace cannot resolve a question, unblock work, or send an answer'
    $answer=& $coord task-answer -Root $temp -TaskId dialogue -From reviewer -QuestionId question-one -Text 'Inspect the fixture assertion and log' -DetailPath $brief|ConvertFrom-Json
    $answerAgain=& $coord task-answer -Root $temp -TaskId dialogue -From reviewer -QuestionId question-one -Text 'Inspect the fixture assertion and log' -DetailPath $brief|ConvertFrom-Json
    Check ($answer.replyTo -eq 'question-one' -and $answerAgain.repeated -and (Posts ses_fixtureworker0002) -eq ($replyBefore+1) -and (Task dialogue).status -eq 'waiting-answer') 'correlated answer persists once without automatic task resume or duplicate dispatch'
    $resumed=& $coord task-resume -Root $temp -TaskId dialogue -From worker -Note 'answer inspected'|ConvertFrom-Json
    Check ($resumed.status -eq 'active' -and -not $resumed.nativeTurnStarted -and -not $resumed.supervisionRestarted) 'explicit answer consumption resumes state without inventing a new turn or watcher'
    $unknown=New-Task unknown-question;$before=Posts ses_fixturepeer0003
    $unknownAsk=& $coord task-ask -Root $temp -TaskId unknown-question -From worker -ToLane reviewer -QuestionId uncertain -Text simulate-unobserved -Note dependency -DueAt $due|ConvertFrom-Json
    $unknownAgain=& $coord task-ask -Root $temp -TaskId unknown-question -From worker -ToLane reviewer -QuestionId uncertain -Text simulate-unobserved -Note dependency -DueAt $due|ConvertFrom-Json
    Check ($unknownAsk.dispatchState -eq 'unknown' -and $unknownAgain.repeated -and (Posts ses_fixturepeer0003) -eq ($before+1)) 'unknown ask delivery remains uncertain and cannot be blindly resent'
    $workerWatch=New-Task controlled -Watch;$peerWatch=New-Task independent -Lane reviewer -Watch
    $passiveTask=New-Task passive-answer
    $null=& $coord task-ask -Root $temp -TaskId passive-answer -From worker -ToLane reviewer -QuestionId paused-source -Text 'Keep answer if source pauses' -Note dependency -DueAt $due
    $paused=& $coord task-pause -Root $temp -TaskId controlled -From coordinator -Note 'task-only pause'|ConvertFrom-Json
    $independent=& $supervisor status -Root $temp -Assignment independent|ConvertFrom-Json
    Check ($paused.status -eq 'paused' -and -not $paused.nativeExecutionStopped -and $independent.watcherRunning) 'task pause stops only its guard and preserves unrelated native work and watcher'
    $null=& $coord task-resume -Root $temp -TaskId controlled -From coordinator -Note 'state reviewed'
    Arm controlled;$null=& $supervisor start -Root $temp -Assignment controlled
    $takeover=& $coord lane-takeover -Root $temp -Lane worker -Note 'human editing'|ConvertFrom-Json
    $independent=& $supervisor status -Root $temp -Assignment independent|ConvertFrom-Json
    Check ($takeover.owner -eq 'human' -and $takeover.paused -and $takeover.revision -eq 1 -and $independent.watcherRunning) 'human takeover advances one role revision and preserves unrelated lane supervision'
    $beforePassive=Posts ses_fixtureworker0002
    $passive=& $coord task-answer -Root $temp -TaskId passive-answer -From reviewer -QuestionId paused-source -Text 'Retained answer for the human owner' -DetailPath $brief|ConvertFrom-Json
    Check ($passive.dispatchState -eq 'available-local-manual' -and -not $passive.nativeDeliveryAttempted -and (Posts ses_fixtureworker0002) -eq $beforePassive -and (Task passive-answer).questions[0].answer.text -eq 'Retained answer for the human owner') 'answer survives sender takeover as local evidence without prompting the human-controlled session'
    $staleSend=$false;try{$null=& $coord send -Root $temp -Lane worker -Text stale -SourceRevision 0 -TargetRevision 0}catch{$staleSend=$true}
    $pausedSource=$false;try{$null=& $coord send-session -Root $temp -From worker -Session ses_fixturecoord0001 -Directory $temp -Text denied -SourceRevision 0 -TargetRevision 0}catch{$pausedSource=$true}
    Check $pausedSource 'a lane-originated direct send respects the lane source control revision'
    $staleReport=$false;try{$null=& $coord report -Root $temp -TaskId controlled -Status done -Summary stale -DetailPath $brief -SourceRevision 0}catch{$staleReport=$true}
    Check ($staleSend -and $staleReport -and (Task controlled).status -eq 'active') 'human control refuses stale automatic sends and terminal state writes'
    $staleStatus=$false;try{$null=& $coord assignment-status -Root $temp -TaskId controlled -Status done -Note stale -SourceRevision 0 -TargetRevision 0}catch{$staleStatus=$true};Check $staleStatus 'legacy direct status writes also respect current human ownership'
    $badReturn=$false;try{$null=& $coord lane-return -Root $temp -Lane worker -Note return -DetailPath $brief -SourceRevision 0}catch{$badReturn=$true};Check $badReturn 'stale handback cannot replace current human ownership'
    $handbackEvidence=Join-Path $temp '.coordination/reports/human-handback.md';[IO.Directory]::CreateDirectory((Split-Path -Parent $handbackEvidence))|Out-Null;[IO.File]::WriteAllText($handbackEvidence,'manual changes and next step evidence')
    $returned=& $coord lane-return -Root $temp -Lane worker -Note 'changed file and next step reviewed' -DetailPath $handbackEvidence -SourceRevision 1|ConvertFrom-Json
    Check ($returned.owner -eq 'automation' -and $returned.paused -and $returned.revision -eq 2 -and -not $returned.supervisionRestarted) 'evidence-backed handback preserves pause and does not restart automation'
    $releaseDenied=$false;try{$null=& $coord evidence-release -Root $temp -DetailPath $handbackEvidence -Note discard -Yes}catch{$releaseDenied=$true};Check $releaseDenied 'human handback evidence referenced by control history cannot be released for cleanup'
    $released=& $coord lane-resume -Root $temp -Lane worker -Note reviewed -SourceRevision 2|ConvertFrom-Json
    $staleAfterReturn=$false;try{$null=& $coord send -Root $temp -Lane worker -Text stale -SourceRevision 0 -TargetRevision 0}catch{$staleAfterReturn=$true};Check ($released.revision -eq 3 -and $staleAfterReturn) 'old automation epoch remains invalid after human handback'
    $fresh=& $coord send -Root $temp -Lane worker -Text 'explicit current epoch' -SourceRevision 0 -TargetRevision 3|ConvertFrom-Json
    Check ($fresh.state -eq 'accepted') 'an explicit current revision can use the existing native route after handback'
    $recordPath=Join-Path $temp '.coordination/supervision/controlled.json';$record=Get-Content -Raw -LiteralPath $recordPath|ConvertFrom-Json -Depth 30;$record.status='armed';Save $recordPath $record
    $staleGuard=& $supervisor once -Root $temp -Assignment controlled -ForceDue|ConvertFrom-Json
    Check ($staleGuard.status -eq 'blocked' -and @($staleGuard.woke).Count -eq 0 -and $staleGuard.skipped -contains 'ownership_control_changed') 'restoring an old watcher record cannot bypass the current ownership revision'
    $result=& $coord report -Root $temp -TaskId controlled -Status done -Summary 'fixture result supplied' -DetailPath $brief -SourceRevision 3 -TargetRevision 0|ConvertFrom-Json
    Check ((Task controlled).status -eq 'done' -and -not (Task controlled).PSObject.Properties['acceptanceReview']) 'result submission remains distinct from reviewed acceptance'
    $selfAccepted=$false;try{$null=& $coord task-accept -Root $temp -TaskId controlled -From worker -Note self -DetailPath $brief -SourceRevision 3}catch{$selfAccepted=$true};Check $selfAccepted 'worker cannot self-certify coordinator acceptance'
    $accepted=& $coord task-accept -Root $temp -TaskId controlled -From coordinator -Note 'criteria checked' -DetailPath $brief|ConvertFrom-Json
    Check ($accepted.status -eq 'accepted' -and (Task controlled).acceptanceReview.evidence.sha256 -ceq (Get-FileHash -LiteralPath $brief).Hash) 'explicit coordinator acceptance preserves hashed review evidence'
    $dead=New-Task dead-watch -Lane reviewer -Watch;$deadRecord=Get-Content -Raw -LiteralPath (Join-Path $temp '.coordination/supervision/dead-watch.json')|ConvertFrom-Json -Depth 30
    $owned=Get-Process -Id ([int]$deadRecord.runnerPid);$owned.Kill();$owned.WaitForExit(5000)|Out-Null
    $deadStatus=& $supervisor status -Root $temp -Assignment dead-watch|ConvertFrom-Json
    Check (-not $deadStatus.watcherRunning -and $deadStatus.operationMode -eq 'supervision-unavailable') 'dead watcher is unavailable rather than advertised as armed automation'
    $manual=New-Task manual-watch -Lane reviewer;Arm manual-watch
    $manualStatus=& $supervisor status -Root $temp -Assignment manual-watch|ConvertFrom-Json
    Check ($manualStatus.operationMode -eq 'manual' -and -not $manualStatus.watcherRunning) 'an armed record without a process is explicitly manual'
    $expiryPath=Join-Path $temp '.coordination/supervision/manual-watch.json';$expired=Get-Content -Raw -LiteralPath $expiryPath|ConvertFrom-Json -Depth 30;$expired.expiresAt=[DateTimeOffset]::UtcNow.AddSeconds(-1).ToString('o');Save $expiryPath $expired
    $expiredCycle=& $supervisor once -Root $temp -Assignment manual-watch -ForceDue|ConvertFrom-Json
    Check ($expiredCycle.status -eq 'exhausted' -and @($expiredCycle.woke).Count -eq 0) 'lease expiry prevents further dispatch even at an idle boundary'
    $orphan=New-Task orphan-wake -Lane reviewer;Arm orphan-wake
    $orphanPath=Join-Path $temp '.coordination/supervision/orphan-wake.json';$orphanRecord=Get-Content -Raw -LiteralPath $orphanPath|ConvertFrom-Json -Depth 30
    $orphanRecord.status='stopped';$orphanRecord.wakeCount=1;$orphanRecord.pendingCoordinator=[pscustomobject]@{state='prepared-local';receipt=(Join-Path $temp '.coordination/dispatch/missing-planned-wake.json');marker='';sentAt=$null;answered=$false;budgetCounted=$true;conditionQuestionId=''};Save $orphanPath $orphanRecord
    $noReplacement=$false;try{Arm orphan-wake}catch{$noReplacement=$_.Exception.Message -match 'saved wake attempt'};Check $noReplacement 'interrupted unanswered wake intent cannot be erased by rearming a replacement guard'
    $drift=New-Task mapping-drift -Lane reviewer;Arm mapping-drift
    $driftTask=Task mapping-drift;$driftTask.laneRoute.sessionId='ses_oldmapping0009';Save $drift.assignment $driftTask
    $driftCycle=& $supervisor once -Root $temp -Assignment mapping-drift -ForceDue|ConvertFrom-Json
    Check ($driftCycle.status -eq 'blocked' -and @($driftCycle.woke).Count -eq 0 -and $driftCycle.lastError -like '*mapping changed*') 'runtime mapping drift suppresses the old task wake instead of targeting a replacement session'
    $handoff=New-Task handoff-source -Revision 3
    $null=& $coord task-ask -Root $temp -TaskId handoff-source -From worker -ToLane reviewer -QuestionId carried-question -Text 'Unfinished dependency' -Note 'carry to next owner' -DueAt $due -SourceRevision 3 -TargetRevision 0
    $null=& $coord assignment-stop -Root $temp -TaskId handoff-source -Note 'manual native release review'
    $null=& $coord assignment-handoff -Root $temp -TaskId handoff-source -ToLane reviewer -Summary 'continue exact recorded step' -DetailPath $brief -Note 'targeted handoff'
    $unaccepted=$false;try{$null=New-Task premature-successor -Lane reviewer -Predecessor handoff-source}catch{$unaccepted=$true};Check $unaccepted 'successor dispatch refuses an unacknowledged handoff'
    $handoffAck=& $coord handoff-accept -Root $temp -TaskId handoff-source -From reviewer -ExecutionReleased -Note 'operator confirmed old native work released' -DetailPath $brief|ConvertFrom-Json
    $successor=New-Task exact-successor -Lane reviewer -Predecessor handoff-source
    $continued=Task exact-successor
    Check ($continued.status -eq 'blocked' -and $continued.predecessor.sourceContext.step -eq 'inspect retry evidence' -and $continued.predecessor.unresolvedQuestions[0].questionId -eq 'carried-question' -and (Task handoff-source).handoff.successorTaskId -eq 'exact-successor') 'targeted successor preserves exact step, mapping and unresolved obligation without broad replan'
    Check ((Task exact-successor).context.ownedFiles[0] -ceq (Task handoff-source).context.ownedFiles[0]) 'accepted targeted successor inherits the exact predecessor write claim'
    $otherClaim=$false;try{$null=New-Task second-successor -Lane reviewer -Predecessor handoff-source}catch{$otherClaim=$true};Check $otherClaim 'a second successor cannot claim an already durable handoff intent'
    $unfinished=$false;try{$null=& $coord report -Root $temp -TaskId exact-successor -Status done -Summary false -DetailPath $brief}catch{$unfinished=$true};Check $unfinished 'inherited unanswered obligations cannot disappear into a done report'
    $null=& $coord task-waive -Root $temp -TaskId exact-successor -From coordinator -QuestionId carried-question -ToLane reviewer -Note 'explicitly retained next-owner obligation' -DetailPath $brief
    $continued=& $coord task-resume -Root $temp -TaskId exact-successor -From reviewer -Note 'handoff dependency inspected'|ConvertFrom-Json
    Check ($continued.status -eq 'active' -and (Task exact-successor).inheritedDispositions[0].originTaskId -eq 'handoff-source') 'explicit inherited-obligation disposition enables only the targeted next step'
    $null=& $coord assignment-stop -Root $temp -TaskId unknown-question -Note 'close with unanswered ask'
    $ownerRequired=$false;try{$null=& $coord assignment-close -Root $temp -TaskId unknown-question -Summary closed -DetailPath $brief -Note closure}catch{$ownerRequired=$true};Check $ownerRequired 'closure cannot lose an unanswered obligation without a named next owner'
    $closed=& $coord assignment-close -Root $temp -TaskId unknown-question -Summary closed -DetailPath $brief -Note closure -ToLane reviewer|ConvertFrom-Json
    Check ($closed.status -eq 'closed' -and (Task unknown-question).closure.nextOwner.role -eq 'reviewer' -and (Task unknown-question).closure.dependentNotifications -like 'manual*') 'closure preserves obligations and discloses manual dependent notifications'
    $laneOwnerRequired=$false;try{$null=& $coord lane-close -Root $temp -Lane reviewer -Note close -DetailPath $brief}catch{$laneOwnerRequired=$true};Check $laneOwnerRequired 'lane closure requires a named owner for unfinished tasks and unanswered obligations'
    $laneClosed=& $coord lane-close -Root $temp -Lane reviewer -Note 'recorded outcomes and remaining owner' -DetailPath $brief -ToLane worker|ConvertFrom-Json
    $closedAdmission=$false;try{$null=New-Task forbidden-new-work -Lane reviewer}catch{$closedAdmission=$true}
    Check ($laneClosed.closed -and $closedAdmission -and -not $laneClosed.nativeExecutionStopped -and @($laneClosed.closure.outcomes).Count -gt 0) 'closed lane withdraws from new assignments while preserving native session and recorded outcomes'
    $closedResume=$false;try{$null=& $coord lane-resume -Root $temp -Lane reviewer -Note accidental -SourceRevision $laneClosed.revision}catch{$closedResume=$true};Check $closedResume 'closed lane cannot silently reopen through resume'
    $null=& $coord lane-pause -Root $temp -Lane coordinator -Note 'fixture controller epoch'
    $null=& $coord lane-resume -Root $temp -Lane coordinator -Note 'fixture controller handback' -SourceRevision 1
    $hintTask=& $coord assign -Root $temp -Lane worker -TaskId hint-epoch -Role fixture -Ownership isolated -Outcome verified -Acceptance assertions -Summary 'exercise actual generated hints' -DetailPath $brief -SourceRevision 2 -TargetRevision 3 -NoSupervision|ConvertFrom-Json
    $ackHint=Native-Hint ses_fixtureworker0002 '^acknowledge: '
    $ackResult=Invoke-FixtureHint $ackHint task-ack @{'<understanding>'='Scope and captured epoch understood'}
    Check ($ackResult.acknowledgmentRecorded -and (Task hint-epoch).controls.coordinatorRevision -eq 2 -and (Task hint-epoch).controls.laneRevision -eq 3) 'generated acknowledgment command runs with captured nonzero revisions in a quoted workspace'
    $askHint=Native-Hint ses_fixtureworker0002 '^question: '
    $askResult=Invoke-FixtureHint $askHint task-ask @{'<unique-question-id>'='hint-question';'<blocking question>'='Can this exact step finish?';'<dependency reason>'='fixture answer needed';'<ISO deadline>'=$due}
    Check ($askResult.dispatchState -eq 'accepted' -and (Task hint-epoch).questions[0].sourceRevision -eq 3 -and (Task hint-epoch).questions[0].targetRevision -eq 2) 'generated ask command keeps worker-to-coordinator revision direction after takeover'
    $replyHint=Native-Hint ses_fixturecoord0001 '^reply: '
    $replyResult=Invoke-FixtureHint $replyHint task-answer @{'<answer>'='The exact fixture evidence is sufficient'}
    Check ($replyResult.dispatchState -eq 'accepted' -and $replyResult.replyTo -eq 'hint-question') 'generated answer command reverses the captured source and target revisions correctly'
    $null=& $coord task-resume -Root $temp -TaskId hint-epoch -From worker -Note 'answer inspected' -SourceRevision 3
    $reportHint=Native-Hint ses_fixtureworker0002 '^(?=pwsh -NoProfile -File .* report -Root )'
    $reportResult=Invoke-FixtureHint $reportHint report @{'<done|blocked|clarification>'='done';'<1-3 lines>'='generated return route verified';'<unique absolute path>'=$brief}
    Check ($reportResult.dispatch.state -eq 'accepted' -and (Task hint-epoch).report.status -eq 'done') 'generated report command reaches the coordinator with the captured return revisions'
    "Coordination release: $checks checks passed (isolated native/API fixtures only)"
}finally{
    foreach($id in @('dialogue','controlled','independent','dead-watch','manual-watch','orphan-wake','mapping-drift')){try{if(Test-Path -LiteralPath (Join-Path $temp ".coordination/supervision/$id.json")){$null=& $supervisor stop -Root $temp -Assignment $id}}catch{}}
    if($server){try{Invoke-RestMethod "http://127.0.0.1:$port/shutdown" -NoProxy -TimeoutSec 2|Out-Null}catch{};if(-not $server.HasExited){$server.Kill();$server.WaitForExit(5000)|Out-Null}}
    $resolved=[IO.Path]::GetFullPath($temp);if(-not $resolved.StartsWith(([IO.Path]::GetFullPath([IO.Path]::GetTempPath())),[StringComparison]::OrdinalIgnoreCase) -or -not(Split-Path -Leaf $resolved).StartsWith('coord-release-')){throw 'Fixture cleanup escaped temp root'}
    Remove-Item -LiteralPath $resolved -Recurse -Force
    Remove-Item Env:COORD_TEST_PASSWORD -ErrorAction SilentlyContinue
}
