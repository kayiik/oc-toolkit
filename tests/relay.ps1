[CmdletBinding()]
param()
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$repo = Split-Path -Parent $PSScriptRoot
$relay = Join-Path $repo 'bin/relay.ps1'
$temp = Join-Path ([IO.Path]::GetTempPath()) ('toolkit-relay-test-' + [guid]::NewGuid().ToString('N'))
$state = Join-Path $temp 'durable-state'
$probe = [Net.Sockets.TcpListener]::new([Net.IPAddress]::Loopback,0)
$probe.Start(); $port = ([Net.IPEndPoint]$probe.LocalEndpoint).Port; $probe.Stop()
$serverUrl = "http://127.0.0.1:$port"
$beforePassword = $env:COORD_TEST_PASSWORD
$env:COORD_TEST_PASSWORD = 'test-only'
$passed = 0
function Check([bool]$Condition, [string]$Name) {
    if (-not $Condition) { throw "FAIL: $Name" }
    $script:passed++; "PASS $Name"
}
function Invoke-RelayFixture([string]$Action, [hashtable]$Parameters = @{}) {
    & $relay $Action -StateHome $state @Parameters | ConvertFrom-Json -AsHashtable -DateKind String
}
Set-Alias -Name R -Value Invoke-RelayFixture -Scope Script
function Count-Posts([string]$Id) {
    (Invoke-RestMethod "$serverUrl/test/post-count?session=$Id" -NoProxy).count
}
$start = [Diagnostics.ProcessStartInfo]::new()
$start.FileName = (Get-Command pwsh).Source
$start.UseShellExecute = $false; $start.CreateNoWindow = $true
foreach ($arg in @('-NoProfile','-File',(Join-Path $PSScriptRoot 'mock-server.ps1'),'-Port',[string]$port,'-V2')) { $start.ArgumentList.Add($arg) }
$server = [Diagnostics.Process]::Start($start)
try {
    $ready = $false
    for ($i=0; $i -lt 40; $i++) {
        try { $null = Invoke-RestMethod "$serverUrl/health" -NoProxy -TimeoutSec 1; $ready = $true; break }
        catch { Start-Sleep -Milliseconds 100 }
    }
    if (-not $ready) { throw 'Isolated native-shaped mock did not start.' }
    Check (@(R list).Count -eq 0 -and -not (Test-Path -LiteralPath $state)) 'empty discovery is read-only and needs no initialization'
    $a = R announce @{ Session='ses_controller'; Server=$serverUrl; Directory='C:\mock coordinator'; Username='mock-user'; PasswordEnv='COORD_TEST_PASSWORD'; Label='planning'; Notes='existing context' }
    $b = R announce @{ Session='ses_existing'; Server=$serverUrl; Directory='C:\mock lane ü'; Username='mock-user'; PasswordEnv='COORD_TEST_PASSWORD'; Label='implementation' }
    $c = R announce @{ Session='ses_child'; Server=$serverUrl; Directory='C:\mock lane ü'; Username='mock-user'; PasswordEnv='COORD_TEST_PASSWORD'; Label='review' }
    Check (@(R list).Count -eq 3 -and -not (Test-Path (Join-Path $state '.coordination'))) 'three peers announce without coordinator/lane/task configuration'
    $same = R announce @{ AddressJson=($a.address|ConvertTo-Json -Depth 10 -Compress); Label='planning' }
    Check ($same.id -ceq $a.id -and $same.notes -eq 'existing context' -and @(R list).Count -eq 3) 'announcing again refreshes one row and preserves omitted notes'
    Check (@(R find @{ Query='review' }).Count -eq 1 -and (R resolve @{ To='implementation' }).session -ceq 'ses_existing') 'find and exact resolution use the ordinary shared list'

    $ask = R send @{ To='implementation'; From='planning'; Text='Which response shape is correct?'; MessageId='question-one'; Delivery='context' }
    Check ($ask.state -eq 'accepted' -and $ask.nativeReference -and (Test-Path -LiteralPath $ask.receipt)) 'send stores a small recovery record and returns real native admission, not completion'
    $pending = @(R inbox @{To='implementation'})
    $inputs = @(Invoke-RestMethod "$serverUrl/test/inputs" -NoProxy)
    Check ($pending.Count -eq 1 -and $inputs[-1].body.resume -eq $false -and $inputs[-1].body.delivery -eq 'queue') 'context explicitly uses resume:false and the host inbox, without scheduling a turn'
    $answer = R reply @{ InReplyTo='question-one'; From='implementation'; Text='Use the envelope; here is the contract.'; MessageId='answer-one'; Delivery='context' }
    Check ($answer.state -eq 'accepted' -and $answer.target.session -ceq 'ses_controller' -and $answer.inReplyTo -eq 'question-one') 'reply returns to the saved sender address without a configured coordinator'
    $peer = R send @{ To='review'; From='implementation'; Text='Please check the proposed fix.'; MessageId='review-one'; Delivery='context' }
    $result = R reply @{ InReplyTo='review-one'; From='review'; Text='Reviewed; the targeted assertions pass.'; MessageId='review-result'; Delivery='context' }
    Check ($peer.target.session -ceq 'ses_child' -and $result.target.session -ceq 'ses_existing') 'multi-way routing includes peers and child sessions, with no peer-edge policy'
    $report = R send @{ To='planning'; From='implementation'; Text='The fix and review evidence are ready.'; MessageId='result-one' }
    $read = @(R read @{To='planning'})
    Check ($report.state -eq 'accepted' -and @($read|Where-Object type -eq 'assistant').Count -gt 0) 'an active prompt and native typed response can be inspected without claiming a real model fixture as live proof'
    $activity = R status @{To='implementation'}
    Check ($activity.state -eq 'idle' -and $activity.safeToNudge) 'status uses native session times instead of a removed status endpoint'
    $attach = R attach @{To='implementation'}
    Check ($attach.command -eq "opencode --server '$serverUrl' --session 'ses_existing' 'C:\mock lane ü'") 'interactive attachment uses the actual v2 CLI, not the removed attach subcommand'

    $count = Count-Posts 'ses_existing'
    $again = R send @{ To='implementation'; From='planning'; Text='Which response shape is correct?'; MessageId='question-one'; Delivery='context' }
    $conflict = $false
    try { $null=R send @{To='implementation'; Text='different'; MessageId='question-one'; Delivery='context'} } catch { $conflict=$true }
    Check ($again.repeated -and $conflict -and (Count-Posts 'ses_existing') -eq $count) 'a stable message ID deduplicates and rejects a changed payload before submission'
    $recovered = R send @{To='implementation'; Text='simulate-admitted-error'; MessageId='admitted-error'; Delivery='context'}
    Check ($recovered.state -eq 'accepted-reconciled' -and $recovered.observedIn -eq 'native-inbox') 'an errored submission reconciles against the native inbox as well as history'
    $unknown = R send @{To='implementation'; Text='simulate-unobserved'; MessageId='unknown-one'; Delivery='context'}
    $count = Count-Posts 'ses_existing'
    $unknownAgain = R send @{To='implementation'; Text='simulate-unobserved'; MessageId='unknown-one'; Delivery='context'}
    Check ($unknown.state -eq 'unknown' -and $unknownAgain.state -eq 'unknown' -and (Count-Posts 'ses_existing') -eq $count) 'uncertain sends remain unknown and never silently resubmit'

    $null = R announce @{AddressJson=($c.address|ConvertTo-Json -Depth 10 -Compress); Label='implementation'}
    $count = Count-Posts 'ses_existing'; $ambiguous = $false
    try { $null=R send @{To='implementation'; Text='do not guess'} } catch { $ambiguous=$_.Exception.Message -match 'Ambiguous' }
    Check ($ambiguous -and (Count-Posts 'ses_existing') -eq $count) 'ambiguous labels return a choice instead of guessing a recent session'
    $removed = R forget @{To=$c.id}
    $direct = R send @{AddressJson=($c.address|ConvertTo-Json -Depth 10 -Compress); Text='Direct unlisted peer'; Delivery='context'}
    Check ($removed.nativeSessionStopped -eq $false -and $direct.state -eq 'accepted' -and @(R list).Count -eq 2) 'any participant can unlist a row; the native session remains directly addressable'
    $wrong = $b.address | ConvertTo-Json -Depth 10 | ConvertFrom-Json -AsHashtable
    $wrong.route.directory = 'C:\not the bound session'
    $wrongRefused = $false
    try { $null=R send @{AddressJson=($wrong|ConvertTo-Json -Depth 10 -Compress); Text='wrong destination'} } catch { $wrongRefused=$true }
    Check $wrongRefused 'an explicitly supplied directory is checked against the native session'
    $nativePlan = R send @{AddressJson='{"tool":"dot","session":"dot-main"}'; Text='not dispatched'}
    $unsupported = R send @{AddressJson='{"tool":"future-cli","session":"abc"}'; Text='not dispatched'}
    Check ($nativePlan.state -eq 'native-context-required' -and -not $nativePlan.submitted -and $unsupported.state -eq 'unsupported') 'existing native-context adapters and missing transports are reported honestly without fake shell dispatch'

    $codexStub = Join-Path $temp 'codex-fixture.ps1'
    $codexLog = Join-Path $temp 'codex-queue.jsonl'
    $savedLog = $env:CODEX_RELAY_FIXTURE_LOG; $savedFailure = $env:CODEX_RELAY_FIXTURE_FAILURE
    $env:CODEX_RELAY_FIXTURE_LOG = $codexLog
    [IO.File]::WriteAllText($codexStub, @'
[IO.File]::AppendAllText($env:CODEX_RELAY_FIXTURE_LOG, (ConvertTo-Json -InputObject @($args) -Compress) + "`n")
if ($env:CODEX_RELAY_FIXTURE_FAILURE) { exit 7 }
exit 0
'@)
    try {
        $codexAddress = @{tool='codex';session='native-codex-thread';route=@{directory=$temp;codexPath=$codexStub}} | ConvertTo-Json -Depth 10 -Compress
        $codex = R announce @{AddressJson=$codexAddress;Label='codex-implementation'}
        $queued = R send @{To=$codex.id;From='planning';Text='A native queue message; not a completion claim.';MessageId='codex-native-one'}
        if ($queued.state -ne 'accepted') { throw "Codex launcher fixture did not accept: $($queued.detail)" }
        $arguments = @(Get-Content -LiteralPath $codexLog | ForEach-Object { ,(ConvertFrom-Json $_) })
        Check ($queued.state -eq 'accepted' -and -not $queued.wakeRequested -and $arguments[0][0] -eq 'queue' -and $arguments[0][2] -eq 'native-codex-thread') 'generic Codex routing invokes the documented queue with an exact destination and no mandatory source enrollment'
        $null = R send @{To=$codex.id;From='planning';Text='A native queue message; not a completion claim.';MessageId='codex-native-one'}
        Check (@(Get-Content -LiteralPath $codexLog).Count -eq 1) 'a stable Codex relay message ID does not queue twice'
        $wake = R send @{To=$codex.id;Text='Resume only because this send explicitly asks for it.';MessageId='codex-wake-one';Wake=$true}
        $lastArgs = Get-Content -LiteralPath $codexLog | Select-Object -Last 1 | ConvertFrom-Json
        Check ($wake.wakeRequested -and $wake.state -eq 'accepted' -and $lastArgs -contains '--resume') 'Codex resume is an explicit request, not implied by registration or falsely certified as success'
        $count = @(Get-Content -LiteralPath $codexLog).Count
        $quietCodex = R send @{To=$codex.id;Text='No invented quiet mode';MessageId='codex-quiet';Delivery='context'}
        Check ($quietCodex.state -eq 'unsupported' -and @(Get-Content -LiteralPath $codexLog).Count -eq $count) 'Codex queue does not pretend to provide quiet context delivery'
        $env:CODEX_RELAY_FIXTURE_FAILURE = '1'
        $failedQueue = R send @{To=$codex.id;Text='An unconfirmed native failure';MessageId='codex-uncertain'}
        $null = R send @{To=$codex.id;Text='An unconfirmed native failure';MessageId='codex-uncertain'}
        Check ($failedQueue.state -eq 'unknown' -and @(Get-Content -LiteralPath $codexLog).Count -eq ($count+1)) 'Codex queue errors remain unconfirmed and are never automatically resubmitted'
        $null = R forget @{To=$codex.id}
    } finally { $env:CODEX_RELAY_FIXTURE_LOG=$savedLog; $env:CODEX_RELAY_FIXTURE_FAILURE=$savedFailure }

    $followup = Join-Path $repo 'bin/followup.ps1'
    $expiry = [DateTimeOffset]::UtcNow.AddHours(1).ToString('o')
    $count = Count-Posts 'ses_existing'
    $armed = & $followup arm -StateHome $state -Id bounded -To $b.id -From planning -Text 'One chosen nudge' -MaxNudges 1 -ExpiresAt $expiry | ConvertFrom-Json
    Check (-not $armed.runnerStarted -and (Count-Posts 'ses_existing') -eq $count) 'optional follow-up arm never starts a watcher or sends immediately'
    $first = & $followup once -StateHome $state -Id bounded -ForceDue | ConvertFrom-Json
    $exhausted = & $followup once -StateHome $state -Id bounded -ForceDue | ConvertFrom-Json
    Check ($first.attempts -eq 1 -and $exhausted.state -eq 'exhausted' -and (Count-Posts 'ses_existing') -eq ($count+1)) 'finite follow-up consumes at most its configured nudge count'
    $question = R send @{To=$b.id; From='planning'; Text='Question for a finite reminder'; MessageId='follow-question'; Delivery='context'}
    $null = & $followup arm -StateHome $state -Id question -To $b.id -From planning -Text 'Please answer the outstanding question' -QuestionId follow-question -ExpiresAt $expiry
    $nudge = & $followup once -StateHome $state -Id question -ForceDue | ConvertFrom-Json
    $count = Count-Posts 'ses_existing'
    $null = R reply @{InReplyTo=$nudge.lastMessageId; From=$b.id; Text='Here is the answer.'; Delivery='context'}
    $answered = & $followup once -StateHome $state -Id question -ForceDue | ConvertFrom-Json
    Check ($answered.state -eq 'reply-observed' -and (Count-Posts 'ses_existing') -eq $count) 'a correlated reply ends follow-up without an acknowledgement loop'
    $null = & $followup arm -StateHome $state -Id busy -To $b.id -Text 'Do not wake a busy tool' -ExpiresAt $expiry
    $null = Invoke-RestMethod "$serverUrl/test/session-state?session=ses_existing&type=busy" -NoProxy
    $busy = & $followup once -StateHome $state -Id busy -ForceDue | ConvertFrom-Json
    $null = Invoke-RestMethod "$serverUrl/test/session-state?session=ses_existing&type=idle" -NoProxy
    $stopped = & $followup stop -StateHome $state -Id busy | ConvertFrom-Json
    Check ($busy.attempts -eq 0 -and $stopped.state -eq 'stopped') 'busy observations spend no budget and explicit cancellation stops the helper'
    $null = & $followup arm -StateHome $state -Id uncertain -To $b.id -Text 'simulate-unobserved' -ExpiresAt $expiry
    $unobserved = & $followup once -StateHome $state -Id uncertain -ForceDue | ConvertFrom-Json
    $count = Count-Posts 'ses_existing'
    $unobservedAgain = & $followup once -StateHome $state -Id uncertain -ForceDue | ConvertFrom-Json
    Check ($unobserved.attempts -eq 1 -and $unobservedAgain.attempts -eq 1 -and (Count-Posts 'ses_existing') -eq $count) 'an uncertain nudge is reconciled instead of replaced by another send'
    $expiredPath = Join-Path $state 'followups/uncertain.json'
    $expiredRecord = Get-Content -Raw -LiteralPath $expiredPath | ConvertFrom-Json
    $expiredRecord.expiresAt = [DateTimeOffset]::UtcNow.AddSeconds(-1).ToString('o')
    $expiredRecord | ConvertTo-Json -Depth 30 | Set-Content -LiteralPath $expiredPath
    $expired = & $followup once -StateHome $state -Id uncertain | ConvertFrom-Json
    Check ($expired.state -eq 'expired') 'expiry ends follow-up even when every useful operation remains unavailable'
    $count = Count-Posts 'ses_existing'
    $null = & $followup arm -StateHome $state -Id short-run -To $b.id -Text 'Must never become due' -ExpiresAt ([DateTimeOffset]::UtcNow.AddSeconds(1).ToString('o'))
    $run = & $followup run -StateHome $state -Id short-run | ConvertFrom-Json
    Check ($run.state -eq 'expired' -and $run.attempts -eq 0 -and (Count-Posts 'ses_existing') -eq $count) 'an explicitly run helper exits at expiry even if no nudge ever becomes due'

    $creation = R create @{Server=$serverUrl; Directory='C:\new fixture session'; Username='mock-user'; PasswordEnv='COORD_TEST_PASSWORD'; RequestId='new-one'; Title='Choose role later'}
    $count = (Invoke-RestMethod "$serverUrl/test/creation-count" -NoProxy).count
    $creationAgain = R create @{Server=$serverUrl; Directory='C:\new fixture session'; Username='mock-user'; PasswordEnv='COORD_TEST_PASSWORD'; RequestId='new-one'; Title='Choose role later'}
    Check ($creation.state -eq 'created' -and $creationAgain.address.session -ceq $creation.address.session -and (Invoke-RestMethod "$serverUrl/test/creation-count" -NoProxy).count -eq $count) 'creation is independent of a role and a stable request ID never creates twice'
    $before = @(R list).Count
    $null = R interrupt @{AddressJson=($creation.address|ConvertTo-Json -Depth 10 -Compress); Yes=$true}
    $null = R 'delete-session' @{AddressJson=($creation.address|ConvertTo-Json -Depth 10 -Compress); Yes=$true}
    Check (@(R list).Count -eq $before) 'native lifecycle and discovery membership are separate actions'
    $allRecords = @(Get-ChildItem -LiteralPath (Join-Path $state 'messages') -Filter '*.json' | ForEach-Object { Get-Content -Raw -LiteralPath $_.FullName }) -join ''
    Check (-not $allRecords.Contains('test-only') -and -not (Test-Path (Join-Path $state 'supervision'))) 'no secret values, mandatory watcher, or managed task ledger are introduced'
    . (Join-Path $repo 'bin/opencode-session.ps1')
    $normalized = @(ConvertFrom-OpenCodeMessages @(
        [pscustomobject]@{ type='assistant'; time=[pscustomobject]@{created=2}; finish='stop'; content=@([pscustomobject]@{type='text';text='answer'}) },
        [pscustomobject]@{ type='user'; time=[pscustomobject]@{created=1}; text='question' }
    ))
    Check ($normalized[0].info.role -eq 'user' -and $normalized[-1].info.finish -eq 'stop' -and $normalized[-1].parts[0].text -eq 'answer') 'v2 native message content is normalized chronologically for the optional managed workflow'
    "Relay fixtures: $passed passed"
} finally {
    try { Invoke-RestMethod "$serverUrl/shutdown" -NoProxy -TimeoutSec 2 | Out-Null } catch {}
    if (-not $server.WaitForExit(5000)) { $server.Kill() }
    $server.Dispose()
    $env:COORD_TEST_PASSWORD = $beforePassword
    if (Test-Path -LiteralPath $temp) { Remove-Item -LiteralPath $temp -Recurse -Force }
}
