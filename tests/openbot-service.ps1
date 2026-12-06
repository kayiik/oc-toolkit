[CmdletBinding()]
param()
Set-StrictMode -Version Latest
$ErrorActionPreference='Stop'
$repo=Split-Path -Parent $PSScriptRoot
$relay=Join-Path $repo 'bin/relay.ps1'
$temp=Join-Path ([IO.Path]::GetTempPath()) ('toolkit-openbot-'+[guid]::NewGuid().ToString('N'))
$store=Join-Path $temp 'automation'
$state=Join-Path $temp 'state'
$process=$null; $url=$null; $passed=0
function Check([bool]$Condition,[string]$Name) { if(-not $Condition){throw "FAIL: $Name"}; $script:passed++; "PASS $Name" }
function Address([string]$Agent='agent-one') { @{tool='openbot';session=$Agent;route=@{transport='local-scripts';kind='agent';automationDir=$store}} }
function Relay([string]$Action,[hashtable]$Parameters=@{}) { & $relay $Action -StateHome $state @Parameters|ConvertFrom-Json -AsHashtable -Depth 50 }
function Send([string]$Agent,[string]$Key) { Relay send @{AddressJson=((Address $Agent)|ConvertTo-Json -Compress -Depth 20);Text='Synthetic service fixture';MessageId=$Key;CorrelationId='fixture-root'} }
function Report { Invoke-RestMethod "$url/test/report" -NoProxy -TimeoutSec 2 }
try {
    $start=[Diagnostics.ProcessStartInfo]::new((Get-Command node).Source)
    $start.UseShellExecute=$false; $start.CreateNoWindow=$true
    $start.RedirectStandardOutput=$true; $start.RedirectStandardError=$true
    foreach($arg in @((Join-Path $PSScriptRoot 'mock-openbot.mjs'),$store)) { $start.ArgumentList.Add($arg) }
    $process=[Diagnostics.Process]::Start($start)
    $ready=$process.StandardOutput.ReadLineAsync()
    if(-not $ready.Wait(10000)) { throw 'Synthetic OpenBot service did not become ready.' }
    $url=($ready.Result|ConvertFrom-Json).url
    $address=Address
    $worker=Relay announce @{AddressJson=($address|ConvertTo-Json -Compress -Depth 20);Label='fixture-service'}
    Check ($worker.address.tool -eq 'openbot') 'existing optional discovery can hold a configured service identity without a new registry'
    $source=@{tool='opencode';session='ses_fixtureSource';route=@{server='http://127.0.0.1:1';passwordEnv='FIXTURE_UNUSED_PASSWORD'}}
    $sent=Relay send @{To=$worker.id;ReplyAddressJson=($source|ConvertTo-Json -Compress -Depth 20);Text="Synthetic request.`n`nPreserve its body.";MessageId='service-one';CorrelationId='fixture-root'}
    $report=Report
    Check ($sent.state -eq 'accepted' -and $report.posts -eq 1 -and $sent.nativeReference.deliveryId -eq 'delivery-1') 'documented exact-agent message admission records its real delivery ID without claiming turn completion'
    Check ($report.requests[0].body.clientMessageId -ceq $sent.nativeKey -and $sent.nativeKey.StartsWith('relay-') -and $report.requests[0].body.text.Contains('correlation-id: fixture-root') -and $report.requests[0].body.text.Contains('reply-to: ')) 'payload-scoped stable native key and existing correlation/saved-return envelope are reused'
    $again=Relay send @{To=$worker.id;ReplyAddressJson=($source|ConvertTo-Json -Compress -Depth 20);Text="Synthetic request.`n`nPreserve its body.";MessageId='service-one';CorrelationId='fixture-root'}
    Check ($again.repeated -and (Report).posts -eq 1) 'the same relay key does not send again even within native deduplication retention'
    $observed=Relay delivery @{ReceiptPath=$sent.receipt}
    Check ($observed.nativeDelivery.status -eq 'completed' -and $observed.nativeDelivery.id -eq 'delivery-1' -and (Report).posts -eq 1) 'saved delivery read is GET-only and returns separately labeled native status and answer'
    $refused=$false
    try { $null=Send 'Same display name' 'no-name' } catch { $refused=$true }
    Check ($refused -and (Report).posts -eq 1) 'display names are not silently resolved as configured native agent IDs'
    $refused=$false
    try { $null=Send 'agent-disabled' 'no-disabled' } catch { $refused=$true }
    Check ($refused -and (Report).posts -eq 1) 'an agent absent from native enabled discovery is refused before message submission'
    foreach($kind in @('channel','thread')) {
        $other=Address; $other.route.kind=$kind; $other.route.automationDir='C:\does-not-exist'
        $unsupported=Relay send @{AddressJson=($other|ConvertTo-Json -Depth 20 -Compress);MessageId="no-$kind";Text='Do not remap to agent chat.'}
        Check ($unsupported.state -eq 'unsupported' -and -not $unsupported.submitted -and (Report).posts -eq 1) "$kind destinations are explicit unsupported operations, not a fallback to agent chat"
    }
    $quiet=Relay send @{To=$worker.id;Text='Do not wake';MessageId='no-quiet';Delivery='context'}
    Check ($quiet.state -eq 'unsupported' -and (Report).posts -eq 1) 'quiet delivery does not silently become an active agent message'
    $unsupported=Relay receive @{To=$worker.id}
    Check ($unsupported.state -eq 'unsupported' -and (Report).posts -eq 1) 'delivery answers are not relabeled as general native inbox receive'
    foreach($agent in @('agent-uncertain','agent-redirect','agent-wrong','agent-large','agent-rejected')) {
        $before=(Report).posts; $key="probe-$agent"
        $unknown=Send $agent $key; $repeat=Send $agent $key
        Check ($unknown.state -eq 'unknown' -and $repeat.repeated -and (Report).posts -eq $before+1) "$agent preserves one uncertain/rejected receipt with no replacement send"
    }
    Check ((Report).redirected -eq 0) 'the native bearer credential never follows an HTTP redirect'
    $serialized=Get-ChildItem (Join-Path $state 'messages') -Filter '*.json'|ForEach-Object {Get-Content -Raw -LiteralPath $_.FullName}
    $token=[IO.File]::ReadAllText((Join-Path $store 'token'))
    Check (-not (($serialized -join "`n").Contains($token))) 'credential values and potentially secret-bearing error bodies never enter relay receipts'
    foreach($bad in @('https://example.invalid:443','http://localhost:12','http://127.0.0.1:12/path','http://127.0.0.1:12?token=not-a-real-secret')) {
        [IO.File]::WriteAllText((Join-Path $store 'url'),$bad)
        $refused=$false
        try { $null=Send 'agent-one' ('bad-'+[guid]::NewGuid().ToString('N')) } catch { $refused=$true }
        Check $refused 'the native store cannot turn the local service adapter into a remote endpoint or credential-bearing URL'
    }
    [IO.File]::WriteAllText((Join-Path $store 'url'),$url)
    $bad=Address; $bad.route.token='literal-not-allowed'
    $refused=$false
    try { $null=Relay send @{AddressJson=($bad|ConvertTo-Json -Depth 20 -Compress);MessageId='no-token';Text='Refuse inline credentials.'} } catch { $refused=$true }
    Check $refused 'route data contains credential-store references, not inline native tokens'
    $otherState=Join-Path $temp 'another-state'
    $other=& $relay send -StateHome $otherState -AddressJson ($address|ConvertTo-Json -Compress -Depth 20) -MessageId service-one -Text 'A separate sender reuses its local ID.' | ConvertFrom-Json -AsHashtable -Depth 40
    Check ($other.state -eq 'accepted' -and $other.nativeKey -cne $sent.nativeKey -and $other.nativeReference.deliveryId -cne $sent.nativeReference.deliveryId) 'independent senders reusing local message IDs cannot silently deduplicate into another native payload'
    $badReceipt=Get-Content -Raw -LiteralPath $sent.receipt|ConvertFrom-Json -AsHashtable
    $badReceipt.nativeReference.deliveryId='delivery-mismatch'
    $badPath=Join-Path $temp 'bad-delivery.json'
    [IO.File]::WriteAllText($badPath,($badReceipt|ConvertTo-Json -Depth 40))
    $refused=$false
    try { $null=Relay delivery @{ReceiptPath=$badPath} } catch { $refused=$true }
    Check $refused 'saved native status cannot be substituted with a different delivery ID'
    "OpenBot service fixtures: $passed passed (synthetic local API; no OpenBot account, remote Team transport or model)"
} finally {
    if($url) { try { $null=Invoke-RestMethod "$url/test/stop" -NoProxy -TimeoutSec 2 } catch {} }
    if($process) { if(-not $process.WaitForExit(3000)){$process.Kill($true)}; $process.Dispose() }
    if(Test-Path -LiteralPath $temp) { Remove-Item -LiteralPath $temp -Recurse -Force }
}
