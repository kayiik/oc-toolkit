$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
$toolkit = Split-Path -Parent $PSScriptRoot
$fixtureScript = Join-Path $PSScriptRoot 'fresh-success-fixture.ps1'
$coord = Join-Path $toolkit 'bin\coord.ps1'
$supervise = Join-Path $toolkit 'bin\supervise.ps1'
$fixture = $null
$source = $null
$checks = 0
function Check([bool]$condition,[string]$name) {
    if (-not $condition) { throw "FAIL $name" }
    $script:checks++
    "PASS $name"
}
function Mcp($process,[int]$id,[string]$name,[object]$arguments) {
    $process.StandardInput.WriteLine((@{jsonrpc='2.0';id=$id;method='tools/call';params=@{name=$name;arguments=$arguments}} | ConvertTo-Json -Depth 20 -Compress))
    $process.StandardInput.Flush()
    $line = $process.StandardOutput.ReadLine()
    if (-not $line) { throw "Native source exited without responding to '$name': $($process.StandardError.ReadToEnd())" }
    $line | ConvertFrom-Json -AsHashtable
}
try {
    $fixture = (& $fixtureScript start -Unit | ConvertFrom-Json)
    $env:COORD_TEST_PASSWORD = [string]$fixture.fakePassword
    $id = 'fixture-positive-001'
    $assigned = & $coord assign -Root $fixture.coordRoot -Lane worker -TaskId $id -Role 'bounded isolated worker' -Ownership 'unique fixture report only' -Outcome 'explicit fake reply and terminal report' -Acceptance 'receipt, wake, stop' -Summary 'Fake bounded success trace' -DetailPath $fixture.assignmentBrief -SupervisionMaxWakes 2 | ConvertFrom-Json
    Check ($assigned.status -eq 'active' -and $assigned.dispatch.state -eq 'accepted' -and $assigned.supervision.state -eq 'running') 'bounded delegation dispatches to isolated worker and starts real guard'
    $guard = & $supervise status -Root $fixture.coordRoot -Assignment $id | ConvertFrom-Json -DateKind String
    Check ($guard.watcherRunning -and $guard.cadence.laneMinutes -eq 30 -and $guard.cadence.coordinatorMinutes -eq 30 -and $guard.finite.maxWakes -eq 2 -and ([DateTimeOffset]::Parse($guard.finite.expiresAt) -gt [DateTimeOffset]::UtcNow)) 'active watcher has 30-minute cadence and finite expiry and wake bound'
    $duplicateRejected = $false
    try { $null = & $supervise start -Root $fixture.coordRoot -Assignment $id 2>&1 } catch { $duplicateRejected = $_.Exception.Message -match 'already running|live runner' }
    Check $duplicateRejected 'second guard arm refuses an already live runner'

    $psi = [Diagnostics.ProcessStartInfo]::new((Get-Command pwsh).Source)
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true
    $psi.RedirectStandardInput = $true; $psi.RedirectStandardOutput = $true; $psi.RedirectStandardError = $true
    foreach ($arg in @('-NoProfile','-File',(Join-Path $toolkit 'mcp\session-mcp-native.ps1'),'-Config',$fixture.sourceConfig)) { $psi.ArgumentList.Add($arg) }
    $psi.Environment['COORD_MESSAGING_CALLER_SESSION_ID'] = [string]$fixture.workerSession
    $psi.Environment['COORD_MESSAGING_CALLER_DIRECTORY'] = [string]$fixture.directory
    $psi.Environment['COORD_TEST_PASSWORD'] = 'test-only'
    $source = [Diagnostics.Process]::Start($psi)
    $sent = Mcp $source 1 'send_message_to_dot' @{recipient='dot-main';text='isolated worker request';idempotencyKey='fixture-message-001'}
    Check (-not $sent.result.isError -and $sent.result.structuredContent.accepted -and -not $sent.result.structuredContent.delivered) 'native isolated source accepts explicit send without claiming delivery'
    $messageId = [string]$sent.result.structuredContent.messageId
    $pending = Mcp $source 2 'get_message_status' @{messageId=$messageId}
    Check ($pending.result.structuredContent.accepted -and -not $pending.result.structuredContent.replyAvailable) 'status is accepted with no correlated reply yet'
    Import-Module (Join-Path $toolkit 'mcp\Dotbridge.psm1') -Force -DisableNameChecking
    $config = Read-DotbridgeConfig $fixture.sourceConfig
    $replied = Reply-DotbridgeExplicitMessage $config $messageId 'isolated correlated reply' 'fixture-reply-001'
    Check ($replied.replyAccepted -and $replied.replyAvailable) 'fake dot route records reply against original message'
    $read = Mcp $source 3 'read_reply' @{messageId=$messageId;waitMs=0}
    Check ($read.result.structuredContent.replyAvailable -and $read.result.structuredContent.reply.text -eq 'isolated correlated reply') 'original native source reads only its correlated reply'
    $clientProbe = Join-Path $PSScriptRoot 'fresh-source-client.mjs'
    $viaContext = & node $clientProbe $fixture.sourceClient $fixture.workerSession $fixture.directory 'get_message_status' (@{messageId=$messageId} | ConvertTo-Json -Compress) | ConvertFrom-Json
    Check (-not $viaContext.isError -and $viaContext.structuredContent.replyAvailable) 'packaged client binds simulated native context through isolated registration and route'
    $wrongRouteRejected = $false
    try { $null = & node $clientProbe $fixture.sourceClient $fixture.workerSession (Join-Path $fixture.directory 'different-dir') 'get_message_status' (@{messageId=$messageId} | ConvertTo-Json -Compress) 2>&1; $wrongRouteRejected = $LASTEXITCODE -ne 0 } catch { $wrongRouteRejected = $true }
    Check $wrongRouteRejected 'same session ID with a different native directory is rejected before read'

    $wake = & $fixtureScript wake -FixtureRoot $fixture.fixtureRoot -TaskId $id | ConvertFrom-Json
    Check ($wake.woke -eq 'lane' -and $wake.receiptState -eq 'accepted' -and $wake.count -eq 1) 'actual running watcher wakes an idle fake lane on controlled due time'
    $reportPath = Join-Path $fixture.fixtureRoot ('report-' + [guid]::NewGuid().ToString('N') + '.md')
    [IO.File]::WriteAllText($reportPath, '# Isolated worker report' + [Environment]::NewLine + "Message: $messageId; wake: $($wake.count)", [Text.UTF8Encoding]::new($false))
    $result = & $coord report -Root $fixture.coordRoot -TaskId $id -Status done -Summary 'Bounded fixture proof completed' -DetailPath $reportPath | ConvertFrom-Json
    $saved = Get-Content -Raw -LiteralPath $assigned.assignment | ConvertFrom-Json
    $stopped = & $supervise status -Root $fixture.coordRoot -Assignment $id | ConvertFrom-Json
    if (-not ($result.supervisionStopped -and $result.dispatch.state -eq 'accepted' -and $saved.status -eq 'done' -and $saved.report.detailPath -eq $reportPath -and $saved.report.dispatchState -eq 'accepted')) {
        "Terminal diagnostics: stopped=$($result.supervisionStopped); dispatch=$($result.dispatch.state); saved=$($saved.status); detailMatch=$($saved.report.detailPath -eq $reportPath); persistedDispatch=$($saved.report.dispatchState); detail=$($result.dispatch.detail)"
    }
    Check ($result.supervisionStopped -and $result.dispatch.state -eq 'accepted' -and $saved.status -eq 'done' -and $saved.report.detailPath -eq $reportPath -and $saved.report.dispatchState -eq 'accepted') 'terminal report is durable and notification accepted for exact coordinator route'
    Check (-not $stopped.watcherRunning -and $stopped.state -eq 'stopped') 'terminal report stops the real finite watcher'
    "Fresh-success isolated runtime: $checks checks passed"
} finally {
    if ($source) { try { $source.StandardInput.Close(); if (-not $source.WaitForExit(3000)) { $source.Kill($true) } } catch { } ; $source.Dispose() }
    if ($fixture) { & $fixtureScript stop -FixtureRoot $fixture.fixtureRoot | Out-Null }
    Remove-Item Env:COORD_TEST_PASSWORD -ErrorAction SilentlyContinue
}
