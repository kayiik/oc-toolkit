param([Parameter(Mandatory)][string]$RuntimeRoot)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$runtime = [IO.Path]::GetFullPath($RuntimeRoot)
$coord = Join-Path $runtime 'bin\coord.ps1'
$supervisor = Join-Path $runtime 'bin\supervise.ps1'
$mock = Join-Path $runtime 'tests\mock-server.ps1'
$mockText = Get-Content -LiteralPath $mock -Raw
$mockDir = [regex]::Match($mockText, "directory = '([^']+)' ".Trim()).Groups[1].Value
if (-not $mockDir) { throw 'Mock directory fixture missing' }
$runRoot = Join-Path $PSScriptRoot ('supervisor-test-' + [guid]::NewGuid().ToString('N'))
[IO.Directory]::CreateDirectory($runRoot) | Out-Null
$checks = [Collections.Generic.List[object]]::new()
$probe = [Net.Sockets.TcpListener]::new([Net.IPAddress]::Loopback, 0)
$probe.Start(); $port = ([Net.IPEndPoint]$probe.LocalEndpoint).Port; $probe.Stop()
$env:COORD_TEST_PASSWORD = 'test-only'

function Check([string]$Name, [bool]$Passed, [string]$Detail = '') {
    $checks.Add([pscustomobject]@{ name = $Name; passed = $Passed; detail = $Detail })
    Write-Host ($(if ($Passed) { 'PASS ' } else { 'FAIL ' }) + $Name + $(if ($Detail) { ': ' + $Detail } else { '' }))
}

function New-Task([string]$Id, [string]$Status = 'active') {
    $task = [ordered]@{
        schemaVersion = 1; taskId = $Id; lane = 'alpha'; role = 'isolated test'; ownership = 'test fixtures'; outcome = 'test only'; acceptance = 'local assertions'; constraints = 'no real sessions'; summary = 'mock-only supervision regression'; detailPath = (Join-Path $runRoot 'detail.txt'); status = $Status; createdAt = [DateTimeOffset]::UtcNow.ToString('o'); updatedAt = [DateTimeOffset]::UtcNow.ToString('o'); terminalAt = $null; note = $null
        coordinator = @{ sessionId = 'ses_existing'; directory = $mockDir }; laneRoute = @{ sessionId = 'ses_new'; directory = $mockDir }; dispatchReceipt = $null; dispatchState = 'test-fixture'
    }
    $taskDir = Join-Path $runRoot '.coordination\assignments'
    [IO.Directory]::CreateDirectory($taskDir) | Out-Null
    [IO.File]::WriteAllText((Join-Path $taskDir ($Id + '.json')), ($task | ConvertTo-Json -Depth 10))
}

