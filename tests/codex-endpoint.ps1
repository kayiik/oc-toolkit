[CmdletBinding()]
param()
Set-StrictMode -Version Latest
$ErrorActionPreference='Stop'
$repo=Split-Path -Parent $PSScriptRoot
. (Join-Path $repo 'bin/codex-queue.ps1')
$temp=Join-Path ([IO.Path]::GetTempPath()) ('toolkit-codex-endpoint-'+[guid]::NewGuid().ToString('N'))
[IO.Directory]::CreateDirectory($temp)|Out-Null
$stub=Join-Path $temp 'codex-fixture.ps1'
$log=Join-Path $temp 'calls.jsonl'
$devHome=Join-Path $temp 'isolated-home'
[IO.Directory]::CreateDirectory($devHome)|Out-Null
$before=@{}
foreach($key in @('COORD_CODEX_ENDPOINT_LOG','COORD_CODEX_ENDPOINT_TOKEN','CODEX_HOME')){$before[$key]=[Environment]::GetEnvironmentVariable($key)}
$env:COORD_CODEX_ENDPOINT_LOG=$log
$env:COORD_CODEX_ENDPOINT_TOKEN='fixture-only'
$passed=0
function Check([bool]$Condition,[string]$Name){if(-not $Condition){throw "FAIL: $Name"};$script:passed++;"PASS $Name"}
[IO.File]::WriteAllText($stub,@'
$row=@{arguments=@($args);home=$env:CODEX_HOME;credentialReferenceAvailable=[bool]$env:COORD_CODEX_ENDPOINT_TOKEN}
[IO.File]::AppendAllText($env:COORD_CODEX_ENDPOINT_LOG,($row|ConvertTo-Json -Compress)+"`n")
'@)
try{
    $accepted=Submit-CodexQueue -Session 'fixture-thread' -Text 'A bounded native input.' -Program $stub -Directory $temp `
        -Remote 'ws://127.0.0.1:49123' -RemoteAuthTokenEnv 'COORD_CODEX_ENDPOINT_TOKEN' -CodexHome $devHome
    $row=Get-Content -LiteralPath $log|Select-Object -Last 1|ConvertFrom-Json
    Check ($accepted.state -eq 'accepted' -and $row.arguments -contains '--remote' -and $row.arguments -contains 'ws://127.0.0.1:49123') 'explicit configured native endpoint is passed instead of falling through to a live local daemon'
    Check (-not ($row.arguments -contains '-C')) 'remote queue does not mix local-server directory flags into the native remote-client contract'
    Check ($row.arguments -contains '--remote-auth-token-env' -and $row.arguments -contains 'COORD_CODEX_ENDPOINT_TOKEN' -and -not ($row.arguments -contains 'fixture-only')) 'Codex receives a credential reference, never a token argument'
    Check ($row.home -eq $devHome -and [Environment]::GetEnvironmentVariable('CODEX_HOME') -eq $before.CODEX_HOME) 'development home is scoped to the child process and does not mutate the host home'
    $count=@(Get-Content -LiteralPath $log).Count
    foreach($case in @(
        @{Remote='ws://peer.example.invalid:49123';RemoteAuthTokenEnv='COORD_CODEX_ENDPOINT_TOKEN'},
        @{Remote='wss://peer.example.invalid';RemoteAuthTokenEnv=''},
        @{Remote='ws://user:forbidden@127.0.0.1:49123';RemoteAuthTokenEnv=''},
        @{Remote='ws://127.0.0.1:49123?credential=forbidden';RemoteAuthTokenEnv=''},
        @{Remote='';RemoteAuthTokenEnv='COORD_CODEX_ENDPOINT_TOKEN'}
    )){
        $result=Submit-CodexQueue -Session 'fixture-thread' -Text 'Do not dispatch.' -Program $stub @case
        Check ($result.state -eq 'unavailable' -and @(Get-Content -LiteralPath $log).Count -eq $count) 'unsafe or incomplete remote configuration refuses before launcher execution'
    }
    $remote=Submit-CodexQueue -Session 'fixture-thread' -Text 'A configured authenticated peer.' -Program $stub `
        -Remote 'wss://peer.example.invalid' -RemoteAuthTokenEnv 'COORD_CODEX_ENDPOINT_TOKEN'
    Check ($remote.state -eq 'accepted') 'configured non-loopback native endpoint requires WSS and an available credential reference'
    Check (-not (Get-Content -Raw -LiteralPath $log).Contains('fixture-only')) 'fixture logs demonstrate that remote credential values never enter the argument envelope'
    "Codex endpoint fixtures: $passed passed (launcher contract only; no remote server connection)"
}finally{
    foreach($key in $before.Keys){[Environment]::SetEnvironmentVariable($key,$before[$key])}
    if(Test-Path -LiteralPath $temp){Remove-Item -LiteralPath $temp -Recurse -Force}
}
