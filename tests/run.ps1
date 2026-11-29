[CmdletBinding()]
param()

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$repo = Split-Path -Parent $PSScriptRoot
$coord = Join-Path $repo 'bin\coord.ps1'
$portProbe = [Net.Sockets.TcpListener]::new([Net.IPAddress]::Loopback, 0)
$portProbe.Start()
$port = ([Net.IPEndPoint]$portProbe.LocalEndpoint).Port
$portProbe.Stop()
$temp = Join-Path ([IO.Path]::GetTempPath()) ('coord-toolkit-test-' + [guid]::NewGuid().ToString('N'))
[IO.Directory]::CreateDirectory($temp) | Out-Null
$env:COORD_TEST_PASSWORD = 'test-only'

function Assert([bool]$Condition, [string]$Message) {
    if (-not $Condition) { throw "ASSERTION FAILED: $Message" }
}

$serverStart = [Diagnostics.ProcessStartInfo]::new()
$serverStart.FileName = (Get-Command pwsh).Source
$serverStart.UseShellExecute = $true
$serverStart.WindowStyle = [Diagnostics.ProcessWindowStyle]::Hidden
foreach ($argument in @('-NoProfile', '-File', (Join-Path $PSScriptRoot 'mock-server.ps1'), '-Port', [string]$port)) { $serverStart.ArgumentList.Add($argument) }
$server = [Diagnostics.Process]::Start($serverStart)
try {
    $ready = $false
    for ($i = 0; $i -lt 30; $i++) {
        try { Invoke-RestMethod "http://127.0.0.1:$port/health" -TimeoutSec 1 | Out-Null; $ready = $true; break } catch { Start-Sleep -Milliseconds 100 }
    }
    Assert $ready 'mock server did not start'
    $collisionRoot = Join-Path $temp 'occupied'
    [IO.Directory]::CreateDirectory((Join-Path $collisionRoot '.coordination')) | Out-Null
    [IO.File]::WriteAllText((Join-Path $collisionRoot '.coordination\existing.txt'), 'preserve')
    $count = (Invoke-RestMethod "http://127.0.0.1:$port/test/creation-count" -NoProxy).count
    $collision = $false
    try { & $coord init-new -Root $collisionRoot -CoordinatorDirectory 'C:\mock coordinator' -Server "http://127.0.0.1:$port" -ServerUsername 'mock-user' -PasswordEnv 'COORD_TEST_PASSWORD' | Out-Null } catch { $collision = $_.Exception.Message -match 'not empty' }
    $badConfig = $false
    try { & $coord init-new -Root (Join-Path $temp 'missing-password') -CoordinatorDirectory 'C:\mock coordinator' -Server "http://127.0.0.1:$port" -ServerUsername 'mock-user' -PasswordEnv 'COORD_MISSING_FIXTURE' | Out-Null } catch { $badConfig = $true }
    Assert ($collision -and $badConfig -and (Invoke-RestMethod "http://127.0.0.1:$port/test/creation-count" -NoProxy).count -eq $count -and (Get-Content -Raw (Join-Path $collisionRoot '.coordination\existing.txt')) -eq 'preserve') 'occupied state and missing credentials refuse before creation'
    $raceRoot = Join-Path $temp 'concurrent-init'
    $starts = @()
    foreach ($n in 1..2) {
        $psi = [Diagnostics.ProcessStartInfo]::new()
        $psi.FileName = (Get-Command pwsh).Source; $psi.UseShellExecute = $false; $psi.CreateNoWindow = $true
        foreach ($arg in @('-NoProfile','-File',$coord,'init-new','-Root',$raceRoot,'-CoordinatorDirectory','C:\mock coordinator','-Server',"http://127.0.0.1:$port",'-ServerUsername','mock-user','-PasswordEnv','COORD_TEST_PASSWORD')) { $psi.ArgumentList.Add($arg) }
        $starts += [Diagnostics.Process]::Start($psi)
    }
    foreach ($process in $starts) { if (-not $process.WaitForExit(30000)) { $process.Kill(); throw 'Concurrent init fixture timed out' } }
    Assert (@($starts | Where-Object ExitCode -eq 0).Count -eq 1 -and (Invoke-RestMethod "http://127.0.0.1:$port/test/creation-count" -NoProxy).count -eq ($count + 1)) 'concurrent init-new calls serialize and create exactly one session'
    $validationRoot = Join-Path $temp 'validation-failure'
    Invoke-RestMethod "http://127.0.0.1:$port/test/validation-503?count=1" -NoProxy | Out-Null
    $validationFailed = $false
    try { & $coord init-new -Root $validationRoot -CoordinatorDirectory 'C:\mock coordinator' -Server "http://127.0.0.1:$port" -ServerUsername 'mock-user' -PasswordEnv 'COORD_TEST_PASSWORD' | Out-Null } catch { $validationFailed = $_.Exception.Message -match "session 'ses_new' was created" }
    Assert ($validationFailed -and (Get-Content -Raw (Join-Path $validationRoot '.coordination\coordinator-creation.json') | ConvertFrom-Json).sessionId -eq 'ses_new') 'post-creation validation failure records the exact recovery session'
    $wrongRecovery = $false
    try { & $coord init -Root $validationRoot -CoordinatorSession 'ses_existing' -CoordinatorDirectory 'C:\mock coordinator' -Server "http://127.0.0.1:$port" -ServerUsername 'mock-user' -PasswordEnv 'COORD_TEST_PASSWORD' | Out-Null } catch { $wrongRecovery = $_.Exception.Message -match 'Recovery must use' }
    Assert $wrongRecovery 'recovery refuses a session ID that differs from the known creation record'
    $emptyTarget = Join-Path $temp 'recovery-link-target'
    [IO.Directory]::CreateDirectory($emptyTarget) | Out-Null
    $linkedRecovery = Join-Path $validationRoot '.coordination\dispatch'
    New-Item -ItemType Junction -Path $linkedRecovery -Target $emptyTarget | Out-Null
    try {
        $linkedRejected = $false
        try { & $coord init -Root $validationRoot -CoordinatorSession 'ses_new' -CoordinatorDirectory 'C:\mock coordinator' -Server "http://127.0.0.1:$port" -ServerUsername 'mock-user' -PasswordEnv 'COORD_TEST_PASSWORD' | Out-Null } catch { $linkedRejected = $_.Exception.Message -match 'Linked lifecycle' }
        Assert $linkedRejected 'recovery refuses an empty linked state directory'
    } finally { [IO.Directory]::Delete($linkedRecovery) }
    & $coord init -Root $validationRoot -CoordinatorSession 'ses_new' -CoordinatorDirectory 'C:\mock coordinator' -Server "http://127.0.0.1:$port" -ServerUsername 'mock-user' -PasswordEnv 'COORD_TEST_PASSWORD' | Out-Null
    $newRoot = Join-Path $temp 'new-coordinator'
    $newCoordinator = & $coord init-new -Root $newRoot -CoordinatorDirectory 'C:\mock coordinator' -Server "http://127.0.0.1:$port" -ServerUsername 'mock-user' -PasswordEnv 'COORD_TEST_PASSWORD' | ConvertFrom-Json
    Assert ($newCoordinator.sessionId -eq 'ses_new' -and $newCoordinator.attach.Contains("--session 'ses_new'") -and (Test-Path -LiteralPath $newCoordinator.config)) 'init-new creates, saves and provides an attach command'
    $count = (Invoke-RestMethod "http://127.0.0.1:$port/test/creation-count" -NoProxy).count
    $duplicate = $false
    try { & $coord init-new -Root $newRoot -CoordinatorDirectory 'C:\mock coordinator' -Server "http://127.0.0.1:$port" -ServerUsername 'mock-user' -PasswordEnv 'COORD_TEST_PASSWORD' | Out-Null } catch { $duplicate = $true }
    Assert ($duplicate -and (Invoke-RestMethod "http://127.0.0.1:$port/test/creation-count" -NoProxy).count -eq $count) 'existing config refuses another coordinator creation before POST'
    $unknownRoot = Join-Path $temp 'unknown-coordinator'
    Invoke-RestMethod "http://127.0.0.1:$port/test/creation-503?count=1" -NoProxy | Out-Null
    $unknown = $false
    try { & $coord init-new -Root $unknownRoot -CoordinatorDirectory 'C:\mock coordinator' -Server "http://127.0.0.1:$port" -ServerUsername 'mock-user' -PasswordEnv 'COORD_TEST_PASSWORD' | Out-Null } catch { $unknown = $_.Exception.Message -match 'outcome may be unknown' }
    $count = (Invoke-RestMethod "http://127.0.0.1:$port/test/creation-count" -NoProxy).count
    $refused = $false
    try { & $coord init-new -Root $unknownRoot -CoordinatorDirectory 'C:\mock coordinator' -Server "http://127.0.0.1:$port" -ServerUsername 'mock-user' -PasswordEnv 'COORD_TEST_PASSWORD' | Out-Null } catch { $refused = $_.Exception.Message -match 'already attempted' }
    Assert ($unknown -and $refused -and (Invoke-RestMethod "http://127.0.0.1:$port/test/creation-count" -NoProxy).count -eq $count) 'uncertain creation persists intent and never retries POST'
    & $coord init -Root $unknownRoot -CoordinatorSession 'ses_new' -CoordinatorDirectory 'C:\mock coordinator' -Server "http://127.0.0.1:$port" -ServerUsername 'mock-user' -PasswordEnv 'COORD_TEST_PASSWORD' | Out-Null
    Assert (Test-Path -LiteralPath (Join-Path $unknownRoot '.coordination\config.json')) 'an independently identified session can be adopted after uncertain creation'
    $laneRoot = Join-Path $temp 'lane-recovery'
    & $coord init -Root $laneRoot -CoordinatorSession 'ses_controller' -CoordinatorDirectory 'C:\mock coordinator' -Server "http://127.0.0.1:$port" -ServerUsername 'mock-user' -PasswordEnv 'COORD_TEST_PASSWORD' | Out-Null
    Invoke-RestMethod "http://127.0.0.1:$port/test/creation-503?count=1" -NoProxy | Out-Null
    $laneUnknown = $false
    try { & $coord new -Root $laneRoot -Lane recover -Role 'worker' -Directory 'C:\lane recovery' | Out-Null } catch { $laneUnknown = $_.Exception.Message -match 'may have succeeded' }
    $count = (Invoke-RestMethod "http://127.0.0.1:$port/test/creation-count" -NoProxy).count
    $laneRetryRefused = $false
    try { & $coord new -Root $laneRoot -Lane recover -Role 'worker' -Directory 'C:\lane recovery' | Out-Null } catch { $laneRetryRefused = $_.Exception.Message -match 'already attempted' }
    $laneWrongRoute = $false
    try { & $coord adopt -Root $laneRoot -Lane recover -Role 'worker' -Directory 'C:\wrong' -Session 'ses_new' | Out-Null } catch { $laneWrongRoute = $_.Exception.Message -match 'Recovery must use' }
    Assert ($laneUnknown -and $laneRetryRefused -and $laneWrongRoute -and (Invoke-RestMethod "http://127.0.0.1:$port/test/creation-count" -NoProxy).count -eq $count) 'uncertain lane creation refuses retry and mismatched recovery'
    & $coord adopt -Root $laneRoot -Lane recover -Role 'worker' -Directory 'C:\lane recovery' -Session 'ses_new' | Out-Null
    Assert ((Get-Content -Raw (Join-Path $laneRoot '.coordination\lane-creation\recover.json') | ConvertFrom-Json).state -eq 'resolved') 'exact identified lane can be adopted and its intent resolved'
    Invoke-RestMethod "http://127.0.0.1:$port/test/validation-503?count=1" -NoProxy | Out-Null
    $laneValidationFailed = $false
    try { & $coord new -Root $laneRoot -Lane failed-validation -Role worker -Directory 'C:\lane validation' | Out-Null } catch { $laneValidationFailed = $_.Exception.Message -match 'may have succeeded' }
    $wrongLaneId = $false
    try { & $coord adopt -Root $laneRoot -Lane failed-validation -Role worker -Directory 'C:\lane validation' -Session 'ses_existing' | Out-Null } catch { $wrongLaneId = $_.Exception.Message -match 'Recovery must use' }
    Assert ($laneValidationFailed -and $wrongLaneId -and (Get-Content -Raw (Join-Path $laneRoot '.coordination\lane-creation\failed-validation.json') | ConvertFrom-Json).sessionId -eq 'ses_new') 'validation failure records and enforces the known lane session ID'
    & $coord init -Root $temp -CoordinatorSession 'ses_controller' -CoordinatorDirectory 'C:\mock coordinator' -Server "http://127.0.0.1:$port" -ServerUsername 'mock-user' -PasswordEnv 'COORD_TEST_PASSWORD' | Out-Null
    $configPath = Join-Path $temp '.coordination\config.json'
    $config = Get-Content -Raw $configPath | ConvertFrom-Json
    Assert ($config.server.username -eq 'mock-user' -and $config.server.passwordEnv -eq 'COORD_TEST_PASSWORD') 'init must persist custom credential references without secret values'
    $validConfigJson = Get-Content -Raw $configPath
    $config | Add-Member -NotePropertyName unexpected -NotePropertyValue $true
    [IO.File]::WriteAllText($configPath, ($config | ConvertTo-Json -Depth 20))
    $invalidConfigRejected = $false
    try { & $coord status -Root $temp -Json | Out-Null } catch { $invalidConfigRejected = $true }
    Assert $invalidConfigRejected 'runtime must enforce the shipped schema and reject extra config fields'
    [IO.File]::WriteAllText($configPath, $validConfigJson)

    $discovered = & $coord discover -Root $temp -Directory 'C:\mock lane ü' -Json | ConvertFrom-Json
    Assert (@($discovered).Count -eq 1) 'discover must exclude child sessions'
    $wrongDirectoryRejected = $false
    try { & $coord adopt -Root $temp -Lane wrong -Role test -Directory 'C:\wrong directory' -Session ses_existing | Out-Null } catch { $wrongDirectoryRejected = $true }
    Assert $wrongDirectoryRejected 'adoption must reject a session outside the exact directory'
    & $coord adopt -Root $temp -Lane build -Role 'build only' -Directory 'C:\mock lane ü' -Session ses_existing | Out-Null
    $attach = & $coord attach -Root $temp -Lane build
    Assert ($attach -eq "opencode --server 'http://127.0.0.1:$port' --session 'ses_existing' 'C:\mock lane ü'") 'attach command must use the supported v2 form and quote exact arguments'
    $created = & $coord new -Root $temp -Lane fresh -Role 'new lane' -Directory 'C:\mock lane ü' -Title 'Fresh worker' | ConvertFrom-Json
    Assert ($created.sessionId -eq 'ses_new' -and $created.attach.Contains("--session 'ses_new'")) 'new must create, validate, pin, and return an attachment command'

    $sent = & $coord send -Root $temp -Lane build -Text 'Unicode café 漢字' | ConvertFrom-Json
    Assert ($sent.state -eq 'accepted') 'active send must be accepted'
    Assert (Test-Path -LiteralPath $sent.receipt) 'dispatch receipt must exist'
    $quiet = & $coord send -Root $temp -Lane build -Quiet -Text 'FYI only' | ConvertFrom-Json
    Assert ($quiet.quiet -eq $true) 'quiet receipt must record context-only delivery'
    $brief = Join-Path $temp 'assignment-detail.md'
    [IO.File]::WriteAllText($brief, '# Assignment detail')
    $assigned = & $coord assign -Root $temp -Lane build -TaskId 'api-contract' -Role 'test worker' -Ownership 'mock API files' -Outcome 'tested mock contract' -Acceptance 'isolated assertion passes' -Constraints 'no external actions' -Summary 'Use the brief pointer.' -DetailPath $brief | ConvertFrom-Json
    $task = Get-Content -Raw $assigned.assignment | ConvertFrom-Json
    Assert ($assigned.status -eq 'active' -and $task.detailPath -eq $brief -and $task.dispatchState -eq 'accepted' -and $assigned.supervision.state -eq 'running' -and $assigned.supervision.expiresAt) 'assign must persist an accepted bounded brief pointer and start finite supervision'
    $supervision = Get-Content -Raw (Join-Path $temp '.coordination\supervision\api-contract.json') | ConvertFrom-Json
    Assert ($supervision.coordinatorCadenceMinutes -eq 30 -and $supervision.laneCadenceMinutes -eq 30 -and $supervision.expiresAt) 'packaged assign uses 30-minute dual cadence and finite expiry'
    $reportPath = Join-Path $temp 'lane-report.md'
    [IO.File]::WriteAllText($reportPath, '# Isolated lane report')
    $reported = & $coord report -Root $temp -TaskId 'api-contract' -Status done -Summary 'Mock assignment complete.' -DetailPath $reportPath | ConvertFrom-Json
    $task = Get-Content -Raw $assigned.assignment | ConvertFrom-Json
    Assert ($reported.dispatch.state -eq 'accepted' -and $reported.supervisionStopped -and $task.status -eq 'done' -and $task.report.detailPath -eq $reportPath) 'terminal report must persist state, notify coordinator, and stop its runner'
    $optedOut = & $coord assign -Root $temp -Lane build -TaskId 'manual-watch' -Role 'test worker' -Ownership 'mock API files' -Outcome 'manual only' -Acceptance 'isolated assertion passes' -Constraints 'no external actions' -Summary 'Opt out in isolated test.' -DetailPath $brief -NoSupervision | ConvertFrom-Json
    Assert ($optedOut.supervision.state -eq 'disabled') 'explicit opt-out must disable automatic supervision'
    $unavailable = & $coord assign -Root $temp -Lane build -TaskId 'report-validation' -Role 'test worker' -Ownership 'mock API files' -Outcome 'persistent terminal report' -Acceptance 'isolated assertion passes' -Constraints 'no external actions' -Summary 'Exercise unavailable coordinator validation.' -DetailPath $brief | ConvertFrom-Json
    Invoke-RestMethod "http://127.0.0.1:$port/test/validation-503?count=1" -NoProxy | Out-Null
    $deferredReport = & $coord report -Root $temp -TaskId 'report-validation' -Status blocked -Summary 'Coordinator validation is temporarily unavailable.' -DetailPath $reportPath | ConvertFrom-Json
    $deferredTask = Get-Content -Raw $unavailable.assignment | ConvertFrom-Json
    $deferredSupervision = Get-Content -Raw (Join-Path $temp '.coordination\supervision\report-validation.json') | ConvertFrom-Json
    $reportNeedle = [uri]::EscapeDataString('task: report-validation')
    $beforeRetryCount = Invoke-RestMethod "http://127.0.0.1:$port/test/message-count?session=ses_controller&contains=$reportNeedle" -NoProxy
    Assert ($deferredReport.dispatch.state -eq 'pending-validation' -and $deferredReport.supervisionStopped -and $deferredTask.status -eq 'blocked' -and $deferredTask.report.dispatchState -eq 'pending-validation' -and $deferredTask.report.validationState -eq 'unavailable' -and $deferredSupervision.status -eq 'stopped' -and $beforeRetryCount.count -eq 0) 'terminal report must persist and stop supervision before an unavailable route validation without sending'
    $retriedReport = & $coord report-retry -Root $temp -TaskId 'report-validation' | ConvertFrom-Json
    $deferredTask = Get-Content -Raw $unavailable.assignment | ConvertFrom-Json
    $afterRetryCount = Invoke-RestMethod "http://127.0.0.1:$port/test/message-count?session=ses_controller&contains=$reportNeedle" -NoProxy
    $duplicateRejected = $false
    try { & $coord report-retry -Root $temp -TaskId 'report-validation' | Out-Null } catch { $duplicateRejected = $_.Exception.Message -match 'already accepted' }
    Assert ($retriedReport.dispatch.state -eq 'accepted' -and $deferredTask.report.dispatchState -eq 'accepted' -and $deferredTask.report.validationState -eq 'validated' -and $afterRetryCount.count -eq 1 -and $duplicateRejected) ('explicit retry must validate, notify once, and refuse accepted duplicate delivery: dispatch=' + $retriedReport.dispatch.state + ', saved=' + $deferredTask.report.dispatchState + ', validation=' + $deferredTask.report.validationState + ', count=' + $afterRetryCount.count + ', duplicateRejected=' + $duplicateRejected)
    $activity = & $coord activity -Root $temp -Session ses_existing -Directory 'C:\mock lane ü' | ConvertFrom-Json
    Assert ($activity.state -eq 'idle' -and $activity.safeToWake) 'activity must identify an idle route safe for a first wake'

    $config = Get-Content -Raw $configPath | ConvertFrom-Json
    $config.policy.requestTimeoutSeconds = 1
    [IO.File]::WriteAllText($configPath, ($config | ConvertTo-Json -Depth 20), [Text.UTF8Encoding]::new($false))
    $timed = & $coord send -Root $temp -Lane build -Text 'simulate-timeout' | ConvertFrom-Json
    Assert ($timed.state -in @('accepted-reconciled', 'unknown')) 'timeout must never be reported as definite nondelivery'
    $reconciled = & $coord reconcile -Root $temp -ReceiptPath $timed.receipt | ConvertFrom-Json
    Assert ($reconciled.state -eq 'accepted-reconciled') 'marker reconciliation must prevent blind duplicate send'

    $status = @(& $coord status -Root $temp -Json | ConvertFrom-Json)
    Assert (($status | Where-Object lane -eq 'build').state -eq 'idle') 'an absent status entry must safely resolve to idle'
    $read = & $coord read -Root $temp -Lane build | ConvertFrom-Json
    Assert ($read.text -eq 'processed' -and $null -eq $read.finish) 'read must tolerate absent optional finish/error fields'
    $monitor = @(& $coord monitor -Root $temp -Json | ConvertFrom-Json)
    Assert (@($monitor | Where-Object kind -eq 'helper').Count -eq 1) ("monitor must include existing child sessions: " + ($monitor | ConvertTo-Json -Depth 10 -Compress))
    & $coord abort -Root $temp -Lane build -Yes | Out-Null

    $detached = & $coord run-detached -Root $temp -Directory $temp -CommandPath (Get-Command pwsh).Source -CommandArgument @('-NoProfile', '-Command', 'Write-Output "receipt ok"; exit 7') | ConvertFrom-Json
    $done = $null
    for ($i = 0; $i -lt 100; $i++) {
        $done = Get-Content -Raw $detached.receipt | ConvertFrom-Json
        if ($done.completedAt) { break }
        Start-Sleep -Milliseconds 100
    }
    Assert ($done.exitCode -eq 7) 'detached receipt must preserve the real exit code'
    Assert ($done.state -eq 'failed') 'nonzero detached command must not be green'
    Assert ((Get-Content -Raw $done.log) -match 'receipt ok') 'detached log must retain output'
    # Exercise an argument-free native program without depending on account or
    # domain-name resolution (whoami is not a deterministic runner fixture).
    $zeroArgs = & $coord run-detached -Root $temp -Directory $temp -CommandPath (Get-Command hostname.exe).Source | ConvertFrom-Json
    for ($i = 0; $i -lt 100; $i++) {
        if (-not (Test-Path -LiteralPath $zeroArgs.receipt)) { Start-Sleep -Milliseconds 50; continue }
        $zeroDone = Get-Content -Raw $zeroArgs.receipt | ConvertFrom-Json
        if ($zeroDone.completedAt) { break }
        Start-Sleep -Milliseconds 100
    }
    Assert ($zeroDone.state -eq 'succeeded') ("detached commands with zero arguments must launch: " + ($zeroDone | ConvertTo-Json -Depth 10 -Compress))
    $badLaunch = & $coord run-detached -Root $temp -Directory $temp -CommandPath (Join-Path $temp 'missing.exe') | ConvertFrom-Json
    for ($i = 0; $i -lt 100; $i++) {
        if (-not (Test-Path -LiteralPath $badLaunch.receipt)) { Start-Sleep -Milliseconds 50; continue }
        $badDone = Get-Content -Raw $badLaunch.receipt | ConvertFrom-Json
        if ($badDone.completedAt) { break }
        Start-Sleep -Milliseconds 100
    }
    Assert ($badDone.state -eq 'launch-failed' -and $badDone.error) 'launch failure must produce a completed error receipt'

    & $coord succeed -Root $temp -Directory 'C:\mock lane ü' -Session ses_existing | Out-Null
    $afterSuccession = Get-Content -Raw $configPath | ConvertFrom-Json
    Assert ($afterSuccession.coordinator.sessionId -eq 'ses_existing') 'succession must persist a validated coordinator route'
    $coordSource = Get-Content -Raw (Join-Path $repo 'bin/opencode-session.ps1')
    Assert ($coordSource -match 'NoProxy = \$true' -and $coordSource -match 'MaximumRedirection = 0') 'API client must disable proxy use and redirects before Basic authentication'
    $afterSuccession.server.url = "http://127.0.0.1:$port/redirect"
    [IO.File]::WriteAllText($configPath, ($afterSuccession | ConvertTo-Json -Depth 20), [Text.UTF8Encoding]::new($false))
    & $coord status -Root $temp -Json 2>$null | Out-Null
    $redirectState = Invoke-RestMethod "http://127.0.0.1:$port/redirect-state" -NoProxy -MaximumRedirection 0
    Assert ($redirectState.redirectTargetHits -eq 0) 'API client must not follow a redirect with Basic authentication'

    $installTarget = Join-Path $temp 'install target'
    [IO.Directory]::CreateDirectory($installTarget) | Out-Null
    & (Join-Path $repo 'install.ps1') -Scope Project -Target $installTarget | Out-Null
    Assert (Test-Path (Join-Path $installTarget '.opencode\skills\coordinate-work\SKILL.md')) 'project install must include skill'
    Assert (Test-Path (Join-Path $installTarget '.opencode\skills\coordinate-lane\SKILL.md')) 'project install must include lane skill'
    Assert (Test-Path (Join-Path $installTarget '.opencode\agents\lane-worker.md')) 'project install must include lane agent'
    Assert (Test-Path (Join-Path $installTarget '.coordination-toolkit\supervise.ps1')) 'project install must include finite supervisor'
    Assert (Test-Path (Join-Path $installTarget '.coordination-toolkit\config.schema.json')) 'project install must include runtime schema'
    $obsolete = Join-Path $installTarget '.coordination-toolkit\obsolete.txt'
    [IO.File]::WriteAllText($obsolete, 'old managed file')
    $manifestPath = Join-Path $installTarget '.coordination-toolkit\install-manifest.json'
    $manifest = Get-Content -Raw $manifestPath | ConvertFrom-Json
    $manifest.files = @($manifest.files) + @([ordered]@{ path = $obsolete; sha256 = (Get-FileHash -Algorithm SHA256 $obsolete).Hash })
    [IO.File]::WriteAllText($manifestPath, ($manifest | ConvertTo-Json -Depth 10))
    & (Join-Path $repo 'install.ps1') -Scope Project -Target $installTarget | Out-Null
    Assert (-not (Test-Path -LiteralPath $obsolete)) 'update must remove unchanged obsolete managed files'
    $modifiedAgent = Join-Path $installTarget '.opencode\agents\coordinator.md'
    [IO.File]::AppendAllText($modifiedAgent, "`nlocal change`n")
    & (Join-Path $repo 'uninstall.ps1') -Scope Project -Target $installTarget | Out-Null
    Assert (-not (Test-Path (Join-Path $installTarget '.opencode\skills\coordinate-work\SKILL.md'))) 'uninstall must remove unchanged installed skill'
    Assert (Test-Path -LiteralPath $modifiedAgent) 'uninstall must preserve modified installed files'

    & pwsh -NoProfile -File (Join-Path $PSScriptRoot 'supervisor-regressions.ps1') -RuntimeRoot $repo
    Assert ($LASTEXITCODE -eq 0) 'supervisor regression failure must fail the enclosing runtime suite'
    & pwsh -NoProfile -File (Join-Path $PSScriptRoot 'relay.ps1')
    Assert ($LASTEXITCODE -eq 0) 'coordinator-free relay/follow-up failure must fail the enclosing runtime suite'

    'PASS: coordination toolkit isolated tests'
} finally {
    try { Invoke-RestMethod "http://127.0.0.1:$port/shutdown" -TimeoutSec 2 | Out-Null } catch {}
    if (-not $server.HasExited) { Stop-Process -Id $server.Id -Force }
    $resolved=[IO.Path]::GetFullPath($temp)
    if(-not $resolved.StartsWith(([IO.Path]::GetFullPath([IO.Path]::GetTempPath())),[StringComparison]::OrdinalIgnoreCase) -or -not(Split-Path -Leaf $resolved).StartsWith('coord-toolkit-test-')){throw 'Runtime fixture cleanup escaped its temporary root'}
    Remove-Item -LiteralPath $resolved -Recurse -Force -ErrorAction SilentlyContinue
    Remove-Item Env:COORD_TEST_PASSWORD -ErrorAction SilentlyContinue
}