$start = [Diagnostics.ProcessStartInfo]::new()
$start.FileName = (Get-Command pwsh).Source
$start.UseShellExecute = $true
$start.WindowStyle = [Diagnostics.ProcessWindowStyle]::Hidden
foreach ($arg in @('-NoProfile', '-File', $mock, '-Port', [string]$port)) { $start.ArgumentList.Add($arg) }
$server = [Diagnostics.Process]::Start($start)
try {
    $ready = $false
    for ($i = 0; $i -lt 30; $i++) {
        try { Invoke-RestMethod "http://127.0.0.1:$port/health" -NoProxy -MaximumRedirection 0 -TimeoutSec 1 | Out-Null; $ready = $true; break } catch { Start-Sleep -Milliseconds 100 }
    }
    if (-not $ready) { throw 'Isolated mock server did not start' }
    & $coord init -Root $runRoot -CoordinatorSession ses_existing -CoordinatorDirectory $mockDir -Server "http://127.0.0.1:$port" -ServerUsername mock-user -PasswordEnv COORD_TEST_PASSWORD | Out-Null
    & $coord new -Root $runRoot -Lane alpha -Role 'test lane' -Directory $mockDir -Title 'isolated mock lane' | Out-Null

    New-Task 'public-binding'
    $expiry = [DateTimeOffset]::UtcNow.AddHours(2).ToString('o')
    $expiryRequired = $false
    try { & $supervisor arm -Root $runRoot -Assignment public-binding -MaxWakes 1 | Out-Null } catch { $expiryRequired = $_.Exception.Message -match 'requires -ExpiresAt' }
    Check 'Public arm requires expiry even with a wake budget' $expiryRequired
    $armed = $false
    try {
        $result = & $supervisor arm -Root $runRoot -Assignment public-binding -MaxWakes 1 -ExpiresAt $expiry | ConvertFrom-Json -DateKind String
        $armed = ($result.taskId -eq 'public-binding' -and $result.state -eq 'armed' -and -not $result.watcherRunning)
        Check 'Public arm preserves task ID and parsed task object' $armed
        $record = Get-Content -Raw (Join-Path $runRoot '.coordination\supervision\public-binding.json') | ConvertFrom-Json
        Check 'Public arm defaults to 30-minute coordinator and lane cadence' ($record.coordinatorCadenceMinutes -eq 30 -and $record.laneCadenceMinutes -eq 30)
        $duplicateRefused = $false
        try { & $supervisor arm -Root $runRoot -Assignment public-binding -MaxWakes 1 -ExpiresAt $expiry -Force | Out-Null } catch { $duplicateRefused = $_.Exception.Message -match 'already armed' }
        Check 'Duplicate active arm refuses even force override' $duplicateRefused
    } catch { Check 'Public arm preserves task ID and parsed task object' $false $_.Exception.Message }
    if ($armed) {
        try {
            $before = @(Get-ChildItem -LiteralPath (Join-Path $runRoot '.coordination\dispatch') -File).Count
            $one = & $supervisor once -Root $runRoot -Assignment public-binding -ForceDue -Target all | ConvertFrom-Json -DateKind String
            $after = @(Get-ChildItem -LiteralPath (Join-Path $runRoot '.coordination\dispatch') -File).Count
            Check 'Public once wakes at most one target for MaxWakes=1' ($one.wakeCount -eq 1 -and @($one.woke).Count -eq 1) ('observed ' + $one.wakeCount)
            Check 'Exactly one mock dispatch receipt is produced' (($after - $before) -eq 1) ('dispatches ' + ($after - $before))
            $refused = $false
            try { & $supervisor once -Root $runRoot -Assignment public-binding -ForceDue -Target all | Out-Null } catch { $refused = $_.Exception.Message -match 'exhausted' }
            Check 'Exhausted budget refuses another public once' $refused
        } catch { Check 'Public once runtime path' $false $_.Exception.Message }

        New-Task 'public-awaiting' 'done'
        try {
            & $supervisor arm -Root $runRoot -Assignment public-awaiting -Phase awaiting -AwaitingCadenceMinutes 240 -MaxWakes 3 -ExpiresAt $expiry | Out-Null
            $before = [DateTimeOffset]::UtcNow
            $result = & $supervisor once -Root $runRoot -Assignment public-awaiting -ForceDue -Target coordinator | ConvertFrom-Json -DateKind String
            $minutes = ([DateTimeOffset]::Parse($result.nextCoordinatorAt) - $before).TotalMinutes
            Check 'Public awaiting wake retains the agreed 240m interval' ([math]::Abs($minutes - 240) -lt 1) ('observed ' + [math]::Round($minutes) + 'm')
        } catch { Check 'Public awaiting wake retains the agreed 240m interval' $false $_.Exception.Message }
    }

    New-Task 'runner-lifecycle'
    try {
        & $supervisor arm -Root $runRoot -Assignment runner-lifecycle -MaxWakes 3 -ExpiresAt $expiry | Out-Null
        $recordPath = Join-Path $runRoot '.coordination\supervision\runner-lifecycle.json'
        $record = Get-Content -Raw $recordPath | ConvertFrom-Json
        $record.nextCoordinatorAt = [DateTimeOffset]::UtcNow.AddSeconds(-1).ToString('o')
        $record.nextLaneAt = [DateTimeOffset]::UtcNow.AddHours(1).ToString('o')
        [IO.File]::WriteAllText($recordPath, ($record | ConvertTo-Json -Depth 30), [Text.UTF8Encoding]::new($false))
        $started = & $supervisor start -Root $runRoot -Assignment runner-lifecycle -PollSeconds 2 | ConvertFrom-Json -DateKind String
        $observed = $null
        $deadline=[DateTimeOffset]::UtcNow.AddSeconds(30)
        do {
            $observed = & $supervisor status -Root $runRoot -Assignment runner-lifecycle | ConvertFrom-Json -DateKind String
            $pending=$observed.pending.coordinator
            if (($pending -and $pending.state -in @('accepted','accepted-reconciled')) -or $observed.state -in @('blocked','terminal','exhausted')) { break }
            Start-Sleep -Milliseconds 200
        } while([DateTimeOffset]::UtcNow -lt $deadline)
        $delivered=Invoke-RestMethod ("http://127.0.0.1:$port/test/message-count?session=ses_existing&contains="+[uri]::EscapeDataString('assignment runner-lifecycle')) -NoProxy -TimeoutSec 2
        $accepted=$observed.pending.coordinator -and $observed.pending.coordinator.state -in @('accepted','accepted-reconciled')
        Check 'Timer runner acquires a live lock and dispatches through the isolated mock' ($started.state -eq 'running' -and $observed.watcherRunning -and $observed.finite.wakeCount -eq 1 -and $accepted -and $delivered.count -eq 1) ("state=$($observed.state) wakeCount=$($observed.finite.wakeCount) nativeMessages=$($delivered.count) error=$($observed.lastError)")
        $stopped = & $supervisor stop -Root $runRoot -Assignment runner-lifecycle | ConvertFrom-Json -DateKind String
        Check 'Timer runner stops cleanly after isolated lifecycle test' ($stopped.state -eq 'stopped' -and -not $stopped.watcherRunning)
    } catch { Check 'Timer runner lifecycle' $false $_.Exception.Message }

    $ast = [Management.Automation.Language.Parser]::ParseFile($supervisor, [ref]$null, [ref]$null)
    $function = $ast.FindAll({ param($node) $node -is [Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq 'Invoke-SupervisionCycle' }, $true)
    if (@($function).Count -ne 1) { throw 'Expected one cycle function' }
    Invoke-Expression $function[0].Extent.Text
    $coordAst = [Management.Automation.Language.Parser]::ParseFile($coord, [ref]$null, [ref]$null)
    $activityFunction = $coordAst.FindAll({ param($node) $node -is [Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq 'Get-Activity' }, $true)
    if (@($activityFunction).Count -ne 1) { throw 'Expected one activity function' }
    Invoke-Expression $activityFunction[0].Extent.Text
    function Assert-Session { param($Config, $Id, $Directory) [pscustomobject]@{ title = 'fixture' } }
    function Invoke-Api {
        param($Config, $Method, $Path, $Directory, $Body)
        if ($Path -eq '/session/ses_fixture') { return [pscustomobject]@{ time = [pscustomobject]@{} } }
        if ($Path -like '/session/*/message*') { return $script:fixtureMessages }
        throw "Unexpected fixture route: $Path"
    }
    $script:fixtureMessages = @(
        [pscustomobject]@{ info = [pscustomobject]@{ role = 'user'; time = [pscustomobject]@{ created = 1000 } }; parts = @([pscustomobject]@{ type = 'text'; text = 'wake-marker' }) },
        [pscustomobject]@{ info = [pscustomobject]@{ role = 'assistant'; finish = 'tool-calls'; time = [pscustomobject]@{ created = 2000 } }; parts = @([pscustomobject]@{ type = 'tool'; tool = 'read'; state = [pscustomobject]@{ status = 'permission' } }) }
    )
    $activity = Get-Activity $null 'ses_fixture' $mockDir 'wake-marker'
    Check 'Permission-wait tool prevents wake and is not a completed answer' (-not $activity.safeToWake -and @($activity.pendingTools) -contains 'read' -and $activity.answeredAfterWake -eq $false)
    $script:fixtureMessages[1].parts[0].state.status = 'completed'
    $script:fixtureMessages[1].info.finish = 'stop'
    $activity = Get-Activity $null 'ses_fixture' $mockDir 'wake-marker'
    Check 'Completed tool permits wake and counts as a completed answer' ($activity.safeToWake -and @($activity.pendingTools).Count -eq 0 -and $activity.answeredAfterWake -eq $true)
    $script:fixtureMessages[1].info.PSObject.Properties.Remove('finish')
    $script:fixtureMessages[1].parts = @([pscustomobject]@{ type = 'text'; text = 'Partial response' })
    $activity = Get-Activity $null 'ses_fixture' $mockDir 'wake-marker'
    Check 'Text with no finish is not treated as a completed answer' ($activity.answeredAfterWake -eq $false)
    $script:fixtureMessages[1].info | Add-Member -NotePropertyName finish -NotePropertyValue 'stop'
    $script:fixtureMessages[1].parts = @([pscustomobject]@{ type = 'tool'; tool = 'read'; state = [pscustomobject]@{ status = 'completed' } })
    $script:activityMode = 'idle'
    function Get-TargetActivity { param($Record, $Role) if ($script:activityMode -eq 'fixture') { return Get-Activity $null 'ses_fixture' $mockDir 'wake-marker' }; [pscustomobject]@{ safeToWake = ($script:activityMode -eq 'idle'); pendingTools = @(); state = $script:activityMode; answeredAfterWake = $false } }
    function Send-Wake { param($Record, $Assignment, $Role) [pscustomobject]@{ state = 'accepted'; receipt = 'mock-only'; marker = 'mock-only'; answered = $false } }
    function New-Record([string]$Phase = 'active') {
        [pscustomobject]@{ phase = $Phase; status = 'armed'; expiresAt = [DateTimeOffset]::UtcNow.AddHours(2).ToString('o'); maxWakes = 1; wakeCount = 0; coordinatorWakeCount = 0; laneWakeCount = 0; pendingCoordinator = $null; pendingLane = $null; nextCoordinatorAt = [DateTimeOffset]::UtcNow.ToString('o'); nextLaneAt = [DateTimeOffset]::UtcNow.ToString('o'); coordinatorCadenceMinutes = 30; laneCadenceMinutes = 15; awaitingCadenceMinutes = 240; lastWakeAt = $null; lastWakeRole = $null; lastCycleAt = $null; updatedAt = $null; lastSkip = $null; stoppedAt = $null }
    }
    $record = New-Record
    $task = [pscustomobject]@{ status = 'active' }
    $cycle = Invoke-SupervisionCycle $record $task -ForceDue -Target all
    Check 'Shared cycle budget cannot overshoot when both targets are due' ($cycle.record.wakeCount -le 1) ('observed ' + $cycle.record.wakeCount)
    $record = New-Record; $record.maxWakes = 2; $script:activityMode = 'fixture'
    $record.pendingCoordinator = [pscustomobject]@{ answered = $false }
    $script:fixtureMessages[1].info.PSObject.Properties.Remove('finish')
    $script:fixtureMessages[1].parts = @([pscustomobject]@{ type = 'text'; text = 'Partial response' })
    $cycle = Invoke-SupervisionCycle $record $task -ForceDue -Target coordinator
    Check 'Unfinished text preserves the pending wake and cannot dispatch another' ($cycle.record.wakeCount -eq 0 -and $null -ne $cycle.record.pendingCoordinator -and @($cycle.skipped) -contains 'coordinator:pending_unanswered')
    $record.pendingCoordinator = $null
    $script:fixtureMessages[1].info | Add-Member -NotePropertyName finish -NotePropertyValue 'tool-calls'
    $script:fixtureMessages[1].parts = @([pscustomobject]@{ type = 'tool'; tool = 'read'; state = [pscustomobject]@{ status = 'permission' } })
    $cycle = Invoke-SupervisionCycle $record $task -ForceDue -Target coordinator
    Check 'Permission-wait cycle skips dispatch without spending wake budget' ($cycle.record.wakeCount -eq 0 -and @($cycle.woke).Count -eq 0 -and @($cycle.skipped) -contains 'coordinator:waiting_tool:read')
    $script:fixtureMessages[1].parts[0].state.status = 'completed'
    $script:fixtureMessages[1].info.finish = 'stop'
    $cycle = Invoke-SupervisionCycle $cycle.record $task -ForceDue -Target coordinator
    Check 'Resolved permission-wait permits the next due wake' ($cycle.record.wakeCount -eq 1 -and @($cycle.woke) -contains 'coordinator')
    foreach ($mode in @('idle', 'pending', 'busy')) {
        $record = New-Record 'awaiting'; $record.maxWakes = 3
        if ($mode -eq 'pending') { $record.pendingCoordinator = [pscustomobject]@{ answered = $false } }
        $script:activityMode = if ($mode -eq 'busy') { 'busy' } else { 'idle' }
        $task = [pscustomobject]@{ status = 'done' }
        $before = [DateTimeOffset]::UtcNow
        $cycle = Invoke-SupervisionCycle $record $task -ForceDue -Target coordinator
        $minutes = ([DateTimeOffset]::Parse($cycle.record.nextCoordinatorAt) - $before).TotalMinutes
        Check ('Awaiting interval remains 240m after ' + $mode + ' cycle') ([math]::Abs($minutes - 240) -lt 1) ('observed ' + [math]::Round($minutes) + 'm')
    }
} finally {
    foreach ($taskId in @('public-binding', 'public-awaiting', 'runner-lifecycle')) {
        try {
            if (Test-Path -LiteralPath (Join-Path $runRoot ('.coordination\supervision\' + $taskId + '.json'))) {
                & $supervisor stop -Root $runRoot -Assignment $taskId | Out-Null
            }
        } catch {}
    }
    try { Invoke-RestMethod "http://127.0.0.1:$port/shutdown" -NoProxy -MaximumRedirection 0 -TimeoutSec 2 | Out-Null } catch {}
    if (-not $server.HasExited) { Stop-Process -Id $server.Id -Force }
    $resolved = [IO.Path]::GetFullPath($runRoot)
    $expected = [IO.Path]::GetFullPath($PSScriptRoot).TrimEnd('\') + '\supervisor-test-'
    if (-not $resolved.StartsWith($expected, [StringComparison]::OrdinalIgnoreCase)) { throw 'Cleanup target escaped isolated test root' }
    Remove-Item -LiteralPath $resolved -Recurse -Force
    Remove-Item Env:COORD_TEST_PASSWORD -ErrorAction SilentlyContinue
}
$failed = @($checks | Where-Object { -not $_.passed }).Count
Write-Host ('Supervisor regressions: ' + ($checks.Count - $failed) + ' passed, ' + $failed + ' failed')
if ($failed) { exit 1 }
