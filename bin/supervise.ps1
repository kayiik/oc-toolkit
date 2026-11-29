[CmdletBinding()]
param(
    [ValidateSet('arm', 'start', 'status', 'stop', 'once', 'run')]
    [string]$Action = 'status',
    [string]$Root = (Get-Location).Path,
    [string]$Assignment,
    [ValidateSet('active', 'awaiting')]
    [string]$Phase = 'active',
    [int]$CoordinatorCadenceMinutes = 30,
    [int]$LaneCadenceMinutes = 30,
    [int]$AwaitingCadenceMinutes = 0,
    [int]$MaxWakes = 0,
    [string]$ExpiresAt,
    [int]$PollSeconds = 15,
    [ValidateSet('all', 'coordinator', 'lane')]
    [string]$Target = 'all',
    [switch]$ForceDue,
    [switch]$Force,
    [switch]$Json,
    [int]$SourceRevision=-1,
    [int]$TargetRevision=-1,
    [string]$RunnerToken = ''
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [Text.Encoding]::UTF8
$script:Root = [IO.Path]::GetFullPath($Root)
$script:StateDir = Join-Path $script:Root '.coordination'
$script:Coord = Join-Path $PSScriptRoot 'coord.ps1'
$script:TasksDir = Join-Path $script:StateDir 'assignments'
$script:SupervisionDir = Join-Path $script:StateDir 'supervision'
. (Join-Path $PSScriptRoot 'lifecycle.ps1')

function Write-JsonAtomic {
    param([string]$Path, [object]$Value)
    $parent = Split-Path -Parent $Path
    if (-not (Test-Path -LiteralPath $parent)) { [IO.Directory]::CreateDirectory($parent) | Out-Null }
    $temp = "$Path.$([guid]::NewGuid().ToString('N')).tmp"
    [IO.File]::WriteAllText($temp, ($Value | ConvertTo-Json -Depth 30), [Text.UTF8Encoding]::new($false))
    [IO.File]::Move($temp, $Path, $true)
}

function Assert-TaskId {
    param([string]$Value)
    if ($Value -notmatch '^[A-Za-z0-9][A-Za-z0-9._-]{0,63}$') { throw "TaskId '$Value' must use 1-64 letters, digits, dot, underscore, or hyphen." }
}

function Get-AssignmentPath {
    param([string]$Id)
    Assert-TaskId $Id
    Join-Path $script:TasksDir "$Id.json"
}

function Get-SupervisionPath {
    param([string]$Id)
    Assert-TaskId $Id
    Join-Path $script:SupervisionDir "$Id.json"
}

function Get-LockPath {
    param([string]$Id)
    Assert-TaskId $Id
    Join-Path $script:SupervisionDir "$Id.lock"
}

function Get-LogPath {
    param([string]$Id)
    Assert-TaskId $Id
    Join-Path $script:SupervisionDir "$Id.log"
}

function Read-Assignment {
    param([string]$Id)
    $path = Get-AssignmentPath $Id
    if (-not (Test-Path -LiteralPath $path)) { throw "Assignment '$Id' does not exist." }
    Get-Content -Raw -Encoding UTF8 -LiteralPath $path | ConvertFrom-Json -Depth 20 -DateKind String
}

function Read-Supervision {
    param([string]$Id)
    $path = Get-SupervisionPath $Id
    if (-not (Test-Path -LiteralPath $path)) { throw "Supervision '$Id' is not armed." }
    Get-Content -Raw -Encoding UTF8 -LiteralPath $path | ConvertFrom-Json -Depth 30 -DateKind String
}

function Test-ProcessAlive {
    param([int]$ProcessId)
    if ($ProcessId -le 0) { return $false }
    try { Get-Process -Id $ProcessId -ErrorAction Stop | Out-Null; $true } catch { $false }
}

function Read-Lock {
    param([string]$Id)
    $path = Get-LockPath $Id
    if (-not (Test-Path -LiteralPath $path)) { return $null }
    try { Get-Content -Raw -Encoding UTF8 -LiteralPath $path | ConvertFrom-Json -DateKind String } catch { return $null }
}

function Enter-RunnerLock {
    param([string]$Id, [string]$Token)
    $path = Get-LockPath $Id
    $existing = Read-Lock $Id
    if ($existing) {
        if ([string]$existing.token -eq $Token) { return }
        if (Test-ProcessAlive ([int]$existing.pid)) { throw "Supervision '$Id' already has a live runner (PID $($existing.pid))." }
    }
    Write-JsonAtomic $path ([ordered]@{ schemaVersion = 1; pid = $PID; token = $Token; processStartTicks = [string](Get-Process -Id $PID).StartTime.ToUniversalTime().Ticks; startedAt = [DateTimeOffset]::UtcNow.ToString('o') })
}

function Exit-RunnerLock {
    param([string]$Id, [string]$Token)
    $path = Get-LockPath $Id
    $existing = Read-Lock $Id
    if ($existing -and [string]$existing.token -eq $Token) {
        try { Remove-Item -LiteralPath $path -Force } catch {}
    }
}

function Add-SupervisionLog {
    param([string]$Id, [string]$Message)
    $dir = Split-Path -Parent (Get-LogPath $Id)
    if (-not (Test-Path -LiteralPath $dir)) { [IO.Directory]::CreateDirectory($dir) | Out-Null }
    $line = "{0} {1}" -f ([DateTimeOffset]::UtcNow.ToString('o')), $Message
    [IO.File]::AppendAllText((Get-LogPath $Id), $line + [Environment]::NewLine, [Text.UTF8Encoding]::new($false))
}

function Get-Config {
    $path = Join-Path $script:StateDir 'config.json'
    if (-not (Test-Path -LiteralPath $path)) { throw "Coordination is not initialized at '$script:Root'." }
    Get-Content -Raw -Encoding UTF8 -LiteralPath $path | ConvertFrom-Json -Depth 30 -DateKind String
}

function Invoke-Coord {
    param([string[]]$Arguments)
    $output = & pwsh -NoProfile -File $script:Coord @Arguments 2>&1
    if ($LASTEXITCODE -ne 0) { throw (($output | Out-String).Trim()) }
    $text = ($output | Out-String).Trim()
    if (-not $text) { return $null }
    $text | ConvertFrom-Json -Depth 30
}

function Assert-AssignmentRoute {
    param([object]$Assignment)
    $config = Get-Config
    $lane = @($config.lanes | Where-Object { $_.name -eq [string]$Assignment.lane })
    if ($lane.Count -ne 1) { throw "Assignment lane '$($Assignment.lane)' is not in the coordination config." }
    if ([string]$lane[0].sessionId -ne [string]$Assignment.laneRoute.sessionId -or
        [IO.Path]::GetFullPath([string]$lane[0].directory) -ne [IO.Path]::GetFullPath([string]$Assignment.laneRoute.directory)) {
        throw 'Assignment lane route does not match the pinned coordination lane.'
    }
    if ([string]$config.coordinator.sessionId -ne [string]$Assignment.coordinator.sessionId -or
        [IO.Path]::GetFullPath([string]$config.coordinator.directory) -ne [IO.Path]::GetFullPath([string]$Assignment.coordinator.directory)) {
        throw 'Assignment coordinator route does not match the current coordinator route.'
    }
    Invoke-Coord @('verify-route', '-Root', $script:Root, '-Session', [string]$Assignment.laneRoute.sessionId, '-Directory', [string]$Assignment.laneRoute.directory) | Out-Null
    Invoke-Coord @('verify-route', '-Root', $script:Root, '-Session', [string]$Assignment.coordinator.sessionId, '-Directory', [string]$Assignment.coordinator.directory) | Out-Null
}

function Get-WakeText {
    param([object]$Assignment, [object]$Record, [string]$Role)
    if ($Role -eq 'lane') {
        return @"
[supervision wake] assignment $($Assignment.taskId) | lane $($Assignment.lane)
Resume the assigned pocket only. Ownership: $($Assignment.ownership)
Summary: $($Assignment.summary)
If done, blocked, or needing clarification: write the unique detail report and send 1-3 lines plus the absolute path to the coordinator. Do not start unrelated work. This is an active supervision wake, not a new assignment.
"@
    }
    if([string]$Assignment.status -eq 'waiting-answer'){
        $question=@($Assignment.questions|Where-Object state -eq 'open')[0]
        return "[supervision question] task $($Assignment.taskId) question $($question.questionId) is overdue. Exact step: $($Assignment.context.step). Dependency: $($question.reason). Inspect the recorded ask/reply; no new assignment or acknowledgment loop is authorized."
    }
    if ($Record.phase -eq 'awaiting') {
        return @"
[supervision check] assignment $($Assignment.taskId) is awaiting further instructions.
Inspect the owner's direction and the lane's last report. Do not resume active lane work without a new assignment. If a longer idle schedule was agreed, report its interval and finite count/expiry.
"@
    }
    return @"
[supervision check] assignment $($Assignment.taskId) is active.
Inspect `coord.ps1 status` / `read` and reports. Nudge only an idle, unanswered lane; skip busy or permission-waiting lanes. Stop active supervision when the assignment reaches done, blocked, or clarification.
"@
}

function Get-TargetActivity {
    param([object]$Record,[string]$Role)
    $route=if($Role -eq 'lane'){$Record.laneRoute}else{$Record.coordinator}
    $pending=if($Role -eq 'lane'){$Record.pendingLane}else{$Record.pendingCoordinator}
    if($pending -and -not [string]$pending.marker -and (Test-Path -LiteralPath ([string]$pending.receipt) -PathType Leaf)){
        $saved=Get-Content -Raw -LiteralPath ([string]$pending.receipt)|ConvertFrom-Json -DateKind String
        if([string]$saved.sessionId -cne [string]$route.sessionId -or [string]$saved.directory -cne [string]$route.directory){throw 'Pending wake receipt mapping changed.'}
        $pending.marker=[string]$saved.marker
    }
    $arguments=@('activity','-Root',$script:Root,'-Session',[string]$route.sessionId,'-Directory',[string]$route.directory)
    if($pending){$arguments+=@('-Marker',[string]$pending.marker)}
    Invoke-Coord $arguments
}

function Send-Wake {
    param([object]$Record, [object]$Assignment, [string]$Role)
    $route = if ($Role -eq 'lane') { $Record.laneRoute } else { $Record.coordinator }
    $text = Get-WakeText $Assignment $Record $Role
    $receiptPath=Join-Path $script:StateDir ("dispatch/supervision-$($Assignment.taskId)-$Role-"+[guid]::NewGuid().ToString('N')+'.json')
    $questionId=if([string]$Assignment.status -eq 'waiting-answer'){[string]@($Assignment.questions|Where-Object state -eq 'open')[0].questionId}else{''}
    $intent=[pscustomobject]@{state='prepared-local';receipt=$receiptPath;marker='';sentAt=$null;answered=$false;budgetCounted=$true;conditionQuestionId=$questionId}
    if($Role -eq 'coordinator'){$Record.pendingCoordinator=$intent;$Record.coordinatorWakeCount=[int]$Record.coordinatorWakeCount+1}else{$Record.pendingLane=$intent;$Record.laneWakeCount=[int]$Record.laneWakeCount+1}
    $Record.wakeCount=[int]$Record.wakeCount+1
    if($questionId){Set-ObjectProperty $Record 'questionEscalations' (@(Get-CoordProperty $Record 'questionEscalations' @())+@($questionId))}
    # A durable local attempt consumes budget before transport. It is not a
    # native queue receipt, and a crash cannot authorize a replacement wake.
    Write-Supervision $Record
    $args = @('send-session', '-Root', $script:Root, '-Session', [string]$route.sessionId, '-Directory', [string]$route.directory, '-From', 'supervisor', '-Text', $text, '-ParentHoldsLifecycleLock','-ReceiptPath',$receiptPath)
    if($Record.PSObject.Properties['controls']){$args+=@('-SourceRevision',[string]$Record.controls.coordinatorRevision,'-TargetRevision',[string]$(if($Role -eq 'lane'){$Record.controls.laneRevision}else{$Record.controls.coordinatorRevision}))}
    $result = Invoke-Coord $args
    $receiptPath = [string]$result.receipt
    if ([string]$result.state -eq 'unknown') {
        $reconciled = Invoke-Coord @('reconcile', '-Root', $script:Root, '-ReceiptPath', $receiptPath)
        if ([string]$reconciled.state -ne 'accepted-reconciled') {
            throw "Wake delivery is unknown and could not be reconciled; refusing to retry (receipt $receiptPath)."
        }
        $result = $reconciled
    }
    if ([string]$result.state -notin @('accepted', 'accepted-reconciled')) {
        throw "Wake was not accepted (state $($result.state)); refusing to retry."
    }
    $receipt = Get-Content -Raw -Encoding UTF8 -LiteralPath $receiptPath | ConvertFrom-Json
    [ordered]@{
        state = [string]$result.state
        receipt = $receiptPath
        marker = [string]$receipt.marker
        sentAt = [DateTimeOffset]::UtcNow.ToString('o')
        answered = $false
        budgetCounted = $true
        conditionQuestionId = $questionId
    }
}

function Invoke-SupervisionCycle {
    param([object]$Record, [object]$Assignment, [switch]$ForceDue, [string]$Target = 'all')
    $now = [DateTimeOffset]::UtcNow
    $changed = $false
    $record = $Record
    $record.lastCycleAt=$now.ToString('o');$record.updatedAt=$record.lastCycleAt
    $coordinatorIntervalMinutes = if ([string]$record.phase -eq 'awaiting') { [int]$record.awaitingCadenceMinutes } else { [int]$record.coordinatorCadenceMinutes }
    if ([string]$Assignment.status -in @('done', 'blocked', 'clarification', 'stopped', 'closed', 'handoff-ready', 'prepared', 'dispatching', 'paused', 'accepted')) {
        if (-not ([string]$record.phase -eq 'awaiting' -and [string]$Assignment.status -eq 'done')) {
            $record.status = 'terminal'
            $record.stoppedAt = $now.ToString('o')
            $record.lastSkip = "assignment_$($Assignment.status)"
            return [ordered]@{ record = $record; changed = $true; woke = @(); skipped = @('terminal') }
        }
    }
    if ([string]$record.phase -eq 'awaiting' -and [string]$Assignment.status -ne 'done') {
        $record.status = 'terminal'
        $record.stoppedAt = $now.ToString('o')
        $record.lastSkip = "assignment_$($Assignment.status)"
        return [ordered]@{ record = $record; changed = $true; woke = @(); skipped = @('terminal') }
    }
    if ($record.expiresAt -and $now -ge [DateTimeOffset]::Parse([string]$record.expiresAt)) {
        $record.status = 'exhausted'
        $record.stoppedAt = $now.ToString('o')
        $record.lastSkip = 'expiry'
        return [ordered]@{ record = $record; changed = $true; woke = @(); skipped = @('expired') }
    }
    if ([int]$record.maxWakes -gt 0 -and [int]$record.wakeCount -ge [int]$record.maxWakes) {
        $record.status = 'exhausted'
        $record.stoppedAt = $now.ToString('o')
        $record.lastSkip = 'max_wakes'
        return [ordered]@{ record = $record; changed = $true; woke = @(); skipped = @('exhausted') }
    }

    if($record.PSObject.Properties['controls']){
        try{
            $controlConfig=Get-Config
            $mappedLane=Get-CoordRoleRoute $controlConfig ([string]$Assignment.lane)
            if([string]$mappedLane.sessionId -cne [string]$Assignment.laneRoute.sessionId -or [IO.Path]::GetFullPath([string]$mappedLane.directory) -cne [string]$Assignment.laneRoute.directory -or [string]$controlConfig.coordinator.sessionId -cne [string]$Assignment.coordinator.sessionId -or [IO.Path]::GetFullPath([string]$controlConfig.coordinator.directory) -cne [string]$Assignment.coordinator.directory){throw 'Task mapping changed; targeted handoff is required before another wake.'}
            $null=Assert-CoordControl $script:StateDir $controlConfig 'coordinator' ([int]$record.controls.coordinatorRevision)
            $null=Assert-CoordControl $script:StateDir $controlConfig ([string]$Assignment.lane) ([int]$record.controls.laneRevision)
        }catch{
            $record.status='blocked';$record.lastSkip='ownership_control_changed';$record.lastError=$_.Exception.Message;$record.stoppedAt=$now.ToString('o')
            return [ordered]@{record=$record;changed=$true;woke=@();skipped=@('ownership_control_changed')}
        }
    }
    $waitingQuestion=$null
    if([string]$Assignment.status -eq 'waiting-answer'){
        $openQuestions=@((Get-CoordProperty $Assignment 'questions' @())|Where-Object state -eq 'open')
        if($openQuestions.Count -ne 1 -or $now -lt [DateTimeOffset]::Parse([string]$openQuestions[0].dueAt)){
            return [ordered]@{record=$record;changed=$false;woke=@();skipped=@('waiting_for_question_deadline')}
        }
        $waitingQuestion=$openQuestions[0]
        if(@(Get-CoordProperty $record 'questionEscalations' @()) -ccontains [string]$waitingQuestion.questionId){return [ordered]@{record=$record;changed=$false;woke=@();skipped=@('question_already_escalated') }}
    }
    $woke = @()
    $skipped = @()
    $coordinatorDue = ($Target -in @('all', 'coordinator')) -and ($ForceDue -or $now -ge [DateTimeOffset]::Parse([string]$record.nextCoordinatorAt))
    $laneDue = ($null -eq $waitingQuestion) -and ($record.phase -eq 'active') -and ($Target -in @('all', 'lane')) -and ($ForceDue -or $now -ge [DateTimeOffset]::Parse([string]$record.nextLaneAt))
    $targets = @()
    if ($coordinatorDue) { $targets += 'coordinator' }
    if ($laneDue) { $targets += 'lane' }

    foreach ($role in $targets) {
        # Coordinator and lane sends share one finite wake budget.
        if ([int]$record.maxWakes -gt 0 -and [int]$record.wakeCount -ge [int]$record.maxWakes) {
            break
        }
        $pending = if ($role -eq 'coordinator') { $record.pendingCoordinator } else { $record.pendingLane }
        if ($pending -and -not [bool]$pending.answered) {
            $activity = Get-TargetActivity $record $role
            if ($null -ne $activity.answeredAfterWake -and [bool]$activity.answeredAfterWake) {
                if ($role -eq 'coordinator') { $record.pendingCoordinator = $null } else { $record.pendingLane = $null }
                $changed = $true
            } else {
                $skipped += "${role}:pending_unanswered"
                $record.lastSkip = "$role pending wake is accepted but unanswered; no second turn queued."
                if ($role -eq 'coordinator') { $record.nextCoordinatorAt = $now.AddMinutes($coordinatorIntervalMinutes).ToString('o') } else { $record.nextLaneAt = $now.AddMinutes([int]$record.laneCadenceMinutes).ToString('o') }
                $changed = $true
                continue
            }
        }
        $activity = Get-TargetActivity $record $role
        if (-not [bool]$activity.safeToWake) {
            $reason = if (@($activity.pendingTools).Count) { "waiting_tool:$(@($activity.pendingTools) -join ',')" } else { "state:$($activity.state)" }
            $skipped += "${role}:$reason"
            $record.lastSkip = "$role skipped: $reason"
            if ($role -eq 'coordinator') { $record.nextCoordinatorAt = $now.AddMinutes($coordinatorIntervalMinutes).ToString('o') } else { $record.nextLaneAt = $now.AddMinutes([int]$record.laneCadenceMinutes).ToString('o') }
            $changed = $true
            continue
        }
        $pendingRecord = Send-Wake $record $Assignment $role
        $alreadyCounted=if($pendingRecord -is [Collections.IDictionary]){$pendingRecord.Contains('budgetCounted') -and [bool]$pendingRecord['budgetCounted']}else{$pendingRecord.PSObject.Properties['budgetCounted'] -and [bool]$pendingRecord.budgetCounted}
        if ($role -eq 'coordinator') {
            $record.pendingCoordinator = $pendingRecord
            $record.nextCoordinatorAt = $now.AddMinutes($coordinatorIntervalMinutes).ToString('o')
            if(-not $alreadyCounted){$record.coordinatorWakeCount = [int]$record.coordinatorWakeCount + 1}
        } else {
            $record.pendingLane = $pendingRecord
            $record.nextLaneAt = $now.AddMinutes([int]$record.laneCadenceMinutes).ToString('o')
            if(-not $alreadyCounted){$record.laneWakeCount = [int]$record.laneWakeCount + 1}
        }
        if(-not $alreadyCounted){$record.wakeCount = [int]$record.wakeCount + 1}
        $record.lastWakeAt = $now.ToString('o')
        $record.lastWakeRole = $role
        $woke += $role
        if($waitingQuestion -and -not $alreadyCounted){Set-ObjectProperty $record 'questionEscalations' (@(Get-CoordProperty $record 'questionEscalations' @())+@([string]$waitingQuestion.questionId))}
        $changed = $true
    }
    if ([int]$record.maxWakes -gt 0 -and [int]$record.wakeCount -ge [int]$record.maxWakes) {
        $record.status = 'exhausted'
        $record.stoppedAt = $now.ToString('o')
        $record.lastSkip = 'max_wakes'
        $changed = $true
    }
    $record.lastCycleAt = $now.ToString('o')
    $record.updatedAt = $now.ToString('o')
    [ordered]@{ record = $record; changed = $changed; woke = @($woke); skipped = @($skipped) }
}

function Set-ObjectProperty {
    param($Object,[string]$Name,$Value)
    if($Object.PSObject.Properties[$Name]){$Object.$Name=$Value}else{$Object|Add-Member -NotePropertyName $Name -NotePropertyValue $Value}
}

function Write-Supervision {
    param([object]$Record)
    Write-JsonAtomic (Get-SupervisionPath ([string]$Record.taskId)) $Record
}

function Get-NextTime {
    param([int]$Minutes)
    [DateTimeOffset]::UtcNow.AddMinutes($Minutes).ToString('o')
}

function Assert-Bounds {
    if ($CoordinatorCadenceMinutes -lt 5 -or $CoordinatorCadenceMinutes -gt 1440) { throw 'CoordinatorCadenceMinutes must be between 5 and 1440.' }
    if ($LaneCadenceMinutes -lt 5 -or $LaneCadenceMinutes -gt 1440) { throw 'LaneCadenceMinutes must be between 5 and 1440.' }
    if ($Phase -eq 'awaiting' -and ($AwaitingCadenceMinutes -lt 60 -or $AwaitingCadenceMinutes -gt 10080)) { throw 'AwaitingCadenceMinutes must be explicitly set between 60 and 10080 for an awaiting phase.' }
    if (-not $ExpiresAt) { throw 'Finite supervision requires -ExpiresAt so skipped or busy cycles cannot run indefinitely.' }
    if ($MaxWakes -lt 0 -or $MaxWakes -gt 10000) { throw 'MaxWakes must be between 0 and 10000.' }
}

function Assert-Expiry {
    if (-not $ExpiresAt) { return $null }
    try { $value = [DateTimeOffset]::Parse($ExpiresAt) } catch { throw 'ExpiresAt must be an ISO 8601 date-time.' }
    if ($value -le [DateTimeOffset]::UtcNow) { throw 'ExpiresAt must be in the future.' }
    $value.ToString('o')
}

switch ($Action) {
    'arm' {
        if (-not $Assignment) { throw '-Assignment is required.' }
        Assert-TaskId $Assignment
        Assert-Bounds
        $expiry = Assert-Expiry
        $taskRecord = Read-Assignment $Assignment
        if ($Phase -eq 'active' -and [string]$taskRecord.status -notin @('active','waiting-answer')) { throw "Active supervision requires assignment status 'active' (current '$($taskRecord.status)')." }
        if ($Phase -eq 'awaiting' -and [string]$taskRecord.status -ne 'done') { throw "Awaiting supervision requires assignment status 'done' (current '$($taskRecord.status)')." }
        Assert-AssignmentRoute $taskRecord
        $controlConfig=Get-Config
        $sourceControl=Assert-CoordControl $script:StateDir $controlConfig 'coordinator' $SourceRevision
        $targetControl=Assert-CoordControl $script:StateDir $controlConfig ([string]$taskRecord.lane) $TargetRevision
        $existingPath = Get-SupervisionPath $Assignment
        if (Test-Path -LiteralPath $existingPath) {
            $existing = Get-Content -Raw -Encoding UTF8 -LiteralPath $existingPath | ConvertFrom-Json -DateKind String
            $lock = Read-Lock $Assignment
            if ([string]$existing.status -in @('armed', 'running') -or ($lock -and (Test-ProcessAlive ([int]$lock.pid)))) {
                throw "Supervision '$Assignment' is already $($existing.status); stop it before re-arming."
            }
            foreach($roleName in @('coordinator','lane')){
                $pending=Get-CoordProperty $existing $(if($roleName -eq 'coordinator'){'pendingCoordinator'}else{'pendingLane'}) $null
                if($pending -and -not $pending.answered -and -not (Get-CoordProperty $taskRecord 'report' $null)){
                    $questionId=[string](Get-CoordProperty $pending 'conditionQuestionId' '')
                    $disposed=$questionId -and @((Get-CoordProperty $taskRecord 'questions' @())|Where-Object {$_.questionId -ceq $questionId -and $_.state -in @('answered','waived')}).Count
                    if(-not $disposed){
                        $observed=Get-TargetActivity $existing $roleName
                        if($observed.answeredAfterWake -cne $true){throw 'A saved wake attempt remains unanswered or uncertain. Inspect/reconcile its exact receipt before rearming; no replacement wake is authorized.'}
                    }
                }
            }
        }
        $now = [DateTimeOffset]::UtcNow
        $record = [ordered]@{
            schemaVersion = 1
            taskId = $Assignment
            phase = $Phase
            controls=@{coordinatorRevision=[int]$sourceControl.revision;laneRevision=[int]$targetControl.revision}
            questionEscalations=@()
            status = 'armed'
            armedAt = $now.ToString('o')
            startedAt = $null
            updatedAt = $now.ToString('o')
            stoppedAt = $null
            coordinatorCadenceMinutes = $CoordinatorCadenceMinutes
            laneCadenceMinutes = $LaneCadenceMinutes
            awaitingCadenceMinutes = $AwaitingCadenceMinutes
            maxWakes = $MaxWakes
            expiresAt = $expiry
            wakeCount = 0
            coordinatorWakeCount = 0
            laneWakeCount = 0
            nextCoordinatorAt = $now.AddMinutes($(if ($Phase -eq 'awaiting') { $AwaitingCadenceMinutes } else { $CoordinatorCadenceMinutes })).ToString('o')
            nextLaneAt = $now.AddMinutes($LaneCadenceMinutes).ToString('o')
            lastCycleAt = $null
            lastWakeAt = $null
            lastWakeRole = $null
            lastSkip = $null
            lastError = $null
            runnerPid = $null
            runnerToken = $null
            pendingCoordinator = $null
            pendingLane = $null
            coordinator = $taskRecord.coordinator
            laneRoute = $taskRecord.laneRoute
        }
        Write-Supervision $record
        Remove-Item -LiteralPath (Get-LogPath $Assignment) -Force -ErrorAction SilentlyContinue
        [ordered]@{
            taskId = $Assignment
            phase = $Phase
            state = 'armed'
            watcherRunning = $false
            cadence = [ordered]@{ coordinatorMinutes = $CoordinatorCadenceMinutes; laneMinutes = $LaneCadenceMinutes; awaitingMinutes = $AwaitingCadenceMinutes }
            finite = [ordered]@{ maxWakes = $MaxWakes; expiresAt = $expiry }
            startCommand = "pwsh -NoProfile -File `"$PSCommandPath`" start -Root `"$script:Root`" -Assignment $Assignment"
            notice = if ($Phase -eq 'awaiting') { "Announce the longer idle interval ($AwaitingCadenceMinutes minutes) and finite count/expiry to the coordinator/owner." } else { 'Arming does not start a watcher. Run start explicitly.' }
        } | ConvertTo-Json -Depth 10
    }
    'start' {
        if (-not $Assignment) { throw '-Assignment is required.' }
        $record = Read-Supervision $Assignment
        if ([string]$record.status -eq 'running') {
            $lock = Read-Lock $Assignment
            if ($lock -and (Test-ProcessAlive ([int]$lock.pid))) { throw "Supervision '$Assignment' is already running (PID $($lock.pid))." }
        }
        if ([string]$record.status -in @('stopped', 'terminal', 'exhausted', 'blocked')) { throw "Supervision '$Assignment' is $($record.status); re-arm it deliberately." }
        $lock = Read-Lock $Assignment
        if ($lock -and (Test-ProcessAlive ([int]$lock.pid))) { throw "Supervision '$Assignment' already has a live runner (PID $($lock.pid))." }
        $token = if ($RunnerToken) { $RunnerToken } else { [guid]::NewGuid().ToString('N') }
        $psi = [Diagnostics.ProcessStartInfo]::new()
        $psi.FileName = (Get-Command pwsh).Source
        $psi.UseShellExecute = $true
        $psi.WindowStyle = [Diagnostics.ProcessWindowStyle]::Hidden
        foreach ($arg in @('-NoProfile', '-File', $PSCommandPath, 'run', '-Root', $script:Root, '-Assignment', $Assignment, '-PollSeconds', [string]$PollSeconds, '-RunnerToken', $token)) { $psi.ArgumentList.Add($arg) }
        $process = [Diagnostics.Process]::Start($psi)
        $deadline = [DateTimeOffset]::UtcNow.AddSeconds(5)
        $observed = $null
        while ([DateTimeOffset]::UtcNow -lt $deadline) {
            Start-Sleep -Milliseconds 100
            $observed = Read-Lock $Assignment
            if ($observed -and [string]$observed.token -eq $token) { break }
            if ($process.HasExited) { break }
        }
        if (-not $observed -or [string]$observed.token -ne $token) {
            $other = Read-Lock $Assignment
            if ($other) { throw "Another runner holds supervision '$Assignment' (PID $($other.pid))." }
            throw 'The supervision runner did not acquire its lock.'
        }
        [ordered]@{ taskId = $Assignment; state = 'running'; runnerPid = [int]$observed.pid; log = (Get-LogPath $Assignment); stopCommand = "pwsh -NoProfile -File `"$PSCommandPath`" stop -Root `"$script:Root`" -Assignment $Assignment" } | ConvertTo-Json
    }
    'status' {
        if (-not $Assignment) { throw '-Assignment is required.' }
        $record = Read-Supervision $Assignment
        $lock = Read-Lock $Assignment
        $observation=Get-CoordRunnerObservation $lock
        $running=if($null -eq $observation.running){$null}else{[bool]($observation.running -and $record.status -eq 'running' -and [string]$record.runnerToken -ceq [string]$lock.token)}
        [ordered]@{
            taskId = $Assignment
            phase = [string]$record.phase
            state = [string]$record.status
            watcherRunning = $running
            runnerIdentity=$observation.identity
            operationMode=if([DateTimeOffset]::UtcNow -ge [DateTimeOffset]::Parse([string]$record.expiresAt)){'lease-expired'}elseif($running -ceq $true){'automatic-process-observed'}elseif($record.status -eq 'running'){'supervision-unavailable'}else{'manual'}
            owner='configured coordinator';scope=$Assignment;leaseExpiresAt=$record.expiresAt;lastSuccessfulCheck=$record.lastCycleAt
            runnerPid = if ($running) { [int]$lock.pid } else { $null }
            cadence = [ordered]@{ coordinatorMinutes = [int]$record.coordinatorCadenceMinutes; laneMinutes = [int]$record.laneCadenceMinutes; awaitingMinutes = [int]$record.awaitingCadenceMinutes }
            finite = [ordered]@{ maxWakes = [int]$record.maxWakes; expiresAt = $record.expiresAt; wakeCount = [int]$record.wakeCount; coordinatorWakeCount = [int]$record.coordinatorWakeCount; laneWakeCount = [int]$record.laneWakeCount }
            next = [ordered]@{ coordinator = $record.nextCoordinatorAt; lane = $record.nextLaneAt }
            pending = [ordered]@{ coordinator = $record.pendingCoordinator; lane = $record.pendingLane }
            lastCycleAt = $record.lastCycleAt
            lastWakeAt = $record.lastWakeAt
            lastWakeRole = $record.lastWakeRole
            lastSkip = $record.lastSkip
            lastError = $record.lastError
        } | ConvertTo-Json -Depth 20
    }
    'stop' {
        if (-not $Assignment) { throw '-Assignment is required.' }
        $guard=Enter-CoordLifecycleLock $script:Root
        try {
            $result=Stop-CoordSupervision $script:StateDir $Assignment -RequireExisting
            @{taskId=$Assignment;state='stopped';watcherRunning=$result.watcherRunning;terminationError=$result.error}|ConvertTo-Json
        } finally {$guard.Dispose()}
    }
    'once' {
        if (-not $Assignment) { throw '-Assignment is required.' }
        $guard=Enter-CoordLifecycleLock $script:Root
        try {
        $record = Read-Supervision $Assignment
        $taskRecord = Read-Assignment $Assignment
        if ([string]$record.status -in @('stopped', 'terminal', 'exhausted', 'blocked')) { throw "Supervision '$Assignment' is $($record.status); re-arm it deliberately." }
        $token = 'once-' + [guid]::NewGuid().ToString('N')
        Enter-RunnerLock $Assignment $token
        try {
            $result = Invoke-SupervisionCycle $record $taskRecord -ForceDue:$ForceDue -Target $Target
            Write-Supervision $result.record
            $result.record | Add-Member -NotePropertyName woke -NotePropertyValue @($result.woke) -Force
            $result.record | Add-Member -NotePropertyName skipped -NotePropertyValue @($result.skipped) -Force
            $result.record | ConvertTo-Json -Depth 20
        } finally {
            Exit-RunnerLock $Assignment $token
        }
        } finally {$guard.Dispose()}
    }
    'run' {
        if (-not $Assignment) { throw '-Assignment is required.' }
        if (-not $RunnerToken) { throw 'The internal run action requires -RunnerToken.' }
        $token = $RunnerToken
        Enter-RunnerLock $Assignment $token
        $record = Read-Supervision $Assignment
        $record.status = 'running'
        $record.runnerPid = $PID
        $record.runnerToken = $token
        $record.startedAt = if ($record.PSObject.Properties['startedAt'] -and $record.startedAt) { $record.startedAt } else { [DateTimeOffset]::UtcNow.ToString('o') }
        Write-Supervision $record
        try {
            while ($true) {
                $guard=$null
                try {$guard=Enter-CoordLifecycleLock $script:Root -WaitMilliseconds 100} catch {
                    if($_.Exception.Message -notlike 'Another lifecycle operation holds*'){throw}
                    Start-Sleep -Milliseconds 200;continue
                }
                try {
                $record = Read-Supervision $Assignment
                if ([string]$record.status -in @('stopped', 'terminal', 'exhausted', 'blocked')) { break }
                $taskRecord = Read-Assignment $Assignment
                try {
                    $result = Invoke-SupervisionCycle $record $taskRecord
                    $record = $result.record
                    Write-Supervision $record
                    Add-SupervisionLog $Assignment ("woke=$(@($result.woke) -join ',') skipped=$(@($result.skipped) -join ',')")
                    if ([string]$record.status -in @('terminal', 'exhausted')) { break }
                } catch {
                    $record = Read-Supervision $Assignment
                    $record.status = 'blocked'
                    $record.lastError = $_.Exception.Message
                    $record.updatedAt = [DateTimeOffset]::UtcNow.ToString('o')
                    Write-Supervision $record
                    Add-SupervisionLog $Assignment ("blocked: $($_.Exception.Message)")
                    break
                }
                } finally {$guard.Dispose()}
                Start-Sleep -Seconds ([math]::Max(2, $PollSeconds))
            }
        } finally {
            Exit-RunnerLock $Assignment $token
        }
    }
    default { throw 'Unknown supervision action.' }
}
