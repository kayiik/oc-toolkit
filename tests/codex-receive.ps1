[CmdletBinding()]
param()
Set-StrictMode -Version Latest
$ErrorActionPreference='Stop'
$repo=Split-Path -Parent $PSScriptRoot
. (Join-Path $repo 'bin/opencode-session.ps1')
. (Join-Path $repo 'bin/codex-queue.ps1')
. (Join-Path $repo 'bin/codex-session.ps1')
. (Join-Path $repo 'bin/relay-envelope.ps1')
$calls=@()
$wrongId=$false
$wrongDirectory=$false
$passed=0
function Check([bool]$Condition,[string]$Name){if(-not $Condition){throw "FAIL: $Name"};$script:passed++;"PASS $Name"}
function Invoke-CodexAppServerRequest {
    param($Route,[string]$Method,[hashtable]$Parameters,[int]$TimeoutSeconds)
    $script:calls+=@{method=$Method;parameters=$Parameters}
    switch($Method){
        'thread/read' { return @{thread=@{id=$(if($script:wrongId){'another-thread'}else{'fixture-thread'});cwd=$(if($script:wrongDirectory){'C:\other'}else{'C:\fixture'})}} }
        'thread/items/list' { return @{data=@(@{item=@{id='native-history';type='userMessage';content=@(@{type='text';text="[relay:history-one]`n`nObserved native history."})}},@{item=@{id='assistant-not-an-envelope';type='agentMessage';text='Do not import assistant claims as incoming messages.'}})} }
        'thread/queue/list' { return @{data=@(@{id='native-queue';clientUserMessageId='client-input';input=@(@{type='text';text="[relay:queue-one]`n`nPending native queue input."})})} }
        default { throw 'Unexpected native operation in fixture.' }
    }
}
$target=@{tool='codex';session='fixture-thread';route=@{remote='ws://127.0.0.1:49123';directory='C:\fixture'}}
$refused=$false
try{$null=Get-CodexNativeMessages $target}catch{$refused=$true}
Check ($refused -and $calls.Count -eq 0) 'native Codex receive is explicit opt-in, not an implicit daemon/history probe'
$target.route.nativeRead='false';$refused=$false
try{$null=Get-CodexNativeMessages $target}catch{$refused=$true}
Check ($refused -and $calls.Count -eq 0) 'a string false cannot accidentally enable native history access'
$target.route.nativeRead=$true
$history=@(Get-CodexNativeMessages $target -Limit 7)
Check ($history.Count -eq 1 -and $history[0].observedIn -ceq 'native-codex-history') 'bounded native user input is extracted without importing assistant statements'
Check ($calls[-1].method -ceq 'thread/items/list' -and $calls[-1].parameters.limit -eq 7 -and $calls[-1].parameters.sortDirection -eq 'desc') 'history observation uses documented bounded pagination rather than unbounded thread hydration'
$target.route.experimentalQueue=$true
$both=@(Get-CodexNativeMessages $target)
Check ($both.Count -eq 2 -and @($both|Where-Object observedIn -ceq 'native-codex-queue').Count -eq 1) 'queue and persisted native history are separate observation paths'
$wrongId=$true;$refused=$false
try{$null=Get-CodexNativeMessages $target}catch{$refused=$true}
Check $refused 'a different native thread is refused before reading its inputs'
$wrongId=$false;$wrongDirectory=$true;$refused=$false
try{$null=Get-CodexNativeMessages $target}catch{$refused=$true}
Check $refused 'a different native working directory is refused'
$envelope=ConvertFrom-RelayEnvelope "[relay:fixture-one]`ncorrelation-id: fixture-root`n`nFirst paragraph.`n`nSecond paragraph."
Check ($envelope.correlationId -ceq 'fixture-root' -and $envelope.body.Contains("`n`n")) 'envelope parsing preserves multiline body and explicit root context'
Check ($null -eq (ConvertFrom-RelayEnvelope "untrusted prefix`n[relay:fixture-one]`n`nNot an envelope")) 'embedded marker text is not silently promoted to a transport envelope'
Check ($null -eq (ConvertFrom-RelayEnvelope "[relay:fixture-one]`nreply-to: {}`nreply-to: {}`n`nConflicting headers")) 'duplicate reply headers are refused'
Check ($null -eq (ConvertFrom-RelayEnvelope "[relay:../outside]`n`nNo path traversal")) 'incoming message IDs cannot escape the receipt namespace'
"Codex receive/envelope fixtures: $passed passed (no native server or model)"
