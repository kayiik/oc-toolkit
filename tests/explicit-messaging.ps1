$ErrorActionPreference='Stop'
$root=Split-Path -Parent $PSScriptRoot
Import-Module (Join-Path $root 'mcp\Dotbridge.psm1') -Force -DisableNameChecking
$temp=Join-Path $env:TEMP ('explicit-backend-test-'+[guid]::NewGuid().ToString('N'))
$null=New-Item -ItemType Directory -Path $temp
$mock=$null
$script:passed=0
function Check([bool]$condition,[string]$name) {
    if(-not $condition){throw "FAIL $name"}
    $script:passed++
    "PASS $name"
}
function Call($config,$caller,$name,$arguments) {
    return Invoke-DotbridgeExplicitTool -Config $config -Role source -Name $name -Arguments $arguments -OriginSessionId $caller.sessionId -OriginDirectory $caller.directory
}
function Start-Source($configPath,$caller,[string]$passwordOverride='',[bool]$omitPassword=$false) {
    $psi=[Diagnostics.ProcessStartInfo]::new((Get-Command pwsh).Source)
    $psi.UseShellExecute=$false;$psi.CreateNoWindow=$true
    $psi.RedirectStandardInput=$true;$psi.RedirectStandardOutput=$true;$psi.RedirectStandardError=$true
    foreach($value in @('-NoProfile','-File',(Join-Path $root 'mcp\session-mcp-native.ps1'),'-Config',$configPath)){$psi.ArgumentList.Add($value)}
    if($null -ne $caller){$psi.Environment['COORD_MESSAGING_CALLER_SESSION_ID']=$caller.sessionId;$psi.Environment['COORD_MESSAGING_CALLER_DIRECTORY']=$caller.directory}
    if($passwordOverride){$psi.Environment['EXPLICIT_MOCK_PASSWORD']=$passwordOverride}
    if($omitPassword){$null=$psi.Environment.Remove('EXPLICIT_MOCK_PASSWORD')}
    return [Diagnostics.Process]::Start($psi)
}
function Mcp($process,$id,$name,$arguments) {
    $request=@{jsonrpc='2.0';id=$id;method='tools/call';params=@{name=$name;arguments=$arguments}}
    $process.StandardInput.WriteLine(($request|ConvertTo-Json -Depth 20 -Compress))
    $process.StandardInput.Flush()
    return ($process.StandardOutput.ReadLine()|ConvertFrom-Json -AsHashtable)
}
try {
    $listener=[Net.Sockets.TcpListener]::new([Net.IPAddress]::Loopback,0)
    $listener.Start();$port=([Net.IPEndPoint]$listener.LocalEndpoint).Port;$listener.Stop()
    $password='mock-'+[guid]::NewGuid().ToString('N')
    $env:EXPLICIT_MOCK_PASSWORD=$password
    $configPath=Join-Path $temp 'config.json'
    $logPath=Join-Path $temp 'routes.jsonl'
    $authLogPath=Join-Path $temp 'auth.jsonl'
    $a=@{sessionId='ses_callerA0001';directory='C:\mock\callerA'}
    $b=@{sessionId='ses_callerB0002';directory='C:\mock\callerB'}
    $c=@{sessionId='ses_sourceC0003';directory='C:\mock\sourceC'}
    $config=@{
        schemaVersion=1;opencode=@{url="http://127.0.0.1:$port";username='opencode';passwordEnv='EXPLICIT_MOCK_PASSWORD';requestTimeoutSeconds=2}
        allowlist=@(@{sessionId=$a.sessionId;directory=$a.directory;label='A';role='source'},@{sessionId=$b.sessionId;directory=$b.directory;label='B';role='source'})
        events=@{enabled=$true;collectionMode='explicit';stateDirectory='.state';pollLimit=10;summaryMaxChars=120;retentionDays=7;callbackMode='disabled';allowLoopbackCallbacks=$false;defaultTtlSeconds=3600;maxTtlSeconds=86400;maxAttempts=3;deliveryTimeoutSeconds=2;verificationCacheSeconds=0}
        messaging=@{enabled=$true;recipient='dot-main';sources=@($c)};policy=@{maxHops=2;maxTextChars=2000;maxReadMessages=20;maxReadChars=500}
    }
    [IO.File]::WriteAllText($configPath,($config|ConvertTo-Json -Depth 20))
    $bridge=Read-DotbridgeConfig $configPath
    $sourceRoute=Get-DotbridgeSourceRoute $bridge $c.sessionId
    $managementDenied=$false
    try {$null=Get-DotbridgeAllowedRoute $bridge $c.sessionId}catch {$managementDenied=(Get-DotbridgeExceptionCode $_.Exception) -eq 'session_not_allowed'}
    Check ($sourceRoute.directory -eq $c.directory -and $managementDenied) 'source-only route has no management permissions'
    $eventIds=@((Get-DotbridgeExplicitEventDefinition $bridge).inputSchema.properties.sessionId.enum)
    Check ($eventIds -ccontains $c.sessionId) 'source-only identity is eligible for explicit message subscriptions'
    $argsA=@{recipient='dot-main';text='from A';idempotencyKey='shared-key-0001'}
    $argsB=@{recipient='dot-main';text='from B';idempotencyKey='shared-key-0001'}
    $sentA=Call $bridge $a 'send_message_to_dot' $argsA
    $sentB=Call $bridge $b 'send_message_to_dot' $argsB
    $sentC=Call $bridge $c 'send_message_to_dot' @{recipient='dot-main';text='from source-only C';idempotencyKey='source-only-0001'}
    Check ($sentC.structuredContent.accepted -and -not $sentC.structuredContent.queued -and -not $sentC.structuredContent.delivered) 'source-only submission accepted without invented queue delivery'
    $subscription=@{id='sub_source_only';active=$true;name='message.to_dot';arguments=@{sessionId=$c.sessionId;recipient='dot-main'};refreshBefore=[DateTimeOffset]::UtcNow.AddHours(1).ToString('o')}
    $store=Read-DotbridgeSubscriptions $bridge
    $store['subscriptions']=@($subscription)
    Save-DotbridgeSubscriptions $bridge $store
    $oldQueued=Get-DotbridgeStatePath $bridge ('outbox/'+$sentC.structuredContent.eventId+'__sub_source_only.json')
    Check (-not (Test-Path -LiteralPath $oldQueued)) 'subscription does not backfill old source-only submission'
    $queuedSource=Call $bridge $c 'send_message_to_dot' @{recipient='dot-main';text='subscribed source C';idempotencyKey='source-queued-0001'}
    $newQueued=Get-DotbridgeStatePath $bridge ('outbox/'+$queuedSource.structuredContent.eventId+'__sub_source_only.json')
    Check ($queuedSource.structuredContent.queued -and (Test-Path -LiteralPath $newQueued) -and -not $queuedSource.structuredContent.delivered) 'new source-only submission enqueues active exact-origin subscription'
    $retryQueued=Call $bridge $c 'send_message_to_dot' @{recipient='dot-main';text='subscribed source C';idempotencyKey='source-queued-0001'}
    Check ($retryQueued.structuredContent.deduplicated -and @(Get-ChildItem -LiteralPath (Get-DotbridgeStatePath $bridge 'outbox') -Filter ($queuedSource.structuredContent.eventId+'__*.json')).Count -eq 1) 'source-only idempotent retry cannot duplicate queue record'
    Check (-not $sentA.isError -and -not $sentB.isError -and $sentA.structuredContent.messageId -cne $sentB.structuredContent.messageId) 'two callers share store without key collision'
    Check ($sentA.structuredContent.accepted -and -not $sentA.structuredContent.delivered -and -not $sentA.structuredContent.handled -and -not $sentA.structuredContent.replyAvailable) 'acceptance is distinct from callback and reply'
    $idA=$sentA.structuredContent.messageId;$idB=$sentB.structuredContent.messageId
    $dup=Call $bridge $a 'send_message_to_dot' $argsA
    Check ($dup.structuredContent.deduplicated -and $dup.structuredContent.correlationId -ceq $sentA.structuredContent.correlationId) 'stable idempotency and correlation'
    $conflict=Call $bridge $a 'send_message_to_dot' @{recipient='dot-main';text='changed';idempotencyKey='shared-key-0001'}
    Check ($conflict.isError -and $conflict.structuredContent.data.code -eq 'idempotency_conflict') 'content conflict rejected'
    $cross=Call $bridge $b 'read_reply' @{messageId=$idA;waitMs=0}
    Check ($cross.isError -and $cross.structuredContent.data.code -eq 'message_not_allowed') 'cross-origin reply read forbidden'
    $wrong=Call $bridge @{sessionId=$a.sessionId;directory=$b.directory} 'get_message_status' @{messageId=$idA}
    Check ($wrong.isError -and $wrong.structuredContent.data.code -eq 'directory_mismatch') 'caller directory bound before read'
    $missing=Invoke-DotbridgeExplicitTool -Config $bridge -Role source -Name 'get_message_status' -Arguments @{messageId=$idA}
    Check ($missing.isError -and $missing.structuredContent.data.code -eq 'caller_identity_missing') 'missing identity fails closed'
    $forged=Call $bridge $a 'send_message_to_dot' @{recipient='dot-main';text='forged';idempotencyKey='forged-key-0001';sessionId=$b.sessionId}
    Check ($forged.isError) 'tool arguments cannot override native caller'
    $pending=Call $bridge $a 'read_reply' @{messageId=$idA;waitMs=0}
    Check ($pending.structuredContent.pending -and -not $pending.structuredContent.replyAvailable) 'pending read does not manufacture a reply'
    $receiptPath=Get-DotbridgeStatePath $bridge ('outbox/'+$sentA.structuredContent.eventId+'__sub_test.json')
    Write-DotbridgeJson $receiptPath @{eventId=$sentA.structuredContent.eventId;state='delivered'}
    $received=Call $bridge $a 'get_message_status' @{messageId=$idA}
    Check ($received.structuredContent.delivered -and -not $received.structuredContent.handled -and -not $received.structuredContent.replyAvailable) 'callback receipt does not imply handling or reply'
    $queuedPath=Get-DotbridgeStatePath $bridge ('outbox/'+$sentC.structuredContent.eventId+'__sub_test.json')
    Write-DotbridgeJson $queuedPath @{eventId=$sentC.structuredContent.eventId;state='pending'}
    $queuedC=Call $bridge $c 'get_message_status' @{messageId=$sentC.structuredContent.messageId}
    Check ($queuedC.structuredContent.queued -and -not $queuedC.structuredContent.delivered) 'queued and delivered are distinct observable states'
    $psi=[Diagnostics.ProcessStartInfo]::new((Get-Command pwsh).Source)
    $psi.UseShellExecute=$false;$psi.CreateNoWindow=$true;$psi.RedirectStandardOutput=$true;$psi.RedirectStandardError=$true
    foreach($value in @('-NoProfile','-File',(Join-Path $PSScriptRoot 'explicit-mock.ps1'),'-Port',[string]$port,'-Password',$password,'-LogPath',$logPath,'-AuthLogPath',$authLogPath)){$psi.ArgumentList.Add($value)}
    $mock=[Diagnostics.Process]::Start($psi)
    $healthy=$false
    for($i=0;$i -lt 50;$i++){try {$healthy=(Invoke-WebRequest "http://127.0.0.1:$port/health" -NoProxy -TimeoutSec 1).StatusCode -eq 200;if($healthy){break}}catch{};Start-Sleep -Milliseconds 100}
    Check $healthy 'isolated mock listening'
    $replyA=Reply-DotbridgeExplicitMessage $bridge $idA 'reply A' 'reply-key-0001'
    $replyB=Reply-DotbridgeExplicitMessage $bridge $idB 'reply B' 'reply-key-0002'
    $routes=@([IO.File]::ReadAllLines($logPath)|ForEach-Object {$_|ConvertFrom-Json -AsHashtable})
    Check ($routes.Count -eq 2 -and $routes[0].sessionId -eq $a.sessionId -and $routes[0].directory -eq $a.directory -and $routes[1].sessionId -eq $b.sessionId -and $routes[1].directory -eq $b.directory) 'both replies dispatch to exact origin directory'
    Check ($replyA.replyAvailable -and $replyB.replyAvailable -and $replyA.reply.dispatchState -eq 'accepted' -and $replyB.reply.dispatchState -eq 'accepted') 'reply handling and dispatch status recorded'
    $replyC=Reply-DotbridgeExplicitMessage $bridge $sentC.structuredContent.messageId 'reply C' 'reply-key-0003'
    $routes=@([IO.File]::ReadAllLines($logPath)|ForEach-Object {$_|ConvertFrom-Json -AsHashtable})
    Check ($replyC.replyAccepted -and $routes.Count -eq 3 -and $routes[2].sessionId -eq $c.sessionId -and $routes[2].directory -eq $c.directory -and
        $routes[2].body.resume -eq $false -and $routes[2].body.delivery -eq 'queue' -and -not $routes[2].body.ContainsKey('noReply')) 'source-only reply pins exact origin and uses native resume:false'
    $rejectSource=Call $bridge $a 'send_message_to_dot' @{recipient='dot-main';text='reject source';idempotencyKey='reject-source-0001'}
    $rejectReply=Reply-DotbridgeExplicitMessage $bridge $rejectSource.structuredContent.messageId 'REJECT_RESPONSE' 'reject-reply-0001'
    Check ($rejectReply.state -eq 'reply_rejected' -and $rejectReply.replyRecorded -and -not $rejectReply.replyAccepted -and $rejectReply.replyDispatchState -eq 'rejected') 'rejected reply is recorded without being reported as replied'
    $unknownSource=Call $bridge $a 'send_message_to_dot' @{recipient='dot-main';text='unknown source';idempotencyKey='unknown-source-0001'}
    $unknownReply=Reply-DotbridgeExplicitMessage $bridge $unknownSource.structuredContent.messageId 'UNKNOWN_RESPONSE' 'unknown-reply-0001'
    Check ($unknownReply.state -eq 'reply_unknown' -and $unknownReply.replyAvailable -and -not $unknownReply.replyAccepted -and $unknownReply.replyDispatchState -eq 'unknown') 'unknown reply remains visible without false delivery claim'
    Check ($unknownReply.reconcileBeforeRetry -and -not $unknownReply.retryAllowed) 'unknown reply requires reconciliation instead of repost'
    $routeCountBeforeRetry=[IO.File]::ReadAllLines($logPath).Count
    $null=Reply-DotbridgeExplicitMessage $bridge $idA 'reply A' 'reply-key-0001'
    Check ([IO.File]::ReadAllLines($logPath).Count -eq $routeCountBeforeRetry) 'reply retry never posts twice'
    $different=$false
    try {$null=Reply-DotbridgeExplicitMessage $bridge $idA 'changed' 'reply-key-0001'}catch {$different=(Get-DotbridgeExceptionCode $_.Exception) -eq 'reply_conflict'}
    Check $different 'reply content conflict rejected'
    [IO.File]::WriteAllText($authLogPath,'')
    $sourceA=Start-Source $configPath $a
    $sourceB=Start-Source $configPath $b
    $sourceC=Start-Source $configPath $c
    try {
        $readA=Mcp $sourceA 1 'read_reply' @{messageId=$idA}
        $readB=Mcp $sourceB 2 'read_reply' @{messageId=$idA}
        Check ($readA.result.structuredContent.reply.text -eq 'reply A' -and $readB.result.isError -and $readB.result.structuredContent.data.code -eq 'message_not_allowed') 'independent MCP callers cannot read each other replies'
        $readC=Mcp $sourceC 3 'read_reply' @{messageId=$sentC.structuredContent.messageId}
        Check ($readC.result.structuredContent.reply.text -eq 'reply C') 'native source-only caller reads its own reply'
        $authenticated=if(Test-Path -LiteralPath $authLogPath){@([IO.File]::ReadAllLines($authLogPath)|ForEach-Object {$_|ConvertFrom-Json -AsHashtable}|Where-Object {$_.authenticated})}else{@()}
        Check (@($authenticated|Where-Object {$_.sessionId -eq $a.sessionId}).Count -ge 1 -and @($authenticated|Where-Object {$_.sessionId -eq $b.sessionId}).Count -ge 1 -and @($authenticated|Where-Object {$_.sessionId -eq $c.sessionId}).Count -ge 1) 'native worker authenticates each pinned caller before serving MCP requests'
    } finally {foreach($process in @($sourceA,$sourceB,$sourceC)){$process.StandardInput.Close();if(-not $process.WaitForExit(3000)){$process.Kill($true)}}}
    $badAuth=Start-Source $configPath $a 'invalid-fixture-password'
    $null=$badAuth.WaitForExit(5000)
    Check ($badAuth.HasExited -and $badAuth.ExitCode -ne 0) 'native worker refuses wrong API credential at startup'
    $missingAuth=Start-Source $configPath $a '' $true
    $null=$missingAuth.WaitForExit(5000)
    Check ($missingAuth.HasExited -and $missingAuth.ExitCode -ne 0) 'native worker refuses missing configured password inherited from a stripped adapter environment'
    $record=Read-DotbridgeJson (Get-DotbridgeExplicitPath $bridge $idA)
    Check ($record.sessionId -eq $a.sessionId -and $record.directory -eq $a.directory -and $record.acceptedAt) 'durable record preserves origin and acceptance'
    $noCaller=Start-Source $configPath $null
    $null=$noCaller.WaitForExit(5000)
    Check ($noCaller.HasExited -and $noCaller.ExitCode -ne 0) 'source MCP refuses launch without adapter identity'
    $changed=$bridge.Clone()
    $changed.allowlist=@(@{sessionId=$a.sessionId;directory='C:\mock\changed';label='A';role='source'},$bridge.allowlist[1])
    $routeChanged=$false
    try {$null=Get-DotbridgeExplicitStatus $changed $idA}catch {$routeChanged=(Get-DotbridgeExceptionCode $_.Exception) -eq 'route_changed'}
    Check $routeChanged 'recorded origin cannot silently follow a changed allowlist route'
    # Reconcile the checkout's source contract without widening management.
    $dynamic=$bridge.Clone();$dynamic.messaging=$bridge.messaging.Clone();$dynamic.messaging.sourcePolicy='all-sessions'
    $future=@{sessionId='ses_futureD0004';directory='C:\mock\futureD'}
    $event=Get-DotbridgeExplicitEventDefinition $dynamic
    $eventSchema=$event.inputSchema|ConvertTo-Json -Depth 20 -Compress
    Check (@($event.inputSchema.required).Count -eq 1 -and $event.inputSchema.required[0] -eq 'recipient' -and
        $event.inputSchema.properties.sessionId.pattern -eq '^ses_[A-Za-z0-9]{8,128}$' -and
        ('{"recipient":"dot-main"}'|Test-Json -Schema $eventSchema)) 'recipient-only event advertises an optional exact source ID'
    $mgmt=Invoke-DotbridgeTool $dynamic 'session_read' @{sessionId=$future.sessionId;limit=1}
    Check ($mgmt.isError -and $mgmt.structuredContent.data.code -eq 'session_not_allowed' -and @($dynamic.allowlist).Count -eq 2) 'management remains pinned to two routes, not all authenticated sources'
    $store=Read-DotbridgeSubscriptions $dynamic
    $fallback=@{id='sub_recipient';active=$true;name='message.to_dot';arguments=@{recipient='dot-main'};principal='dot-main';url='https://example.test/exact';refreshBefore=[DateTimeOffset]::UtcNow.AddHours(1).ToString('o')}
    $exact=@{id='sub_exact';active=$true;name='message.to_dot';arguments=@{recipient='dot-main';sessionId=$future.sessionId};principal=$fallback.principal;url=$fallback.url;refreshBefore=$fallback.refreshBefore}
    $store.subscriptions=@($fallback)
    Save-DotbridgeSubscriptions $dynamic $store
    $sourceOnly=Call $dynamic $future 'send_message_to_dot' @{recipient='dot-main';text='authorized explicit message';idempotencyKey='future-source-0001'}
    $sourceId=[string]$sourceOnly.structuredContent.messageId
    Check ($sourceOnly.structuredContent.accepted -and $sourceOnly.structuredContent.queued -and
        (Test-Path (Get-DotbridgeStatePath $dynamic "outbox/$($sourceOnly.structuredContent.eventId)__sub_recipient.json"))) 'non-pilot native source routes a new explicit message to the recipient'
    $readMessage=Invoke-DotbridgeTool $dynamic 'message_read' @{messageId=$sourceId}
    Check (-not $readMessage.isError -and $readMessage.structuredContent.text -eq 'authorized explicit message' -and
        $readMessage.structuredContent.sessionId -eq $future.sessionId) 'consumer reads only the explicitly authorized message by messageId'
    $cross=Call $dynamic $c 'read_reply' @{messageId=$sourceId;waitMs=0}
    Check ($cross.isError -and $cross.structuredContent.data.code -eq 'message_not_allowed') 'another source cannot read the non-pilot source reply'
    $wrongRoute=Call $dynamic @{sessionId=$future.sessionId;directory=$a.directory} 'get_message_status' @{messageId=$sourceId}
    Check ($wrongRoute.isError -and $wrongRoute.structuredContent.data.code -in @('source_metadata_mismatch','opencode_http_404')) 'authenticated metadata rejects a forged source directory'
    $store.subscriptions=@($fallback,$exact)
    Save-DotbridgeSubscriptions $dynamic $store
    $next=Call $dynamic $future 'send_message_to_dot' @{recipient='dot-main';text='exact wins';idempotencyKey='future-source-0002'}
    $nextEvent=[string]$next.structuredContent.eventId
    Check ($next.structuredContent.queued -and (Test-Path (Get-DotbridgeStatePath $dynamic "outbox/${nextEvent}__sub_exact.json")) -and
        -not (Test-Path (Get-DotbridgeStatePath $dynamic "outbox/${nextEvent}__sub_recipient.json"))) 'exact and recipient-wide same route never double deliver'
    $retry=Call $dynamic $future 'send_message_to_dot' @{recipient='dot-main';text='authorized explicit message';idempotencyKey='future-source-0001'}
    Check ($retry.structuredContent.deduplicated -and $retry.structuredContent.messageId -eq $sourceId -and
        -not (Test-Path (Get-DotbridgeStatePath $dynamic "outbox/$($sourceOnly.structuredContent.eventId)__sub_exact.json"))) 'same-key retry preserves original frozen recipient and message ID'
    $dynamicReply=Reply-DotbridgeExplicitMessage $dynamic $sourceId 'answer to original message' 'future-reply-0001'
    $ownReply=Call $dynamic $future 'read_reply' @{messageId=$sourceId;waitMs=0}
    $routes=@([IO.File]::ReadAllLines($logPath)|ForEach-Object {$_|ConvertFrom-Json -AsHashtable})
    Check ($dynamicReply.replyAccepted -and $ownReply.structuredContent.reply.text -eq 'answer to original message' -and
        $routes[-1].sessionId -eq $future.sessionId -and $routes[-1].directory -eq $future.directory) 'quiet reply pins exact original non-pilot source and remains own-readable'
    $nativeConfig=$config.Clone();$nativeConfig.messaging=$config.messaging.Clone();$nativeConfig.messaging.sourcePolicy='all-sessions'
    $nativePath=Join-Path $temp 'dynamic-config.json'
    [IO.File]::WriteAllText($nativePath,($nativeConfig|ConvertTo-Json -Depth 20))
    $nativeFuture=Start-Source $nativePath $future
    try {
        $nativeRead=Mcp $nativeFuture 81 'read_reply' @{messageId=$sourceId;waitMs=0}
        $nativeManagement=Mcp $nativeFuture 82 'session_read' @{sessionId=$a.sessionId;limit=1}
        Check ($nativeRead.result.structuredContent.reply.text -eq 'answer to original message' -and
            $nativeManagement.result.isError -and $nativeManagement.result.structuredContent.data.code -eq 'unknown_tool') 'authenticated native future source exposes own message tools, never management history'
    } finally {if($nativeFuture -and -not $nativeFuture.HasExited){$nativeFuture.StandardInput.Close();if(-not $nativeFuture.WaitForExit(3000)){$nativeFuture.Kill($true)}}}
    $nativeForged=Start-Source $nativePath @{sessionId=$future.sessionId;directory=$a.directory}
    $null=$nativeForged.WaitForExit(5000)
    Check ($nativeForged.HasExited -and $nativeForged.ExitCode -ne 0) 'native all-session worker refuses mismatched directory at startup'
    $nativeUnauthenticated=Start-Source $nativePath $future 'invalid-fixture-password'
    $null=$nativeUnauthenticated.WaitForExit(5000)
    Check ($nativeUnauthenticated.HasExited -and $nativeUnauthenticated.ExitCode -ne 0) 'native all-session worker refuses incorrect API credential'
    "Explicit backend: $script:passed passed"
} catch {
    if($null -ne $mock -and $mock.HasExited){[Console]::Error.WriteLine('Mock stderr: '+$mock.StandardError.ReadToEnd())}
    throw
} finally {
    if($null -ne $mock -and -not $mock.HasExited){$mock.Kill($true);$null=$mock.WaitForExit(3000)}
    Remove-Item Env:EXPLICIT_MOCK_PASSWORD -ErrorAction SilentlyContinue
    if(Test-Path -LiteralPath $temp){Remove-Item -LiteralPath $temp -Recurse -Force}
}
