[CmdletBinding()]
param()
Set-StrictMode -Version Latest
$ErrorActionPreference='Stop'
$root=Split-Path -Parent $PSScriptRoot
$temp=Join-Path ([IO.Path]::GetTempPath()) ('toolkit-mcp-protocol-'+[guid]::NewGuid().ToString('N'))
$children=@(); $passed=0; $http=$null; $native=$null
$sessionId='ses_protocolfixture'
$directory='C:\mock\protocol'
$password='fixture-'+[guid]::NewGuid().ToString('N')
$httpToken='fixture-'+[guid]::NewGuid().ToString('N')
function Check([bool]$Condition,[string]$Name) { if(-not $Condition){throw "FAIL: $Name"}; $script:passed++; "PASS $Name" }
function Port {
    $listener=[Net.Sockets.TcpListener]::new([Net.IPAddress]::Loopback,0); $listener.Start()
    try { ([Net.IPEndPoint]$listener.LocalEndpoint).Port } finally { $listener.Stop() }
}
function Start-Fixture([string]$File,[string[]]$Arguments=@()) {
    $start=[Diagnostics.ProcessStartInfo]::new((Get-Command pwsh).Source)
    $start.UseShellExecute=$false; $start.CreateNoWindow=$true
    $start.RedirectStandardInput=$true; $start.RedirectStandardOutput=$true; $start.RedirectStandardError=$true
    foreach($arg in @('-NoProfile','-NonInteractive','-File',$File)+$Arguments) { $start.ArgumentList.Add($arg) }
    $start.Environment['MCP_MOCK_PASSWORD']=$password
    $start.Environment['PROTO_FIXTURE_PASSWORD']=$password
    $start.Environment['DOTBRIDGE_LOCAL_TOKEN']=$httpToken
    $process=[Diagnostics.Process]::Start($start)
    $script:children+=@{process=$process;error=$process.StandardError.ReadToEndAsync()}
    $process
}
function Ready([string]$Url) {
    for($i=0;$i -lt 50;$i++) {
        try { $null=Invoke-WebRequest "$Url/health" -NoProxy -TimeoutSec 1; return } catch { Start-Sleep -Milliseconds 100 }
    }
    throw 'Protocol fixture listener did not start.'
}
function Rpc($Process,$Id,[string]$Method,$Parameters=@{},[string]$WireVersion='2.0') {
    $message=@{jsonrpc=$WireVersion;method=$Method;params=$Parameters}
    if($null -ne $Id) { $message.id=$Id }
    $Process.StandardInput.WriteLine(($message|ConvertTo-Json -Depth 30 -Compress)); $Process.StandardInput.Flush()
    if($null -eq $Id) { return }
    $read=$Process.StandardOutput.ReadLineAsync()
    if(-not $read.Wait(10000)) { throw 'Protocol fixture stdio response timed out.' }
    if(-not $read.Result) { throw 'Protocol fixture stdio ended without a response.' }
    $read.Result|ConvertFrom-Json -AsHashtable -Depth 50
}
function Init([string]$Version='2025-11-25') { @{protocolVersion=$Version;capabilities=@{};clientInfo=@{name='neutral-protocol-fixture';version='1'}} }
function Http($Message,[string]$Session='',[string]$Version='2025-11-25',[string]$Method='POST',[string]$Accept='application/json, text/event-stream',[string]$Origin='') {
    $headers=@{Authorization="Bearer $httpToken";Accept=$Accept}
    if($Session) { $headers['MCP-Session-Id']=$Session }
    if($Version) { $headers['MCP-Protocol-Version']=$Version }
    if($Origin) { $headers.Origin=$Origin }
    $params=@{Uri="$http/mcp";Method=$Method;Headers=$headers;NoProxy=$true;TimeoutSec=5;SkipHttpErrorCheck=$true;MaximumRedirection=0}
    if($null -ne $Message) { $params.ContentType='application/json'; $params.Body=($Message|ConvertTo-Json -Depth 30 -Compress) }
    $response=Invoke-WebRequest @params
    $data=if($response.Content){$response.Content|ConvertFrom-Json -AsHashtable -Depth 50}else{$null}
    @{status=[int]$response.StatusCode;headers=$response.Headers;data=$data}
}
function Message([int]$Id,[string]$Method,$Parameters=@{}) { @{jsonrpc='2.0';id=$Id;method=$Method;params=$Parameters} }
try {
    $null=[IO.Directory]::CreateDirectory($temp)
    $nativePort=Port; $native="http://127.0.0.1:$nativePort"
    $null=Start-Fixture (Join-Path $PSScriptRoot 'mock-opencode.ps1') @('-Port',"$nativePort",'-Directory',$directory,'-SessionId',$sessionId,'-DecoySessionId','ses_protocoldecoy')
    Ready $native
    $config=@{
        schemaVersion=1;opencode=@{url=$native;username='opencode';passwordEnv='PROTO_FIXTURE_PASSWORD';requestTimeoutSeconds=2}
        allowlist=@(@{sessionId=$sessionId;directory=$directory;label='fixture';role='coordinator'})
        events=@{enabled=$false;stateDirectory='.state';pollLimit=10;summaryMaxChars=120;retentionDays=7;callbackMode='disabled';allowLoopbackCallbacks=$false;defaultTtlSeconds=3600;maxTtlSeconds=86400;maxAttempts=3;deliveryTimeoutSeconds=2;verificationCacheSeconds=0}
        policy=@{maxHops=2;maxTextChars=2000;maxReadMessages=20;maxReadChars=500}
    }
    $configFile=Join-Path $temp 'config.json'
    [IO.File]::WriteAllText($configFile,($config|ConvertTo-Json -Depth 20))
    $server=Join-Path $root 'mcp/server.ps1'
    $standard=Start-Fixture $server @('-Config',$configFile)
    $legacy=Start-Fixture $server @('-Config',$configFile)
    $init=Rpc $standard 1 initialize (Init)
    Check ($init.result.protocolVersion -ceq '2025-11-25' -and -not $init.result.capabilities.ContainsKey('events')) 'the explicitly requested standard dialect advertises tools, not the custom events dialect'
    $old=Rpc $legacy 1 initialize (Init '2026-07-28')
    Check ($old.result.protocolVersion -ceq '2026-07-28' -and $old.result.capabilities.ContainsKey('events')) 'existing native/default ChatGPT event-dialect initialization is preserved'
    $early=Rpc $standard 2 'tools/list'
    Check ($early.error.code -eq -32002) 'standard lifecycle stays pending until its own initialized notification'
    $oldTools=Rpc $legacy 2 'tools/list'
    Check (@($oldTools.result.tools).Count -eq 4) 'interleaved legacy stdio client retains its existing permissive lifecycle'
    $null=Rpc $standard $null 'notifications/initialized'
    $tools=Rpc $standard 3 'tools/list'
    $names=@($tools.result.tools|ForEach-Object name)
    Check ($names.Count -eq 4 -and $names -contains 'session_send' -and $names -notcontains 'message_reply') 'standard tooling reuses exact management pins without borrowing dot-only native message authority'
    $sendDefinition=@($tools.result.tools|Where-Object name -eq 'session_send')[0]
    Check ($sendDefinition.annotations.destructiveHint -and -not $sendDefinition.annotations.readOnlyHint -and $sendDefinition.inputSchema.properties.sessionId.enum[0] -ceq $sessionId) 'write annotations and schemas expose only the configured session rather than global native discovery'
    $list=Rpc $standard 4 'tools/call' @{name='sessions_list';arguments=@{}}
    Check ($list.result.structuredContent.sessions.Count -eq 1 -and $list.result.structuredContent.sessions[0].sessionId -ceq $sessionId) 'neutral standard client can invoke the existing pinned session listing'
    $denied=Rpc $standard 5 'tools/call' @{name='session_send';arguments=@{sessionId='ses_protocoldecoy';text='No';idempotencyKey='protocol-denied'}}
    Check $denied.result.isError 'standard negotiation does not enlarge the management allowlist'
    $sent=Rpc $standard 6 'tools/call' @{name='session_send';arguments=@{sessionId=$sessionId;text='Neutral fixture request';idempotencyKey='protocol-one';quiet=$true;correlationId='protocol-root'}}
    Check ($sent.result.structuredContent.state -eq 'accepted') 'standard tool invocation reuses quiet native admission and stable existing receipt semantics'
    $again=Rpc $standard 7 'tools/call' @{name='session_send';arguments=@{sessionId=$sessionId;text='Neutral fixture request';idempotencyKey='protocol-one';quiet=$true;correlationId='protocol-root'}}
    Check $again.result.structuredContent.deduplicated 'standard retries reuse the durable native dispatch marker'
    $read=Rpc $standard 8 'tools/call' @{name='session_read';arguments=@{sessionId=$sessionId;limit=10}}
    Check (-not $read.result.isError) 'standard tools can read the same explicit native pin without private consumer-chat access'
    $reconciled=Rpc $standard 80 'tools/call' @{name='session_reconcile';arguments=@{sessionId=$sessionId;idempotencyKey='protocol-one'}}
    Check ($reconciled.result.structuredContent.state -in @('accepted','accepted-reconciled')) 'standard reconciliation reads the original dispatch rather than generating a replacement message'
    $events=Rpc $standard 9 'events/list'
    Check ($events.error.code -eq -32601) 'unnegotiated custom event methods are not exposed through the standard tool-only dialect'
    $oldDiscovery=Rpc $legacy 3 'server/discover'
    Check ($oldDiscovery.result.capabilities.ContainsKey('events') -and $oldDiscovery.result.supportedVersions.Count -eq 2) 'standard client use does not change another connection custom-event behavior'
    $double=Rpc $standard 10 initialize (Init '2026-07-28')
    Check ($double.error.code -eq -32600) 'a standard connection cannot switch dialect by reinitializing in place'
    $badVersion=Rpc $standard 11 'tools/list' @{} '1.0'
    $badCase=Rpc $standard 12 'TOOLS/LIST'
    Check ($badVersion.error.code -eq -32600 -and $badCase.error.code -eq -32601) 'standard JSON-RPC version and method spelling are validated without changing legacy behavior'
    $null=Rpc $standard $null 'notifications/unknown'
    $ping=Rpc $standard 13 ping
    Check ($ping.id -eq 13 -and $ping.ContainsKey('result')) 'unknown standard notifications do not inject stray error responses onto stdio'
    $enabledConfig=$config.Clone()
    $enabledConfig.messaging=@{enabled=$true;recipient='fixture-recipient'}
    $enabledFile=Join-Path $temp 'recipient-enabled.json'
    [IO.File]::WriteAllText($enabledFile,($enabledConfig|ConvertTo-Json -Depth 20))
    $scopedStandard=Start-Fixture $server @('-Config',$enabledFile)
    $scopedLegacy=Start-Fixture $server @('-Config',$enabledFile)
    $null=Rpc $scopedStandard 1 initialize (Init)
    $null=Rpc $scopedStandard $null 'notifications/initialized'
    $null=Rpc $scopedLegacy 1 initialize (Init '2026-07-28')
    $standardNames=@((Rpc $scopedStandard 2 'tools/list').result.tools|ForEach-Object name)
    $legacyNames=@((Rpc $scopedLegacy 2 'tools/list').result.tools|ForEach-Object name)
    Check ($standardNames.Count -eq 4 -and $standardNames -notcontains 'message_reply' -and $legacyNames -contains 'message_reply') 'an enabled legacy recipient profile cannot leak native reply tools into the standard dialect'
    $recipientDenied=Rpc $scopedStandard 3 'tools/call' @{name='message_reply';arguments=@{}}
    Check ($recipientDenied.error.code -eq -32602 -and $recipientDenied.error.data.code -eq 'unknown_tool') 'hidden native recipient tools are also refused at dispatch, not merely omitted from discovery'
    $unknown=Start-Fixture $server @('-Config',$configFile)
    $fallback=Rpc $unknown 1 initialize (Init '1900-01-01')
    Check ($fallback.result.protocolVersion -ceq '2026-07-28') 'unsupported initialization versions receive an actually supported fallback, never a fabricated compatibility claim'
    $invalidClient=Start-Fixture $server @('-Config',$configFile)
    $badInit=Rpc $invalidClient 1 initialize @{protocolVersion='2025-11-25';capabilities=@{}}
    $fixedInit=Rpc $invalidClient 2 initialize (Init)
    Check ($badInit.error.code -eq -32602 -and $fixedInit.result.protocolVersion -ceq '2025-11-25') 'invalid standard client metadata neither negotiates a connection nor prevents a subsequent valid initialize'
    $httpPort=Port; $http="http://127.0.0.1:$httpPort"
    $null=Start-Fixture $server @('-Config',$configFile,'-Transport','http','-Port',"$httpPort")
    Ready $http
    $invalidInit=Http @{jsonrpc='1.0';id=1;method='initialize';params=(Init)}
    Check ($invalidInit.data.error.code -eq -32600 -and -not $invalidInit.headers.ContainsKey('MCP-Session-Id')) 'failed HTTP initialization does not mint a legacy-capable protocol session'
    $a=Http (Message 1 initialize (Init))
    $b=Http (Message 1 initialize (Init))
    $aId=[string]$a.headers['MCP-Session-Id']; $bId=[string]$b.headers['MCP-Session-Id']
    Check ($a.status -eq 200 -and $aId -and $bId -and $aId -cne $bId -and [string]$a.headers['MCP-Protocol-Version'] -ceq '2025-11-25') 'HTTP initialize creates distinct bounded-lifetime protocol sessions with the selected version header'
    $early=Http (Message 2 'tools/list') $aId
    Check ($early.data.error.code -eq -32002) 'HTTP standard session initialization is tracked separately from transport authentication'
    $readyA=Http @{jsonrpc='2.0';method='notifications/initialized'} $aId
    $readyTools=Http (Message 3 'tools/list') $aId
    $stillEarly=Http (Message 2 'tools/list') $bId
    Check ($readyA.status -eq 202 -and $readyTools.data.result.tools.Count -eq 4 -and $stillEarly.data.error.code -eq -32002) 'interleaved HTTP clients never share initialized state'
    $null=Http @{jsonrpc='2.0';method='notifications/initialized'} $bId
    $httpListed=Http (Message 30 'tools/call' @{name='sessions_list';arguments=@{}}) $bId
    Check ($httpListed.data.result.structuredContent.sessions.Count -eq 1 -and $httpListed.data.result.structuredContent.sessions[0].sessionId -ceq $sessionId) 'initialized Streamable HTTP client invokes the same exact-pin management adapter'
    $custom=Http (Message 4 'events/list') $aId
    Check ($custom.data.error.code -eq -32601) 'HTTP standard sessions do not acquire custom subscriptions implicitly'
    $mismatch=Http (Message 5 'tools/list') $aId '2026-07-28'
    $unsupported=Http (Message 5 'tools/list') $aId '1900-01-01'
    Check ($mismatch.status -eq 400 -and $unsupported.status -eq 400) 'invalid and cross-session protocol headers are rejected before tool dispatch'
    $missing=Http (Message 5 'tools/list')
    $invalid=Http (Message 5 'tools/list') 'mcp_missing'
    Check ($missing.status -eq 400 -and $invalid.status -eq 404) 'subsequent standard HTTP calls require an existing exact protocol session'
    $caseMismatch=Http (Message 51 'tools/list') $aId.ToUpperInvariant()
    Check ($caseMismatch.status -eq 404) 'HTTP protocol session IDs are case-sensitive opaque addresses'
    $infer=Http (Message 5 'tools/list') $aId ''
    Check ($infer.status -eq 200 -and [string]$infer.headers['MCP-Protocol-Version'] -ceq '2025-11-25') 'a known HTTP session can supply the negotiated version when the optional header is absent'
    $origin=Http (Message 5 'tools/list') $aId '2025-11-25' 'POST' 'application/json, text/event-stream' 'https://untrusted.invalid'
    $accept=Http (Message 5 'tools/list') $aId '2025-11-25' 'POST' 'application/json'
    Check ($origin.status -eq 403 -and $accept.status -eq 400) 'the loopback standard transport rejects browser origins and invalid Streamable HTTP Accept headers'
    $initMismatch=Http (Message 7 initialize (Init)) '' '2026-07-28'
    $batch=Http @((Message 7 'tools/list'),(Message 8 'tools/list')) $bId
    Check ($initMismatch.status -eq 400 -and $batch.status -eq 400) 'conflicting initialize headers and nonstandard request batches do not bypass standard lifecycle handling'
    $stopped=Http $null $aId '2025-11-25' 'DELETE'
    $gone=Http (Message 6 'tools/list') $aId
    $alive=Http (Message 6 'tools/list') $bId
    Check ($stopped.status -eq 204 -and $gone.status -eq 404 -and $alive.status -eq 200) 'deleting one HTTP protocol session does not retire another client or a native session'
    $legacyHttp=Http (Message 1 initialize (Init '2026-07-28')) '' ''
    Check ($legacyHttp.status -eq 200 -and $legacyHttp.data.result.capabilities.ContainsKey('events')) 'existing stateless legacy loopback HTTP initialization remains available'
    "MCP protocol fixtures: $passed passed (neutral synthetic clients; no Muse/Gemini account, public ingress or native private-chat delivery)"
} catch {
    foreach($child in $children) {
        if($child.error.IsCompleted) {
            $detail=([string]$child.error.Result).Replace($password,'<fixture-redacted>').Replace($httpToken,'<fixture-redacted>')
            if($detail) { Write-Host $detail.Substring([Math]::Max(0,$detail.Length-1800)) }
        }
    }
    throw
} finally {
    foreach($child in $children) {
        try { $child.process.StandardInput.Close(); if(-not $child.process.WaitForExit(1000)){$child.process.Kill($true);$child.process.WaitForExit(3000)|Out-Null} } catch {}
        $child.process.Dispose()
    }
    if(Test-Path -LiteralPath $temp) { Remove-Item -LiteralPath $temp -Recurse -Force }
}
