[CmdletBinding()]
param([string]$Binary)
Set-StrictMode -Version Latest
$ErrorActionPreference='Stop'
$repo=Split-Path -Parent $PSScriptRoot
if (-not $Binary) {
    $Binary=Join-Path $repo $(if ($IsWindows) {'target/debug/oc-toolkit.exe'} else {'target/debug/oc-toolkit'})
}
$core=(Resolve-Path -LiteralPath $Binary).Path
$relay=Join-Path $repo 'bin/relay.ps1';$coord=Join-Path $repo 'bin/coord.ps1'
$tmp=Join-Path ([IO.Path]::GetTempPath()) ('rust-shared-route-'+[guid]::NewGuid().ToString('N'))
$state=Join-Path $tmp 'book';$receiver=Join-Path $tmp 'receiver'
$envBefore=@($env:OC_TOOLKIT_RUST_CORE,$env:OC_TOOLKIT_LEGACY_RELAY,$env:COORD_TEST_PASSWORD)
$env:OC_TOOLKIT_RUST_CORE=$core;$env:OC_TOOLKIT_LEGACY_RELAY=$relay;$env:COORD_TEST_PASSWORD='test-only'
$worker='ses_fixtureworker0002';$sender='ses_fixturecoord0001'
$server=$null;$passed=0
function Check($condition,$name) { if(-not $condition){throw "FAIL $name"};$script:passed++; "PASS $name" }
function Posts($id) { (Invoke-RestMethod "$base/test/post-count?session=$id" -NoProxy).count }
function Native($params,[int]$Exit=0){
    $out=& $core @params 2>$null
    if ($LASTEXITCODE -ne $Exit) {throw "Unexpected Rust exit $LASTEXITCODE for $($params[0]); expected $Exit"}
    if($out){$out|ConvertFrom-Json -AsHashtable -Depth 40}
}
try {
    [IO.Directory]::CreateDirectory($tmp)|Out-Null
    $tcp=[Net.Sockets.TcpListener]::new([Net.IPAddress]::Loopback,0);$tcp.Start();$port=$tcp.LocalEndpoint.Port;$tcp.Stop()
    $base="http://127.0.0.1:$port"
    $pi=[Diagnostics.ProcessStartInfo]::new((Get-Command pwsh).Source);$pi.UseShellExecute=$false;$pi.CreateNoWindow=$true
    foreach($arg in @('-NoProfile','-File',(Join-Path $PSScriptRoot 'mock-server.ps1'),'-Port',"$port",'-FreshDirectory',$tmp,'-V2')){$pi.ArgumentList.Add($arg)}
    $server=[Diagnostics.Process]::Start($pi);$ready=$false
    for($i=0;$i -lt 50;$i++){try{$null=Invoke-RestMethod "$base/health" -NoProxy -TimeoutSec 1;$ready=$true;break}catch{Start-Sleep -Milliseconds 100}}
    if(-not $ready){throw 'isolated fixture unavailable'}
    $route=@{Server=$base;Directory=$tmp;Username='mock-user';PasswordEnv='COORD_TEST_PASSWORD'}
    foreach($homePath in @($state,$receiver)){
        $null=& $relay announce -StateHome $homePath -Label worker -Session $worker @route
        $null=& $relay announce -StateHome $homePath -Label planner -Session $sender @route
    }
    $resolved=Native @('resolve','--state',$state,'--to','worker')
    Check ($resolved.adapter -ceq 'rust-opencode' -and $resolved.address.session -ceq $worker -and $resolved.address.route.server -ceq $base) 'native Rust resolves the existing relay registration, no second contact database'
    $question=@('send','--state',$state,'--to','worker','--from','planner','--id','rust-note','--root','fixture-root','--text','Notice ü.')
    $one=Native $question
    Check ($one.state -ceq 'accepted' -and $one.nativeReference -and $one.transport -ceq 'rust-opencode') 'plain named Rust send returns exact native admission'
    $again=& $relay send -StateHome $state -To worker -From planner -MessageId rust-note -CorrelationId fixture-root -Text 'Notice ü.'|ConvertFrom-Json
    Check ($again.repeated -and $again.nativeReference -ceq $one.nativeReference -and (Posts $worker) -eq 1) 'same ID crosses Rust to PowerShell with one receipt and no second POST'
    $two=& $relay send -StateHome $state -To worker -From planner -MessageId relay-note -Delivery context -Text 'Quiet notice.'|ConvertFrom-Json
    $again=Native @('send','--state',$state,'--to','worker','--from','planner','--id','relay-note','--quiet','--text','Quiet notice.')
    Check ($two.transport -ceq 'rust-opencode' -and $again.repeated -and $two.nativeReference -ceq $again.nativeReference -and (Posts $worker) -eq 2) 'PowerShell plain caller and Rust caller share the same destination operation and reservation in reverse order'
    $incoming=@(& $relay receive -StateHome $receiver -To worker|ConvertFrom-Json|ForEach-Object {$_}|Where-Object messageId -ceq rust-note)
    $answer=Native @('reply','--state',$receiver,'--from','worker','--receipt',$incoming[0].receipt,'--id','returned','--text','Noted.')
    $seen=@(& $relay receive -StateHome $state -To planner|ConvertFrom-Json|ForEach-Object {$_}|Where-Object messageId -ceq returned)
    Check ($seen.Count -eq 1 -and $seen[0].inReplyTo -ceq 'rust-note' -and $seen[0].correlationId -ceq 'fixture-root' -and $seen[0].nativeReference -ceq $answer.nativeReference -and $answer.target.session -ceq $sender) 'independent receiver state returns using saved exact address, parent and root; origin matches native ID'
    $null=& $coord init -Root $tmp -CoordinatorSession $sender -CoordinatorDirectory $tmp -Server $base -ServerUsername mock-user -PasswordEnv COORD_TEST_PASSWORD
    $null=& $coord adopt -Root $tmp -Lane worker -Directory $tmp -Role reviewer -Session $worker
    $managed=& $coord send -Root $tmp -Lane worker -Text 'Review note.'|ConvertFrom-Json
    $actual=@(Invoke-RestMethod "$base/test/inputs" -NoProxy | ForEach-Object { $_ })
    if($managed.state -ne 'accepted'){throw "Managed send: $($managed.state): $($managed.detail)"}
    Check ($managed.transport -ceq 'rust-opencode' -and $managed.state -ceq 'accepted' -and $managed.nativeReference -and $actual[-1].session -ceq $worker -and $actual[-1].body.text.StartsWith($managed.marker) -and $actual[-1].body.text.Contains('Review note.')) 'real managed coord send resolves lane name and uses the same Rust operation after existing role checks'
    Check ($actual[1].body.resume -eq $false -and $actual[1].body.delivery -ceq 'queue' -and $actual[-1].body.resume -eq $true -and -not $actual[-1].body.PSObject.Properties['model']) 'native payloads preserve active/quiet semantics and session-selected model'
    $q=@('send','--state',$state,'--to','worker','--id','uncertain','--text','simulate-unobserved')
    $before=Posts $worker;$unknown=Native $q 1;$repeat=Native $q 1
    Check ($unknown.state -ceq 'unknown' -and $repeat.repeated -and (Posts $worker) -eq $before+1) 'uncertain outcome has one attempt across repeat; no adapter fallback'
    $rec=Native @('send','--state',$state,'--to','worker','--id','recorded','--quiet','--text','simulate-admitted-error')
    Check ($rec.state -ceq 'accepted-reconciled' -and $rec.observedIn -ceq 'native-inbox' -and $rec.nativeReference) 'observed quiet native input reconciles without resubmission'
    $before=Posts $worker;$null=Native ($question[0..($question.Count-2)]+@('different body')) 1
    Check ((Posts $worker) -eq $before) 'conflicting stable ID cannot overwrite or resubmit'
    $bad=$route.Clone();$bad.Directory=Join-Path $tmp 'different'
    $null=& $relay announce -StateHome $state -Label wrong -Session $worker @bad
    $badResult=Native @('send','--state',$state,'--to','wrong','--id','bad','--text','Wrong directory.') 1
    Check ($badResult.state -ceq 'refused' -and (Posts $worker) -eq $before) 'mismatched exact native directory never receives a POST'
    $null=& $relay announce -StateHome $state -Label worker -Session $worker @bad
    $null=Native @('send','--state',$state,'--to','worker','--text','Ambiguous.') 1
    Check ((Posts $worker) -eq $before) 'ambiguous registration refused before submission'
    $null=& $relay announce -StateHome $state -Label chatgpt -AddressJson '{"tool":"dot","session":"dot-main","route":{}}'
    foreach($as in @('planner',$resolved.address.session)){
        # Use the unique registration ID for the second caller after name reuse.
        if($as -ceq $worker){$as=(@(& $relay list -StateHome $state|ConvertFrom-Json|ForEach-Object {$_}|Where-Object {$_.address.session -ceq $worker -and $_.address.route.directory -ceq $tmp}))[0].id}
        $dot=Native @('send','--state',$state,'--to','chatgpt','--from',$as,'--id','dot-intent','--text','Fixture only.') 1
        Check ($dot.state -ceq 'native-context-required' -and -not $dot.submitted -and $dot.nativeTool -ceq 'shared-message_send_message_to_dot' -and $dot.recipient -ceq 'dot-main') 'ChatGPT alias selects the same real source-bound connector regardless of caller label, without standalone submission'
    }
    $env:OC_TOOLKIT_RUST_CORE=$null
    $r=& $relay send -StateHome $state -AddressJson ($resolved.address|ConvertTo-Json -Depth 20 -Compress) -From planner -MessageId rust-note -CorrelationId fixture-root -Text 'Notice ü.'|ConvertFrom-Json
    Check ($r.repeated -and (Posts $worker) -eq $before) 'rollback to legacy transport reads existing Rust reservation without replay'
    "Shared Rust route: $passed passed (isolated native-shaped fixture)"
} finally {
    if($server){try{$null=Invoke-RestMethod "$base/shutdown" -NoProxy -TimeoutSec 2}catch{};if(-not $server.WaitForExit(3000)){$server.Kill($true)};$server.Dispose()}
    ($env:OC_TOOLKIT_RUST_CORE,$env:OC_TOOLKIT_LEGACY_RELAY,$env:COORD_TEST_PASSWORD)=$envBefore
    if(Test-Path -LiteralPath $tmp){Remove-Item -LiteralPath $tmp -Recurse -Force}
}
