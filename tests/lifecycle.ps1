Set-StrictMode -Version Latest
$ErrorActionPreference='Stop'
$root=Split-Path -Parent $PSScriptRoot
$coord=Join-Path $root 'bin/coord.ps1';$supervisor=Join-Path $root 'bin/supervise.ps1'
$temp=Join-Path ([IO.Path]::GetTempPath()) ('coord-lifecycle-'+[guid]::NewGuid().ToString('N'))
[IO.Directory]::CreateDirectory($temp)|Out-Null
$probe=[Net.Sockets.TcpListener]::new([Net.IPAddress]::Loopback,0);$probe.Start();$port=([Net.IPEndPoint]$probe.LocalEndpoint).Port;$probe.Stop()
$env:COORD_TEST_PASSWORD='test-only';$checks=0;$server=$null
function Check([bool]$Value,[string]$Name){if(-not $Value){throw "FAIL $Name"};$script:checks++;"PASS $Name"}
function Save($Path,$Value){[IO.File]::WriteAllText($Path,($Value|ConvertTo-Json -Depth 30),[Text.UTF8Encoding]::new($false))}
function New-Assignment([string]$Id,[switch]$Watch){& $coord assign -Root $temp -Lane worker -TaskId $Id -Role fixture -Ownership fixtures -Outcome tested -Acceptance 'local assertions' -Summary 'fixture only' -DetailPath $brief -NoSupervision:(-not $Watch)|ConvertFrom-Json}
function Read-Task([string]$Id){Get-Content -Raw -LiteralPath (Join-Path $temp ".coordination/assignments/$Id.json")|ConvertFrom-Json -Depth 25 -DateKind String}
function Count-Sends([string]$Needle){(Invoke-RestMethod "$base/test/message-count?session=ses_fixtureworker0002&contains=$([uri]::EscapeDataString($Needle))" -NoProxy).count}
try {
    $psi=[Diagnostics.ProcessStartInfo]::new();$psi.FileName=(Get-Command pwsh).Source;$psi.UseShellExecute=$true;$psi.WindowStyle=[Diagnostics.ProcessWindowStyle]::Hidden
    foreach($arg in @('-NoProfile','-File',(Join-Path $PSScriptRoot 'mock-server.ps1'),'-Port',"$port",'-FreshDirectory',$temp,'-IntentRoot',$temp)){$psi.ArgumentList.Add($arg)}
    $server=[Diagnostics.Process]::Start($psi);$base="http://127.0.0.1:$port"
    $ready=$false;for($i=0;$i -lt 40;$i++){try{$null=Invoke-RestMethod "$base/health" -NoProxy -TimeoutSec 1;$ready=$true;break}catch{Start-Sleep -Milliseconds 100}}
    if(-not $ready){throw 'Fixture did not start'}
    $null=& $coord init -Root $temp -CoordinatorSession ses_fixturecoord0001 -CoordinatorDirectory $temp -Server $base -ServerUsername mock-user -PasswordEnv COORD_TEST_PASSWORD
    $null=& $coord adopt -Root $temp -Lane worker -Role fixture -Directory $temp -Session ses_fixtureworker0002
    $null=& $coord adopt -Root $temp -Lane successor -Role fixture -Directory $temp -Session ses_fixturecoord0001
    $missingStop=$false;try{$null=& $supervisor stop -Root $temp -Assignment missing}catch{$missingStop=$_.Exception.Message -match 'not armed'}
    Check $missingStop 'direct stop refuses nonexistent supervision instead of claiming success'
    $brief=Join-Path $temp 'brief.md';[IO.File]::WriteAllText($brief,'fixture brief')
    $assigned=New-Assignment 'intent'
    $observations=Invoke-RestMethod "$base/test/intent-observations" -NoProxy
    $seen=@($observations|Where-Object taskId -eq intent)[0]
    Check ($seen.found -and $seen.status -eq 'dispatching' -and $seen.dispatchState -eq 'pending' -and $seen.receiptExisted -and $seen.briefHash -ceq (Get-FileHash -LiteralPath $brief).Hash) 'mock observes frozen assignment intent and receipt before POST acceptance'
    $duplicate=$false;try{$null=New-Assignment 'intent'}catch{$duplicate=$true}
    Check ($duplicate -and (Count-Sends 'assignment intent') -eq 1) 'duplicate task ID never submits a second assignment'
    $task=Read-Task intent;$task.status='dispatching';$task.dispatchState='pending';Save $assigned.assignment $task
    $recovered=& $coord assignment-reconcile -Root $temp -TaskId intent|ConvertFrom-Json
    Check ($recovered.assignmentStatus -eq 'active' -and -not $recovered.resent -and -not $recovered.supervisionStarted -and (Count-Sends 'assignment intent') -eq 1) 'interrupted accepted dispatch recovers from saved receipt without resend or watcher start'
    $blocked=& $coord assignment-status -Root $temp -TaskId intent -Status blocked -Note 'actual blocker'
    $refused=$false;try{$null=& $coord assignment-reconcile -Root $temp -TaskId intent}catch{$refused=$true}
    Check $refused 'reconcile cannot reactivate an explicitly blocked accepted task'
    $null=Invoke-RestMethod "$base/test/validation-503?count=1" -NoProxy
    $failed=$false;try{$null=New-Assignment 'validation'}catch{$failed=$true}
    $validation=Read-Task validation
    Check ($failed -and $validation.dispatchState -eq 'validation-failed' -and $validation.status -eq 'blocked' -and (Count-Sends 'assignment validation') -eq 0) 'validation failure retains intent and performs no POST'
    $noReceipt=& $coord assignment-reconcile -Root $temp -TaskId validation|ConvertFrom-Json
    Check ($noReceipt.state -eq 'no-receipt' -and -not $noReceipt.resent) 'absent receipt preserves uncertainty without dispatch'
    $uncertain=New-Assignment 'uncertain';$task=Read-Task uncertain;$task.status='blocked';$task.dispatchState='unknown';Save $uncertain.assignment $task
    $receipt=Get-Content -Raw -LiteralPath $task.dispatchReceipt|ConvertFrom-Json;$receipt.state='unknown';$receipt.marker='[coord-msg:ffffffffffffffffffffffffffffffff]';Save $task.dispatchReceipt $receipt
    $unobserved=& $coord assignment-reconcile -Root $temp -TaskId uncertain|ConvertFrom-Json
    Check ($unobserved.state -eq 'unknown' -and $unobserved.assignmentStatus -eq 'blocked' -and (Count-Sends 'assignment uncertain') -eq 1) 'missing marker preserves unknown and never sends a replacement'
    $statusWatch=New-Assignment 'status-watch' -Watch
    $null=& $coord assignment-status -Root $temp -TaskId status-watch -Status blocked -Note 'terminal status'
    $statusSup=& $supervisor status -Root $temp -Assignment status-watch|ConvertFrom-Json
    Check ($statusSup.state -eq 'stopped' -and -not $statusSup.watcherRunning) 'terminal direct status update also stops its matching runner'
    $race=New-Assignment 'cycle-race'
    $null=& $supervisor arm -Root $temp -Assignment cycle-race -ExpiresAt ([DateTimeOffset]::UtcNow.AddHours(1).ToString('o'))
    $gate=[IO.File]::Open((Join-Path $temp '.coordination/lifecycle.lock'),[IO.FileMode]::Open,[IO.FileAccess]::ReadWrite,[IO.FileShare]::None)
    $cycleStart=[Diagnostics.ProcessStartInfo]::new();$cycleStart.FileName=(Get-Command pwsh).Source;$cycleStart.UseShellExecute=$false;$cycleStart.CreateNoWindow=$true;$cycleStart.RedirectStandardOutput=$true;$cycleStart.RedirectStandardError=$true
    foreach($arg in @('-NoProfile','-File',$supervisor,'once','-Root',$temp,'-Assignment','cycle-race','-ForceDue')){$cycleStart.ArgumentList.Add($arg)}
    $cycle=[Diagnostics.Process]::Start($cycleStart)
    try{$task=Read-Task cycle-race;$task.status='stopped';Save $race.assignment $task}finally{$gate.Dispose()}
    if(-not $cycle.WaitForExit(15000)){$cycle.Kill();throw 'Fixture cycle did not finish'}
    $cycleResult=$cycle.StandardOutput.ReadToEnd()|ConvertFrom-Json
    Check ($cycle.ExitCode -eq 0 -and $cycleResult.status -eq 'terminal' -and @($cycleResult.woke).Count -eq 0) 'cross-process cycle observes terminal transition under shared lifecycle lock and sends no wake'
    $watch=New-Assignment 'stop-watch' -Watch
    $stopped=& $coord assignment-stop -Root $temp -TaskId stop-watch -Note 'bounded stop'|ConvertFrom-Json
    $sup=& $supervisor status -Root $temp -Assignment stop-watch|ConvertFrom-Json
    Check ($stopped.status -eq 'stopped' -and $stopped.supervisionStopped -and -not $stopped.nativeExecutionStopped -and -not $sup.watcherRunning) 'local stop persists terminal state and terminates its verified fixture runner only'
    $wakeRefused=$false;try{$null=& $supervisor once -Root $temp -Assignment stop-watch -ForceDue}catch{$wakeRefused=$true}
    Check $wakeRefused 'stopped task cannot receive another supervisor wake'
    $reopen=$false;try{$null=& $coord assignment-status -Root $temp -TaskId stop-watch -Status active -Note accidental}catch{$reopen=$true}
    Check $reopen 'generic status cannot reopen a locally stopped task'
    $review=Join-Path $temp 'review.md';[IO.File]::WriteAllText($review,'review evidence')
    $closed=& $coord assignment-close -Root $temp -TaskId stop-watch -Summary 'administratively closed' -DetailPath $review -Note 'reviewed'|ConvertFrom-Json
    $task=Read-Task stop-watch
    Check ($closed.status -eq 'closed' -and $task.closure.evidence.sha256 -ceq (Get-FileHash -LiteralPath $review).Hash -and $task.closure.previousStatus -eq 'stopped') 'close freezes prior state and hashed review evidence'
    $late=$false;try{$null=& $coord report -Root $temp -TaskId stop-watch -Status done -Summary late -DetailPath $review}catch{$late=$true}
    Check $late 'late report cannot rewrite a closed task'
    $handoff=New-Assignment 'handoff'
    $activeRefused=$false;try{$null=& $coord assignment-handoff -Root $temp -TaskId handoff -ToLane successor -Summary transfer -DetailPath $review -Note requested}catch{$activeRefused=$true}
    Check $activeRefused 'handoff refuses active work before explicit stop or terminal report'
    $null=& $coord assignment-stop -Root $temp -TaskId handoff -Note 'prepare handoff'
    $transfer=& $coord assignment-handoff -Root $temp -TaskId handoff -ToLane successor -Summary 'remaining fixture work' -DetailPath $review -Note requested|ConvertFrom-Json
    $task=Read-Task handoff
    Check ($transfer.status -eq 'handoff-ready' -and $task.handoff.recipient.sessionId -eq 'ses_fixturecoord0001' -and -not $task.handoff.ownershipTransferred -and -not $task.handoff.recipientDispatched -and (Count-Sends 'assignment handoff') -eq 1) 'handoff captures exact recipient and evidence without transferring ownership or messaging'
    $reported=New-Assignment 'reported'
    $report=Join-Path $temp '.coordination/reports/result.md';[IO.Directory]::CreateDirectory((Split-Path -Parent $report))|Out-Null;[IO.File]::WriteAllText($report,'actual evidence')
    $result=& $coord report -Root $temp -TaskId reported -Status done -Summary completed -DetailPath $report|ConvertFrom-Json
    $duplicateReport=$false;try{$null=& $coord report -Root $temp -TaskId reported -Status blocked -Summary replaced -DetailPath $review}catch{$duplicateReport=$true}
    Check ($duplicateReport -and (Read-Task reported).report.detailPath -ceq $report) 'durable report cannot be overwritten or sent twice'
    $reportStatusRefused=$false;try{$null=& $coord assignment-status -Root $temp -TaskId reported -Status blocked -Note change}catch{$reportStatusRefused=$true}
    Check $reportStatusRefused 'generic status cannot contradict a durable terminal report'
    $task=Read-Task reported;$task.report.dispatchState='pending';Save $reported.assignment $task
    $reportRecovered=& $coord report-reconcile -Root $temp -TaskId reported|ConvertFrom-Json
    Check ($reportRecovered.assignmentStatus -eq 'done' -and (Read-Task reported).report.dispatchState -eq 'accepted' -and -not $reportRecovered.resent) 'report reconciliation recovers acknowledgement without reopening terminal state'
    $outsideRefused=$false;try{$null=& $coord evidence-release -Root $temp -DetailPath $review -Note remove -Yes}catch{$outsideRefused=$true}
    Check $outsideRefused 'cleanup release refuses paths outside the exact report directory'
    $referencedRefused=$false;try{$null=& $coord evidence-release -Root $temp -DetailPath $report -Note remove -Yes}catch{$referencedRefused=$true}
    Check $referencedRefused 'actual referenced evidence cannot be released even after completion'
    $disposable=Join-Path (Split-Path -Parent $report) 'redundant.md';[IO.File]::WriteAllText($disposable,'consumed redundant copy');[IO.File]::SetLastWriteTimeUtc($disposable,[DateTime]::UtcNow.AddDays(-9));[IO.File]::SetLastWriteTimeUtc($report,[DateTime]::UtcNow.AddDays(-9))
    $oldReceipt=(Read-Task intent).dispatchReceipt;[IO.File]::SetLastWriteTimeUtc($oldReceipt,[DateTime]::UtcNow.AddDays(-9))
    $null=& $coord evidence-release -Root $temp -DetailPath $disposable -Note consumed
    $withoutRelease=& $coord cleanup -Root $temp -Yes|ConvertFrom-Json
    Check ((Test-Path -LiteralPath $disposable) -and (Test-Path -LiteralPath $oldReceipt) -and @($withoutRelease.removed).Count -eq 0) 'age and release preview cannot delete report or transport evidence'
    $null=& $coord evidence-release -Root $temp -DetailPath $disposable -Note consumed -Yes
    $preview=& $coord cleanup -Root $temp|ConvertFrom-Json
    Check ($preview.mode -eq 'preview' -and (Test-Path -LiteralPath $disposable) -and @($preview.files|Where-Object action -eq remove).Count -eq 1) 'cleanup previews exactly one released redundant report without deleting'
    [IO.File]::AppendAllText($disposable,' changed');[IO.File]::SetLastWriteTimeUtc($disposable,[DateTime]::UtcNow.AddDays(-9))
    $changed=& $coord cleanup -Root $temp -Yes|ConvertFrom-Json
    Check ((Test-Path -LiteralPath $disposable) -and @($changed.files|Where-Object reason -eq changed-since-release).Count -eq 1) 'content changed after release is retained'
    $null=& $coord evidence-release -Root $temp -DetailPath $disposable -Note consumed -Yes
    $cleaned=& $coord cleanup -Root $temp -Yes|ConvertFrom-Json
    Check (-not(Test-Path -LiteralPath $disposable) -and (Test-Path -LiteralPath $report) -and (Test-Path -LiteralPath $oldReceipt) -and @($cleaned.removed).Count -eq 1) 'applied cleanup removes only released unchanged report copy and retains real evidence'
    $corrupt=Join-Path $temp '.coordination/assignments/corrupt.json';[IO.File]::WriteAllText($corrupt,'{broken')
    $corruptRefused=$false;try{$null=& $coord cleanup -Root $temp -Yes}catch{$corruptRefused=$true};Check $corruptRefused 'unreadable retained reference records fail cleanup closed';Remove-Item -LiteralPath $corrupt
    # Model a PID reused by an unrelated process even though token/PID fields match.
    $otherStart=[Diagnostics.ProcessStartInfo]::new();$otherStart.FileName=(Get-Command pwsh).Source;$otherStart.UseShellExecute=$false;$otherStart.CreateNoWindow=$true
    foreach($arg in @('-NoProfile','-Command','Start-Sleep -Seconds 30')){$otherStart.ArgumentList.Add($arg)}
    $other=[Diagnostics.Process]::Start($otherStart)
    $forged=Join-Path $temp '.coordination/supervision/stop-watch.lock'
    try{
        $recordPath=Join-Path $temp '.coordination/supervision/stop-watch.json';$record=Get-Content -Raw -LiteralPath $recordPath|ConvertFrom-Json -Depth 30
        $record.runnerPid=$other.Id;$record.runnerToken='same-token';Save $recordPath $record
        Save $forged @{pid=$other.Id;token='same-token';processStartTicks='0'}
        $safeStop=& $supervisor stop -Root $temp -Assignment stop-watch|ConvertFrom-Json
        Check ($null -eq $safeStop.watcherRunning -and $safeStop.terminationError -and -not $other.HasExited) 'recycled PID with mismatched start identity preserves unrelated process and reports uncertainty'
    }finally{if(-not $other.HasExited){$other.Kill();$other.WaitForExit(5000)|Out-Null};Remove-Item -LiteralPath $forged -ErrorAction SilentlyContinue}
    "Lifecycle: $checks checks passed (isolated fixtures only)"
} finally {
    if($server){try{Invoke-RestMethod "http://127.0.0.1:$port/shutdown" -NoProxy -TimeoutSec 2|Out-Null}catch{};if(-not $server.HasExited){Stop-Process -Id $server.Id -Force}}
    foreach($id in @('stop-watch','status-watch','cycle-race')){try{if(Test-Path -LiteralPath (Join-Path $temp ".coordination/supervision/$id.json")){$null=& $supervisor stop -Root $temp -Assignment $id}}catch{}}
    $resolved=[IO.Path]::GetFullPath($temp);if(-not $resolved.StartsWith(([IO.Path]::GetFullPath([IO.Path]::GetTempPath())),[StringComparison]::OrdinalIgnoreCase) -or -not(Split-Path -Leaf $resolved).StartsWith('coord-lifecycle-')){throw 'Fixture cleanup escaped temp root'}
    Remove-Item -LiteralPath $resolved -Recurse -Force
    Remove-Item Env:COORD_TEST_PASSWORD -ErrorAction SilentlyContinue
}
