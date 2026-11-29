$ErrorActionPreference='Stop'
$root=Split-Path -Parent $PSScriptRoot
Import-Module (Join-Path $root 'mcp/Dotbridge.psm1') -Force -DisableNameChecking
$temp=Join-Path ([IO.Path]::GetTempPath()) ('coord-dot-product-'+[guid]::NewGuid().ToString('N'))
[IO.Directory]::CreateDirectory($temp)|Out-Null
$script:checks=0
function Check([bool]$Value,[string]$Name){if(-not $Value){throw "FAIL $Name"};$script:checks++;"PASS $Name"}
$cli=Join-Path $root 'mcp/bridge.ps1'
$configPath=Join-Path $temp 'bridge.json'
$state=Join-Path $temp 'state'
$one='11111111-1111-4111-8111-111111111111'
$two='22222222-2222-4222-8222-222222222222'
try {
    $preview=& $cli setup -Config $configPath -StateDirectory $state|ConvertFrom-Json
    Check (-not $preview.applied -and -not(Test-Path -LiteralPath $configPath)) 'setup preview writes no profile'
    $setup=& $cli setup -Config $configPath -StateDirectory $state -Apply|ConvertFrom-Json
    $disabled=Read-DotbridgeConfig $configPath
    Check (-not $disabled.messaging.enabled -and @($disabled.allowlist).Count -eq 0) 'new profile is disabled without fake management IDs'
    $refused=$false;try{$null=& $cli setup -Config $configPath -StateDirectory $state -Apply}catch{$refused=$true};Check $refused 'setup refuses existing profile'
    $before=(Get-FileHash -LiteralPath $configPath).Hash
    $null=& $cli enroll -Config $configPath -Harness codex -Session $one -Directory $temp
    Check ((Get-FileHash -LiteralPath $configPath).Hash -ceq $before) 'enrollment preview preserves profile bytes'
    foreach($id in @($one,$two)){$null=& $cli enroll -Config $configPath -Harness codex -Session $id -Directory $temp -Apply}
    $null=& $cli enroll -Config $configPath -Harness opencode -Session 'ses_productsource0001' -Directory $temp -Apply
    $enrolled=Read-DotbridgeConfig $configPath
    Check (@($enrolled.messaging.codexSources).Count -eq 2 -and @($enrolled.messaging.sources).Count -eq 1 -and @($enrolled.allowlist).Count -eq 0) 'exact source enrollment preserves management isolation'
    $remap=$false;try{$null=& $cli enroll -Config $configPath -Harness codex -Session $one -Directory (Split-Path -Parent $temp) -Apply}catch{$remap=$true};Check $remap 'silent remapping refused'
    $nativeProfile=Join-Path $temp 'codex-native.json'
    $null=& $cli bind -Config $configPath -Harness codex -Session $one -Directory $temp -Registration $nativeProfile -Apply
    $native=Get-Content -Raw -LiteralPath $nativeProfile|ConvertFrom-Json
    Check (-not $native.enabled -and $native.dot.enabled -and $native.dot.configPath -ceq $configPath) 'Codex bind stages disabled native profile only'
    $openRegistration=Join-Path $temp 'opencode-registration.json'
    $null=& $cli bind -Config $configPath -Harness opencode -Session 'ses_productsource0001' -Directory $temp -Registration $openRegistration -Apply
    $registered=Get-Content -Raw -LiteralPath $openRegistration|ConvertFrom-Json
    Check ($registered.configPath -ceq $configPath -and (Test-Path -LiteralPath $registered.scriptPath)) 'OpenCode binding uses its actual installed entrypoint'
    $null=& $cli enable -Config $configPath -CallbackMode disabled -Apply
    $bridge=Read-DotbridgeConfig $configPath
    Check ($bridge.messaging.enabled -and $bridge.events.enabled -and $bridge.messaging.requireRecipientSubscription) 'local enable preserves explicit recipient readiness requirement'
    Check (@(Get-DotbridgeLegacyToolDefinitions $bridge).Count -eq 0 -and @(Get-DotbridgeLegacyEventDefinitions $bridge).Count -eq 0) 'source-only bridge exposes no empty management schemas'
    Check (@((Get-DotbridgeExplicitEventDefinition $bridge).inputSchema.properties.sessionId.enum) -ccontains $one) 'explicit event metadata includes enrolled Codex origin only'
    function Call($id,$name,$arguments){Invoke-DotbridgeExplicitTool -Config $bridge -Role source -Name $name -Arguments $arguments -OriginSessionId $id -OriginDirectory $temp -Harness codex}
    $args=@{recipient='dot-main';text='explicit fixture request';idempotencyKey='product-message-0001';correlationId='product-correlation-0001'}
    $notReady=Call $one 'send_message_to_dot' $args
    Check ($notReady.isError -and $notReady.structuredContent.data.code -eq 'recipient_unavailable' -and -not(Test-Path -LiteralPath (Join-Path $state 'messages'))) 'disconnected recipient refuses new send before acceptance'
    $subscription=@{id='sub_product_fixture';active=$true;name='message.to_dot';principal='fixture';url='fixture-not-called';arguments=@{recipient='dot-main'};refreshBefore=[DateTimeOffset]::UtcNow.AddHours(1).ToString('o')}
    Save-DotbridgeSubscriptions $bridge @{schemaVersion=1;subscriptions=@($subscription)}
    $sent=Call $one 'send_message_to_dot' $args
    Check (-not $sent.isError -and $sent.structuredContent.accepted -and $sent.structuredContent.queued -and -not $sent.structuredContent.delivered) 'Codex source accepts one explicit message without inventing callback delivery'
    $id=$sent.structuredContent.messageId
    $again=Call $one 'send_message_to_dot' $args
    Check ($again.structuredContent.deduplicated -and @(Get-ChildItem -LiteralPath (Join-Path $state 'messages') -File).Count -eq 1) 'same native source/key deduplicates durable message'
    $cross=Call $two 'read_reply' @{messageId=$id;waitMs=0}
    Check ($cross.isError -and $cross.structuredContent.data.code -eq 'message_not_allowed') 'second source cannot read first reply'
    $forged=Call $one 'send_message_to_dot' ($args+@{sessionId=$two})
    Check $forged.isError 'source identity cannot be supplied in tool arguments'
    $manager=$false;try{$null=Get-DotbridgeAllowedRoute $bridge $one}catch{$manager=$true};Check $manager 'Codex source cannot gain session management'
    $wake=$false;try{$null=Reply-DotbridgeExplicitMessage $bridge $id 'fixture answer' 'product-reply-0001' $true}catch{$wake=(Get-DotbridgeExceptionCode $_.Exception) -eq 'codex_wake_unsupported'}
    Check ($wake -and -not(Read-DotbridgeExplicitRecord $bridge $id).reply) 'unsupported Codex wake refuses before recording a reply'
    $reply=Reply-DotbridgeExplicitMessage $bridge $id 'fixture answer' 'product-reply-0001' $false
    Check ($reply.state -eq 'reply_available' -and $reply.replyAvailable -and -not $reply.replyAccepted -and $reply.replyDeliveryMode -eq 'source-poll') 'passive Codex reply is durable without native-dispatch claim'
    $own=Call $one 'read_reply' @{messageId=$id;waitMs=0}
    Check ($own.structuredContent.reply.text -ceq 'fixture answer' -and -not $own.structuredContent.pending -and $own.structuredContent.correlationId -ceq $args.correlationId) 'original native source reads its correlated answer'
    $null=Reply-DotbridgeExplicitMessage $bridge $id 'fixture answer' 'product-reply-0001' $false
    $conflict=$false;try{$null=Reply-DotbridgeExplicitMessage $bridge $id 'changed answer' 'product-reply-0001' $false}catch{$conflict=$true};Check $conflict 'reply replay deduplicates and changed reply refuses'
    $subscription.refreshBefore=[DateTimeOffset]::UtcNow.AddMinutes(-1).ToString('o');Save-DotbridgeSubscriptions $bridge @{schemaVersion=1;subscriptions=@($subscription)}
    $status=Call $one 'get_message_status' @{messageId=$id}
    Check ($status.structuredContent.deliveryState -eq 'subscription-unavailable' -and $status.structuredContent.cloudConnection -eq 'not-observed') 'expired subscription is distinct from cloud connection evidence'
    $doctor=& $cli doctor -Config $configPath|ConvertFrom-Json
    Check ($doctor.issues -contains 'no-active-recipient-subscription' -and $doctor.notifierState -eq 'not-observed') 'doctor identifies absent subscription and unobserved notifier'
    Write-DotbridgeJson (Join-Path $state 'notifier-heartbeat.json') @{at=[DateTimeOffset]::UtcNow.AddMinutes(-5).ToString('o');intervalSeconds=5;watch=$true}
    $stale=& $cli status -Config $configPath|ConvertFrom-Json
    Check ($stale.notifierState -eq 'stale-tick' -and $stale.cloudConnection -eq 'not-observed') 'stale notifier is reported without claiming tunnel connectivity'
    $newConfig=Join-Path $temp 'tick-profile.json';$tickState=Join-Path $temp 'tick-state'
    $null=& $cli setup -Config $newConfig -StateDirectory $tickState -Apply
    $null=& (Join-Path $root 'mcp/notify.ps1') -Config $newConfig -Once
    $tick=& $cli status -Config $newConfig|ConvertFrom-Json
    Check ($tick.notifierState -eq 'last-tick-only') 'one-shot tick is never advertised as a running notifier'
    $repairTarget=Join-Path $temp 'repair-project';[IO.Directory]::CreateDirectory($repairTarget)|Out-Null
    $repair=& $cli repair -PackageRoot $root -Target $repairTarget|ConvertFrom-Json
    Check ($repair.mode -eq 'preview' -and -not(Test-Path -LiteralPath (Join-Path $repairTarget '.coordination-toolkit'))) 'repair reuses installer preview without mutating target'
    $installed=& (Join-Path $root 'install.ps1') -Target $repairTarget|ConvertFrom-Json
    $modifiedRegistration=Join-Path $installed.openCode 'shared-message-registration.json'
    [IO.File]::AppendAllText($modifiedRegistration,"`n")
    $modifiedHash=(Get-FileHash -LiteralPath $modifiedRegistration).Hash
    $missingFile=Join-Path $installed.runtime 'mcp/codex-source.ps1'
    Remove-Item -LiteralPath $missingFile
    $missingModule=Join-Path $installed.runtime 'mcp/Dotbridge.psm1'
    Remove-Item -LiteralPath $missingModule
    $repaired=& (Join-Path $installed.runtime 'mcp/bridge.ps1') repair -PackageRoot $root -Target $repairTarget -Apply|ConvertFrom-Json
    Check ($repaired.restored -eq 2 -and (Test-Path -LiteralPath $missingFile) -and (Test-Path -LiteralPath $missingModule) -and (Get-FileHash -LiteralPath $modifiedRegistration).Hash -ceq $modifiedHash) 'installed repair works with missing core module and preserves customized registration'
    "Dot product: $script:checks checks passed (isolated local state only)"
} finally {
    $resolved=[IO.Path]::GetFullPath($temp)
    if(-not $resolved.StartsWith(([IO.Path]::GetFullPath([IO.Path]::GetTempPath())),[StringComparison]::OrdinalIgnoreCase) -or -not(Split-Path -Leaf $resolved).StartsWith('coord-dot-product-')){throw 'Unexpected fixture cleanup path'}
    Remove-Item -LiteralPath $resolved -Recurse -Force
}
