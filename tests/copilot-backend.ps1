$ErrorActionPreference='Stop'
$root=Split-Path -Parent $PSScriptRoot
Import-Module (Join-Path $root 'mcp\Dotbridge.psm1') -Force -DisableNameChecking
$temp=Join-Path $env:TEMP ('copilot-backend-'+[guid]::NewGuid().ToString('N'))
$null=New-Item -ItemType Directory -Path $temp
$script:count=0
function Check([bool]$ok,[string]$name) { if(-not $ok){throw "FAIL $name"};$script:count++;"PASS $name" }
try {
    $one=@{sessionId='a40df53b-35fa-4575-8df5-ddffea79997a';directory=(Join-Path $temp 'source-one')}
    $two=@{sessionId='50cfbdec-a1b5-4465-af39-919b1318544a';directory=(Join-Path $temp 'source-two')}
    $configPath=Join-Path $temp 'config.json'
    $config=@{schemaVersion=1;opencode=@{url='http://127.0.0.1:1';username='opencode';passwordEnv='COPILOT_BACKEND_TEST_PASSWORD';requestTimeoutSeconds=1};allowlist=@(@{sessionId='ses_management01';directory=$temp;label='manager';role='manager'});events=@{enabled=$true;collectionMode='explicit';stateDirectory='.state';pollLimit=10;summaryMaxChars=600;retentionDays=7;callbackMode='disabled';allowLoopbackCallbacks=$false;defaultTtlSeconds=3600;maxTtlSeconds=86400;maxAttempts=3;deliveryTimeoutSeconds=2;verificationCacheSeconds=0};messaging=@{enabled=$true;recipient='dot-main';copilotSources=@($one,$two)};policy=@{maxHops=2;maxTextChars=8000;maxReadMessages=20;maxReadChars=2000}}
    [IO.File]::WriteAllText($configPath,($config|ConvertTo-Json -Depth 30))
    $bridge=Read-DotbridgeConfig $configPath
    $notManager=$false
    try { $null=Get-DotbridgeAllowedRoute $bridge $one.sessionId } catch { $notManager=(Get-DotbridgeExceptionCode $_.Exception) -eq 'session_not_allowed' }
    Check $notManager 'Copilot route cannot gain management authority'
    $event=(Get-DotbridgeExplicitEventDefinition $bridge)
    Check (@($event.inputSchema.properties.sessionId.enum) -ccontains $one.sessionId) 'Copilot source appears only as explicit event origin'
    $args=@{recipient='dot-main';text='message from SDK source';idempotencyKey='copilot-shared-key-01'}
    function Call($caller,$name,$arguments) {Invoke-DotbridgeExplicitTool -Config $bridge -Role source -Name $name -Arguments $arguments -OriginSessionId $caller.sessionId -OriginDirectory $caller.directory -Harness copilot}
    $sentOne=Call $one 'send_message_to_dot' $args
    $sentTwo=Call $two 'send_message_to_dot' $args
    Check (-not $sentOne.isError -and -not $sentTwo.isError -and $sentOne.structuredContent.messageId -cne $sentTwo.structuredContent.messageId) 'Two exact Copilot sources create distinct durable records'
    $subscription=@{id='sub_copilot_one';active=$true;name='message.to_dot';arguments=@{sessionId=$one.sessionId;recipient='dot-main'};refreshBefore=[DateTimeOffset]::UtcNow.AddHours(1).ToString('o')}
    $store=Read-DotbridgeSubscriptions $bridge
    $store['subscriptions']=@($subscription)
    Save-DotbridgeSubscriptions $bridge $store
    $oldPath=Get-DotbridgeStatePath $bridge ('outbox/'+$sentOne.structuredContent.eventId+'__sub_copilot_one.json')
    Check (-not (Test-Path -LiteralPath $oldPath)) 'Late Copilot subscription cannot backfill earlier explicit message'
    $target=Call $one 'send_message_to_dot' @{recipient='dot-main';text=('word '*140);idempotencyKey='copilot-queued-key-01'}
    $queuedPath=Get-DotbridgeStatePath $bridge ('outbox/'+$target.structuredContent.eventId+'__sub_copilot_one.json')
    $queued=Read-DotbridgeJson $queuedPath
    Check ($target.structuredContent.queued -and $queued.event.data.summary.Length -le 400 -and [string]$queued.event.data.sessionId -ceq $one.sessionId) 'Copilot event enqueues only matching origin and summary is 400-char bounded'
    $again=Call $one 'send_message_to_dot' $args
    Check ($again.structuredContent.deduplicated -and $again.structuredContent.messageId -ceq $sentOne.structuredContent.messageId) 'Copilot same-key submission is idempotent'
    $conflict=Call $one 'send_message_to_dot' @{recipient='dot-main';text='changed';idempotencyKey='copilot-shared-key-01'}
    Check ($conflict.isError -and $conflict.structuredContent.data.code -eq 'idempotency_conflict') 'Copilot changed text conflicts with same key'
    $cross=Call $two 'read_reply' @{messageId=$sentOne.structuredContent.messageId;waitMs=0}
    Check ($cross.isError -and $cross.structuredContent.data.code -eq 'message_not_allowed') 'Second Copilot source cannot read first record'
    $wrong=Invoke-DotbridgeExplicitTool -Config $bridge -Role source -Name 'get_message_status' -Arguments @{messageId=$sentOne.structuredContent.messageId} -OriginSessionId $one.sessionId -OriginDirectory $two.directory -Harness copilot
    Check ($wrong.isError -and $wrong.structuredContent.data.code -eq 'directory_mismatch') 'Copilot source requires exact native workspace'
    $open=Invoke-DotbridgeExplicitTool -Config $bridge -Role source -Name 'get_message_status' -Arguments @{messageId=$sentOne.structuredContent.messageId} -OriginSessionId $one.sessionId -OriginDirectory $one.directory -Harness opencode
    Check ($open.isError -and $open.structuredContent.data.code -eq 'session_not_allowed') 'OpenCode harness cannot claim Copilot-only source'
    $quiet=Reply-DotbridgeExplicitMessage $bridge $sentOne.structuredContent.messageId 'quiet answer' 'copilot-reply-quiet01' $false
    Check ($quiet.state -eq 'reply_rejected' -and $quiet.replyDispatchState -eq 'rejected') 'Unsupported SDK quiet send rejects rather than waking agent'
    $unknown=Reply-DotbridgeExplicitMessage $bridge $sentTwo.structuredContent.messageId 'wake answer' 'copilot-reply-wake-01' $true
    Check ($unknown.state -eq 'reply_unknown' -and $unknown.reconcileBeforeRetry) 'Missing extension pipe yields unknown with reconcile-before-retry'
    $unknownAgain=Reply-DotbridgeExplicitMessage $bridge $sentTwo.structuredContent.messageId 'wake answer' 'copilot-reply-wake-01' $true
    Check ($unknownAgain.replyDispatchState -eq 'unknown' -and $unknownAgain.reconcileBeforeRetry) 'Unknown retry only attempts marker reconcile, never resends'
    $own=Call $two 'read_reply' @{messageId=$sentTwo.structuredContent.messageId;waitMs=0}
    Check ($own.structuredContent.replyAvailable -and $own.structuredContent.replyDispatchState -eq 'unknown' -and -not $own.structuredContent.replyAccepted) 'Exact origin sees reply without invented acceptance'
    "Copilot backend: $script:count passed (isolated source and absent-pipe fixture only)"
} finally {Remove-Item -LiteralPath $temp -Recurse -Force -ErrorAction SilentlyContinue}
