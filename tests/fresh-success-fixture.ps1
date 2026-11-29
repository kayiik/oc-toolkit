[CmdletBinding()]
param(
    [ValidateSet('start','prepare','bind','provision','wake','stop')][string]$Action = 'prepare',
    [string]$FixtureRoot = '',
    [string]$TaskId = '',
    [string]$CoordinatorSession = '',
    [string]$WorkerSession = '',
    [switch]$Unit
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$toolkit = Split-Path -Parent $PSScriptRoot
$coord = Join-Path $toolkit 'bin\coord.ps1'
$prefix = [IO.Path]::GetFullPath((Join-Path ([IO.Path]::GetTempPath()) 'coord-fresh-fixture-'))
$coordinator = 'ses_fixturecoord0001'
$worker = 'ses_fixtureworker0002'
function Install-IsolatedSourceTool([string]$Root,[string]$ProfilePath) {
    $toolRoot = Join-Path $Root '.opencode'
    $toolDir = Join-Path $toolRoot 'tools'
    [IO.Directory]::CreateDirectory($toolDir) | Out-Null
    $clientPath = Join-Path $toolRoot 'shared-message-client.mjs'
    [IO.File]::Copy((Join-Path $toolkit 'adapters\opencode\shared-message-client.mjs'), $clientPath, $true)
    [IO.File]::Copy((Join-Path $toolkit 'adapters\opencode\tools\shared-message.ts'), (Join-Path $toolDir 'shared-message.ts'), $true)
    $registration = @{schemaVersion=1;scriptPath=(Join-Path $toolkit 'mcp\session-mcp-native.ps1');configPath=$ProfilePath}
    [IO.File]::WriteAllText((Join-Path $toolRoot 'shared-message-registration.json'), ($registration | ConvertTo-Json), [Text.UTF8Encoding]::new($false))
    $clientPath
}
function Install-IsolatedGuidance([string]$Root) {
    # Stage packaged guidance and runtime in this disposable root without replacing the
    # fixture's bound source registration or already-provisioned native client/tool.
    $package = Get-Content -Raw -LiteralPath (Join-Path $toolkit 'package-files.json') | ConvertFrom-Json
    foreach ($item in $package.files) {
        $base = if ($item.area -eq 'runtime') { Join-Path $Root '.coordination-toolkit' } else { Join-Path $Root '.opencode' }
        $source = Join-Path $toolkit $item.source
        $target = Join-Path $base $item.target
        if (Test-Path -LiteralPath $target) { continue }
        [IO.Directory]::CreateDirectory((Split-Path -Parent $target)) | Out-Null
        [IO.File]::Copy($source, $target, $false)
    }
}

if ($Action -eq 'provision') {
    if (-not $FixtureRoot) { throw 'Provision requires a bound -FixtureRoot.' }
    $resolved = [IO.Path]::GetFullPath($FixtureRoot)
    if (-not $resolved.StartsWith($prefix,[StringComparison]::OrdinalIgnoreCase)) { throw 'Fixture root is outside the isolated fixture prefix.' }
    $descriptorPath = Join-Path $resolved '.fixture.json'
    $descriptor = Get-Content -Raw -LiteralPath $descriptorPath | ConvertFrom-Json
    if ($descriptor.state -ne 'bound' -or $descriptor.fixtureRoot -cne $resolved) { throw 'Provision requires exact bound fixture.' }
    $descriptor.sourceClient = Install-IsolatedSourceTool $resolved $descriptor.sourceConfig
    Install-IsolatedGuidance $resolved
    [IO.File]::WriteAllText($descriptorPath, ($descriptor | ConvertTo-Json -Depth 10), [Text.UTF8Encoding]::new($false))
    $descriptor | ConvertTo-Json -Depth 10
    return
}

if ($Action -in @('stop','wake')) {
    if (-not $FixtureRoot) { throw 'Wake/stop requires -FixtureRoot returned by start.' }
    $resolved = [IO.Path]::GetFullPath($FixtureRoot)
    if (-not $resolved.StartsWith($prefix,[StringComparison]::OrdinalIgnoreCase)) { throw 'Fixture root is outside the isolated fixture prefix.' }
    $descriptorPath = Join-Path $resolved '.fixture.json'
    if (-not (Test-Path -LiteralPath $descriptorPath)) { throw 'No isolated fixture descriptor at that root.' }
    $descriptor = Get-Content -Raw -LiteralPath $descriptorPath | ConvertFrom-Json
    if ([string]$descriptor.fixtureRoot -cne $resolved) { throw 'Fixture descriptor root mismatch.' }
    if ($Action -eq 'wake') {
        if ($TaskId -notmatch '^[A-Za-z0-9][A-Za-z0-9._-]{0,63}$') { throw 'Wake requires a valid fixture TaskId.' }
        $recordPath = Join-Path $resolved ".coordination\supervision\$TaskId.json"
        if (-not (Test-Path -LiteralPath $recordPath)) { throw 'Assignment guard is not armed.' }
        $record = Get-Content -Raw -LiteralPath $recordPath | ConvertFrom-Json -Depth 30 -DateKind String
        if ($record.status -ne 'running' -or [int]$record.laneCadenceMinutes -ne 30 -or [int]$record.maxWakes -lt 1) { throw 'Expected active, finite, 30-minute guard.' }
        $lockPath = Join-Path $resolved ".coordination\supervision\$TaskId.lock"
        if (-not (Test-Path -LiteralPath $lockPath)) { throw 'No live guard lock.' }
        $lock = Get-Content -Raw -LiteralPath $lockPath | ConvertFrom-Json
        if (-not (Get-Process -Id ([int]$lock.pid) -ErrorAction SilentlyContinue)) { throw 'Guard runner is not alive.' }
        $prior = [int]$record.laneWakeCount
        $record.nextLaneAt = [DateTimeOffset]::UtcNow.AddSeconds(-1).ToString('o')
        $nextPath = "$recordPath.$([guid]::NewGuid().ToString('N')).tmp"
        [IO.File]::WriteAllText($nextPath, ($record | ConvertTo-Json -Depth 30), [Text.UTF8Encoding]::new($false))
        [IO.File]::Move($nextPath, $recordPath, $true)
        for ($i = 0; $i -lt 40; $i++) {
                Start-Sleep -Seconds 1
                $record = Get-Content -Raw -LiteralPath $recordPath | ConvertFrom-Json -Depth 30 -DateKind String
                if ([int]$record.laneWakeCount -gt $prior) {
                    if ($record.lastWakeRole -ne 'lane' -or -not $record.pendingLane -or $record.pendingLane.state -notin @('accepted','accepted-reconciled')) { throw 'Idle wake has no accepted lane receipt.' }
                    @{woke='lane';count=[int]$record.laneWakeCount;guardState=$record.status;receiptState=$record.pendingLane.state} | ConvertTo-Json -Compress
                    return
                }
                if ($record.status -eq 'blocked') { throw "Guard blocked: $($record.lastError)" }
            }
        throw 'Timed out waiting for the active guard to wake its idle lane.'
    }
    $supervise = Join-Path $toolkit 'bin\supervise.ps1'
    foreach ($record in @(Get-ChildItem -LiteralPath (Join-Path $resolved '.coordination\supervision') -Filter '*.json' -ErrorAction SilentlyContinue)) {
        try { & $supervise stop -Root $resolved -Assignment $record.BaseName | Out-Null } catch {}
    }
    if ($descriptor.server) { try { Invoke-RestMethod -Uri ([string]$descriptor.server + '/shutdown') -NoProxy -TimeoutSec 2 | Out-Null } catch {} }
    try {
        if ($descriptor.mockPid) {
            $process = Get-Process -Id ([int]$descriptor.mockPid) -ErrorAction Stop
            if (-not $process.WaitForExit(3000)) { Stop-Process -Id $process.Id -Force }
        }
    } catch { }
    Remove-Item -LiteralPath $resolved -Recurse -Force
    @{stopped=$true;fixtureRoot=$resolved} | ConvertTo-Json -Compress
    return
}

if ($Action -eq 'prepare' -or ($Action -eq 'start' -and $Unit)) {
    if ($FixtureRoot) { throw 'Prepare creates a unique root; do not supply -FixtureRoot.' }
    $root = [IO.Path]::GetFullPath((Join-Path ([IO.Path]::GetTempPath()) ('coord-fresh-fixture-' + [guid]::NewGuid().ToString('N'))))
    [IO.Directory]::CreateDirectory($root) | Out-Null
    $prepared = [ordered]@{fixtureRoot=$root;directory=$root;state='prepared';server=$null;mockPid=$null}
    [IO.File]::WriteAllText((Join-Path $root '.fixture.json'), ($prepared | ConvertTo-Json), [Text.UTF8Encoding]::new($false))
    if ($Action -eq 'prepare') { $prepared | ConvertTo-Json; return }
} elseif ($Action -eq 'bind') {
    if (-not $FixtureRoot) { throw 'Bind requires the prepared fixture root.' }
    $root = [IO.Path]::GetFullPath($FixtureRoot)
    if (-not $root.StartsWith($prefix,[StringComparison]::OrdinalIgnoreCase)) { throw 'Fixture root is outside the isolated fixture prefix.' }
    $prepared = Get-Content -Raw -LiteralPath (Join-Path $root '.fixture.json') | ConvertFrom-Json
    if ($prepared.state -ne 'prepared' -or $prepared.fixtureRoot -cne $root) { throw 'Fixture must be prepared and unbound.' }
    if ($CoordinatorSession -notmatch '^ses_[A-Za-z0-9]{8,128}$' -or $WorkerSession -notmatch '^ses_[A-Za-z0-9]{8,128}$' -or $CoordinatorSession -ceq $WorkerSession) { throw 'Bind requires two distinct native OpenCode session IDs.' }
    $coordinator = $CoordinatorSession; $worker = $WorkerSession
} elseif (-not $Unit) { throw 'Use prepare, precreate verification sessions inside returned directory, then bind their actual IDs. start is unit-only.' }
$probe = [Net.Sockets.TcpListener]::new([Net.IPAddress]::Loopback,0)
$probe.Start(); $port = ([Net.IPEndPoint]$probe.LocalEndpoint).Port; $probe.Stop()
$server = "http://127.0.0.1:$port"
$start = [Diagnostics.ProcessStartInfo]::new((Get-Command pwsh).Source)
$start.UseShellExecute = $true
$start.WindowStyle = [Diagnostics.ProcessWindowStyle]::Hidden
foreach ($arg in @('-NoProfile','-File',(Join-Path $PSScriptRoot 'mock-server.ps1'),'-Port',[string]$port,'-FreshDirectory',$root,'-FreshCoordinatorSession',$coordinator,'-FreshWorkerSession',$worker)) { $start.ArgumentList.Add($arg) }
$mock = $null
try {
    $mock = [Diagnostics.Process]::Start($start)
    $ready = $false
    for ($i = 0; $i -lt 40; $i++) {
        try { $ready = (Invoke-RestMethod -Uri ($server + '/health') -NoProxy -TimeoutSec 1).ok; if ($ready) { break } } catch {}
        Start-Sleep -Milliseconds 100
    }
    if (-not $ready) { throw 'Isolated loopback mock did not become ready.' }
    $env:COORD_TEST_PASSWORD = 'test-only'
    & $coord init -Root $root -CoordinatorSession $coordinator -CoordinatorDirectory $root -Server $server -ServerUsername 'mock-user' -PasswordEnv 'COORD_TEST_PASSWORD' | Out-Null
    & $coord adopt -Root $root -Lane worker -Role 'isolated bounded worker' -Directory $root -Session $worker | Out-Null
    $brief = Join-Path $root 'assignment-brief.md'
    [IO.File]::WriteAllText($brief, '# Isolated bounded assignment' + [Environment]::NewLine + 'Own only the isolated fixture report. Verify the fake source/reply and finite supervisor; provide a unique report path.', [Text.UTF8Encoding]::new($false))
    $profile = @{
        schemaVersion=1
        opencode=@{url=$server;username='mock-user';passwordEnv='COORD_TEST_PASSWORD';requestTimeoutSeconds=2}
        allowlist=@(@{sessionId=$coordinator;directory=$root;label='Isolated coordinator';role='dot'})
        messaging=@{enabled=$true;recipient='dot-main';sources=@(@{sessionId=$worker;directory=$root})}
        events=@{enabled=$true;collectionMode='explicit';stateDirectory='.dotbridge-state';pollLimit=10;summaryMaxChars=120;retentionDays=7;callbackMode='disabled';allowLoopbackCallbacks=$false;defaultTtlSeconds=3600;maxTtlSeconds=86400;maxAttempts=3;deliveryTimeoutSeconds=2;verificationCacheSeconds=0}
        policy=@{maxHops=2;maxTextChars=2000;maxReadMessages=20;maxReadChars=500}
    }
    $profile.messaging.sources = @(@{sessionId=$worker;directory=$root})
    $profile.allowlist = @(@{sessionId=$coordinator;directory=$root;label='Isolated coordinator';role='dot'})
    $profilePath = Join-Path $root 'mock-messaging.json'
    [IO.File]::WriteAllText($profilePath, ($profile | ConvertTo-Json -Depth 20), [Text.UTF8Encoding]::new($false))
    Import-Module (Join-Path $toolkit 'mcp\Dotbridge.psm1') -Force -DisableNameChecking
    $null = Read-DotbridgeConfig $profilePath
    $clientPath = Install-IsolatedSourceTool $root $profilePath
    Install-IsolatedGuidance $root
    $descriptor = [ordered]@{
        fixtureRoot=$root;server=$server;mockPid=$mock.Id;coordinatorSession=$coordinator;workerSession=$worker;state='bound'
        directory=$root;coordRoot=$root;sourceConfig=$profilePath;sourceClient=$clientPath;assignmentBrief=$brief
        passwordEnv='COORD_TEST_PASSWORD';fakePassword='test-only'
    }
    [IO.File]::WriteAllText((Join-Path $root '.fixture.json'), ($descriptor | ConvertTo-Json -Depth 10), [Text.UTF8Encoding]::new($false))
    $descriptor | ConvertTo-Json -Depth 10
} catch {
    if ($null -ne $mock -and -not $mock.HasExited) { $mock.Kill($true); $null = $mock.WaitForExit(3000) }
    if ($Action -eq 'start' -and (Test-Path -LiteralPath $root)) { Remove-Item -LiteralPath $root -Recurse -Force }
    throw
} finally {
    Remove-Item Env:COORD_TEST_PASSWORD -ErrorAction SilentlyContinue
}
