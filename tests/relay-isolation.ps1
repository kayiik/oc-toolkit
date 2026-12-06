[CmdletBinding()]
param()
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$repo = Split-Path -Parent $PSScriptRoot
$relay = Join-Path $repo 'bin/relay.ps1'
$followup = Join-Path $repo 'bin/followup.ps1'
$temp = Join-Path ([IO.Path]::GetTempPath()) ('toolkit-isolation-' + [guid]::NewGuid().ToString('N'))
$states = @{ a=(Join-Path $temp 'a'); b=(Join-Path $temp 'b'); c=(Join-Path $temp 'c') }
$servers = @()
$before = $env:COORD_ISOLATION_PASSWORD
$env:COORD_ISOLATION_PASSWORD = 'test-only'
$passed = 0
function Check([bool]$Condition, [string]$Name) {
    if (-not $Condition) { throw "FAIL: $Name" }
    $script:passed++; "PASS $Name"
}
function Relay([string]$State, [string]$Action, [hashtable]$Parameters=@{}) {
    & $relay $Action -StateHome $states[$State] @Parameters | ConvertFrom-Json -AsHashtable -Depth 50 -DateKind String
}
function Count([string]$Server) { (Invoke-RestMethod "$Server/test/post-count?session=ses_existing" -NoProxy).count }
try {
    foreach ($name in @('a','b')) {
        $probe = [Net.Sockets.TcpListener]::new([Net.IPAddress]::Loopback,0)
        $probe.Start(); $port = ([Net.IPEndPoint]$probe.LocalEndpoint).Port; $probe.Stop()
        $start = [Diagnostics.ProcessStartInfo]::new((Get-Command pwsh).Source)
        $start.UseShellExecute=$false; $start.CreateNoWindow=$true
        foreach ($arg in @('-NoProfile','-File',(Join-Path $PSScriptRoot 'mock-server.ps1'),'-Port',"$port",'-V2')) { $start.ArgumentList.Add($arg) }
        $process = [Diagnostics.Process]::Start($start)
        $url = "http://127.0.0.1:$port"
        $servers += @{ process=$process; url=$url }
        $ready = $false
        for ($n=0;$n -lt 40;$n++) {
            try { $null=Invoke-RestMethod "$url/health" -NoProxy -TimeoutSec 1; $ready=$true; break }
            catch { Start-Sleep -Milliseconds 100 }
        }
        if (-not $ready) { throw 'Development-only native-shaped fixture did not start.' }
    }
    # Deliberately identical native IDs on distinct runtimes.
    $addressA = @{tool='opencode';session='ses_existing';route=@{server=$servers[0].url;directory='C:\mock lane ü';username='mock-user';passwordEnv='COORD_ISOLATION_PASSWORD'}}
    $addressB = @{tool='opencode';session='ses_existing';route=@{server=$servers[1].url;directory='C:\mock lane ü';username='mock-user';passwordEnv='COORD_ISOLATION_PASSWORD'}}
    $a = Relay a announce @{AddressJson=($addressA|ConvertTo-Json -Depth 20 -Compress);Label='planner'}
    $null = Relay a announce @{AddressJson=($addressB|ConvertTo-Json -Depth 20 -Compress);Label='worker'}
    $b = Relay b announce @{AddressJson=($addressB|ConvertTo-Json -Depth 20 -Compress);Label='worker'}
    $null = Relay b announce @{AddressJson=($addressA|ConvertTo-Json -Depth 20 -Compress);Label='planner'}
    $receivedEmpty = @(Relay b receive @{To='worker'})
    Check ($receivedEmpty.Count -eq 0) 'receive does not fabricate messages from an empty native destination'
    $question = Relay a send @{To='worker';From='planner';Text="Review this bounded assignment.`n`nKeep this paragraph.";MessageId='assignment-one';CorrelationId='local-work';Delivery='context'}
    $incoming = @(Relay b receive @{To='worker'})
    Check ($incoming.Count -eq 1 -and $incoming[0].body -ceq $question.body -and $incoming[0].correlationId -eq 'local-work') 'independent state imports the exact native envelope and multiline body'
    Check (-not $incoming[0].sender.attested -and -not (Test-Path (Join-Path $states.b 'messages/assignment-one.json'))) 'native observation preserves asserted identity without pretending to share or authenticate the sender receipt'
    $expiry=[DateTimeOffset]::UtcNow.AddHours(1).ToString('o')
    $armed=& $followup arm -StateHome $states.a -Id local-two -To worker -From planner -Text 'Please return the reviewed result.' -QuestionId assignment-one -ExpiresAt $expiry | ConvertFrom-Json -AsHashtable -Depth 40
    Check ($armed.record.from -ceq $a.id -and -not $armed.runnerStarted) 'follow-up snapshots the configured sender identity and starts no watcher'
    $otherA=@{tool='opencode';session='ses_controller';route=@{server=$servers[0].url;directory='C:\mock coordinator';username='mock-user';passwordEnv='COORD_ISOLATION_PASSWORD'}}
    $null=Relay a announce @{AddressJson=($otherA|ConvertTo-Json -Depth 20 -Compress);Label='planner'}
    $nudge=& $followup once -StateHome $states.a -Id local-two -ForceDue | ConvertFrom-Json -AsHashtable -Depth 40
    $received=@(Relay b receive @{To='worker'})
    $nudgeRecord=@($received|Where-Object messageId -ceq $nudge.lastMessageId)[0]
    Check ($nudge.attempts -eq 1 -and $nudgeRecord.replyTo.route.server -eq $servers[0].url -and $nudgeRecord.replyTo.session -eq 'ses_existing') 'label reuse does not redirect a saved follow-up return route'
    Check ($nudgeRecord.inReplyTo -ceq 'assignment-one' -and $nudgeRecord.correlationId -ceq 'local-work') 'follow-up carries the original message link and root correlation'
    $answer=Relay b reply @{InReplyTo=$nudge.lastMessageId;From='worker';Text='Reviewed result from the explicitly addressed peer.';MessageId='answer-one';Delivery='context'}
    Check ($answer.target.route.server -eq $servers[0].url -and $answer.target.session -eq 'ses_existing' -and $answer.correlationId -ceq 'local-work') 'reply crosses independent states and returns to the exact saved runtime despite colliding native IDs'
    $count=Count $servers[1].url
    $stopped=& $followup once -StateHome $states.a -Id local-two -ForceDue | ConvertFrom-Json -AsHashtable -Depth 40
    Check ($stopped.state -eq 'reply-observed' -and (Count $servers[1].url) -eq $count) 'native receive stops finite follow-up after the correlated return with no replacement send'
    $answers=@(Relay a receive @{To=$a.id})
    $again=Relay b reply @{InReplyTo=$nudge.lastMessageId;From='worker';Text='Reviewed result from the explicitly addressed peer.';MessageId='answer-one';Delivery='context'}
    Check ($answers.Count -eq 1 -and $again.repeated -and (Count $servers[0].url) -eq 1) 'repeat receive and stable reply keys do not duplicate native delivery'

    $null=Relay c announce @{AddressJson=($otherA|ConvertTo-Json -Depth 20 -Compress);Label='other-sender'}
    $null=Relay c send @{AddressJson=($addressB|ConvertTo-Json -Depth 20 -Compress);From='other-sender';Text='Independent sender reuses its local key.';MessageId='assignment-one';Delivery='context'}
    $all=@(Relay b receive @{To='worker'})
    Check (@($all|Where-Object messageId -ceq 'assignment-one').Count -eq 2) 'incoming message keys are namespaced by configured return identity as well as exact native destination'
    $ambiguous=$false
    try { $null=Relay b reply @{InReplyTo='assignment-one';From='worker';Text='Must not guess';MessageId='ambiguous'} } catch { $ambiguous=$_.Exception.Message -match 'unique incoming' }
    Check $ambiguous 'a colliding incoming key requires the selected receipt rather than a newest-sender guess'
    $original=@($all|Where-Object {$_.messageId -ceq 'assignment-one' -and $_.replyTo.session -ceq 'ses_existing'})[0]
    $explicit=Relay b reply @{ReceiptPath=$original.receipt;From='worker';Text='Explicit receipt selected.';MessageId='explicit-receipt';Delivery='context'}
    Check ($explicit.target.route.server -eq $servers[0].url -and $explicit.target.session -ceq 'ses_existing') 'explicit incoming receipt disambiguates a return without changing discovery'
    Check (-not (Get-Content -Raw -LiteralPath $original.receipt).Contains('test-only')) 'incoming evidence stores credential references, never credential values'
    "Isolated relay fixtures: $passed passed (two loopback mocks; not native host qualification)"
} finally {
    foreach ($server in $servers) {
        try { Invoke-RestMethod "$($server.url)/shutdown" -NoProxy -TimeoutSec 1 | Out-Null } catch {}
        if (-not $server.process.WaitForExit(3000)) { $server.process.Kill() }
        $server.process.Dispose()
    }
    $env:COORD_ISOLATION_PASSWORD=$before
    if (Test-Path -LiteralPath $temp) { Remove-Item -LiteralPath $temp -Recurse -Force }
}
