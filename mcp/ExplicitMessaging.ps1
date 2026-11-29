# Loaded inside Dotbridge.psm1. Explicit messages share its authenticated delivery
# and dispatch code; this file never reads a TUI transcript to create a message.
function Test-DotbridgeExplicitEnabled {
    param($Config)
    $settings = Get-DotbridgeProperty $Config 'messaging' @{}
    return [bool](Get-DotbridgeProperty $settings 'enabled' $false)
}

function Assert-DotbridgeExplicitEnabled {
    param($Config)
    if (-not (Test-DotbridgeExplicitEnabled $Config)) { Throw-DotbridgeError 'messaging_disabled' 'Explicit messaging is not enabled.' }
}

function Get-DotbridgeExplicitPath {
    param($Config, [string]$MessageId)
    if ($MessageId -notmatch '^dm_[a-f0-9]{32}$') { Throw-DotbridgeError 'invalid_message_id' 'Invalid explicit message ID.' }
    return Get-DotbridgeStatePath $Config ("messages/$MessageId.json")
}

# The harness adapter supplies this context from its native invocation metadata,
# never from MCP tool arguments or model text. Bind it once per source MCP process.
function Assert-DotbridgeCaller {
    param($Config, [string]$SessionId, [string]$Directory, [ValidateSet('opencode','copilot','codex')][string]$Harness='opencode')
    if ([string]::IsNullOrWhiteSpace($SessionId) -or [string]::IsNullOrWhiteSpace($Directory) -or -not [IO.Path]::IsPathRooted($Directory)) {
        Throw-DotbridgeError 'caller_identity_missing' 'A native caller session and absolute directory are required.'
    }
    $route = Get-DotbridgeSourceRoute -Config $Config -SessionId $SessionId -Harness $Harness -Directory $Directory
    if ([IO.Path]::GetFullPath($Directory) -cne [string]$route.directory) {
        Throw-DotbridgeError 'directory_mismatch' 'Caller directory does not match the pinned route.'
    }
    if ($Harness -eq 'opencode' -and [string](Get-DotbridgeProperty $Config.messaging 'sourcePolicy' 'pinned') -eq 'all-sessions') {
        $verified = Invoke-OpenCodeApi -Config $Config -Method GET -Path ('/session/' + [uri]::EscapeDataString($SessionId)) -Directory $route.directory
        $actualDirectory = Get-OpenCodeDirectory $verified
        if ([string](Get-DotbridgeProperty $verified 'id' '') -cne $SessionId -or
            -not $actualDirectory -or
            -not [string]::Equals([IO.Path]::GetFullPath($actualDirectory), [string]$route.directory, [StringComparison]::OrdinalIgnoreCase)) {
            Throw-DotbridgeError 'source_metadata_mismatch' 'The authenticated server does not confirm this source session and directory.'
        }
    }
    return @{sessionId=[string]$route.sessionId;directory=[string]$route.directory;harness=$Harness}
}

function Read-DotbridgeExplicitRecord {
    param($Config, [string]$MessageId, [string]$OriginSessionId = '')
    Assert-DotbridgeExplicitEnabled $Config
    $record = Read-DotbridgeJson (Get-DotbridgeExplicitPath $Config $MessageId)
    if ($null -eq $record) { Throw-DotbridgeError 'message_not_found' 'Explicit message was not found.' }
    $route = Get-DotbridgeSourceRoute -Config $Config -SessionId ([string]$record.sessionId) -Harness ([string](Get-DotbridgeProperty $record 'harness' 'opencode')) -Directory ([string]$record.directory)
    if ([string]$route.directory -cne [string]$record.directory) { Throw-DotbridgeError 'route_changed' 'The saved source route no longer matches its source route.' }
    if ($OriginSessionId -and $OriginSessionId -cne [string]$record.sessionId) { Throw-DotbridgeError 'message_not_allowed' 'This message belongs to another source session.' }
    return $record
}

function Get-DotbridgeExplicitStatus {
    param($Config, [string]$MessageId, [string]$OriginSessionId = '', [switch]$IncludeMessage)
    $record = Read-DotbridgeExplicitRecord $Config $MessageId $OriginSessionId
    $delivered = $false
    $deliveryFailed = $false
    $queued = $false
    foreach ($path in @(Get-ChildItem -LiteralPath (Get-DotbridgeStatePath $Config 'outbox') -Filter ($record.eventId + '__*.json') -File -ErrorAction SilentlyContinue)) {
        $receipt = Read-DotbridgeJson $path.FullName
        if ([string]$receipt.state -eq 'delivered') { $delivered = $true }
        if ([string]$receipt.state -in @('pending', 'retry', 'attempted')) { $queued = $true }
        if ([string]$receipt.state -in @('failed','cancelled')) { $deliveryFailed = $true }
    }
    $reply = Get-DotbridgeProperty $record 'reply' $null
    $replyDispatchState = if ($null -ne $reply) { [string](Get-DotbridgeProperty $reply 'dispatchState' 'prepared') } else { '' }
    $state = if ($null -eq $reply) {
        if ($delivered) { 'delivered' } else { 'accepted' }
    } elseif ($replyDispatchState -eq 'available-passive') {
        'reply_available'
    } elseif ($replyDispatchState -in @('accepted', 'accepted-reconciled', 'delivered')) {
        'replied'
    } elseif ($replyDispatchState -eq 'rejected') {
        'reply_rejected'
    } elseif ($replyDispatchState -in @('unknown', 'not-observed', 'attempted')) {
        'reply_unknown'
    } else {
        'reply_pending'
    }
    $result = @{
        messageId = [string]$record.messageId; eventId = [string]$record.eventId
        correlationId = [string]$record.correlationId; sessionId = [string]$record.sessionId
        recipient = [string]$record.recipient; state = $state; accepted = $true
        queued = $queued; delivered = $delivered; handled = ($null -ne $reply); replyAvailable = ($null -ne $reply)
        replyRecorded = ($null -ne $reply); replyDispatchState = $replyDispatchState
        replyAccepted = ($replyDispatchState -in @('accepted', 'accepted-reconciled', 'delivered'))
        deliveryFailed = $deliveryFailed; acceptedAt = [string]$record.acceptedAt
        reply = $reply; retryAllowed = $false
        reconcileBeforeRetry = ($replyDispatchState -in @('unknown', 'not-observed', 'attempted'))
    }
    $targets = @(Get-DotbridgeProperty $record 'queueTargetIds' @())
    $targetsRecorded = if ($record -is [System.Collections.IDictionary]) { $record.Contains('queueTargetIds') } else { [bool]$record.PSObject.Properties['queueTargetIds'] }
    $activeTargets = @(Get-DotbridgeActiveSubscriptions $Config | Where-Object { $targets -ccontains [string]$_.id })
    $result['deliveryState'] = if ($delivered) { 'callback-received' } elseif (-not $targetsRecorded) { 'legacy-targets-unrecorded' } elseif ($targets.Count -eq 0) { 'no-subscription-at-send' } elseif ($deliveryFailed -and -not $queued) { 'failed' } elseif ($activeTargets.Count -eq 0) { 'subscription-unavailable' } elseif ($queued) { 'queued' } else { 'not-enqueued' }
    $result['cloudConnection'] = 'not-observed'
    $result['replyDeliveryMode'] = if ([string](Get-DotbridgeProperty $record 'harness' 'opencode') -eq 'codex') { 'source-poll' } else { 'native-dispatch' }
    if ($IncludeMessage) { $result['text'] = [string]$record.text; $result['artifactRef'] = [string]$record.artifactRef }
    return $result
}

function Get-DotbridgeMatchingExplicitSubscriptions {
    param($Config, [string]$SessionId, [string]$Recipient)
    $eligible = @(Get-DotbridgeActiveSubscriptions $Config | Where-Object {
        [string]$_.name -ceq 'message.to_dot' -and [string]$_.arguments.recipient -ceq $Recipient -and
        (-not (Get-DotbridgeProperty $_.arguments 'sessionId' '') -or [string]$_.arguments.sessionId -ceq $SessionId)
    })
    # Prefer exact over recipient-wide only for the same receiver principal+URL.
    foreach ($group in @($eligible | Group-Object { [string](Get-DotbridgeProperty $_ 'principal' '') + '|' + [string](Get-DotbridgeProperty $_ 'url' '') })) {
        @($group.Group | Sort-Object @{Expression={ if ([string](Get-DotbridgeProperty $_.arguments 'sessionId' '')) { 0 } else { 1 } }}, @{Expression={ [string]$_.id }})[0]
    }
}

function Send-DotbridgeExplicitMessage {
    param($Config, [string]$OriginSessionId, [string]$OriginDirectory, [string]$Recipient,
          [string]$Text, [string]$ArtifactRef = '', [string]$CorrelationId = '', [string]$IdempotencyKey,
          [ValidateSet('opencode','copilot','codex')][string]$Harness='opencode')
    Assert-DotbridgeExplicitEnabled $Config
    $route = Assert-DotbridgeCaller $Config $OriginSessionId $OriginDirectory $Harness
    if ($Harness -eq 'copilot' -and ($Text.Length -gt 8000 -or [int]$Config.policy.maxHops -gt 2 -or $Text -match '\[dotbridge-out:')) {
        Throw-DotbridgeError 'copilot_policy_limit' 'Copilot source messages require 8000 text characters, two hops, and no outbound marker.'
    }
    if ($Recipient -cne [string]$Config.messaging.recipient) { Throw-DotbridgeError 'recipient_not_allowed' 'Recipient is not configured for this bridge.' }
    if ($IdempotencyKey -notmatch '^[A-Za-z0-9._:-]{8,128}$') { Throw-DotbridgeError 'invalid_idempotency_key' 'Use 8-128 safe characters for idempotencyKey.' }
    if ([string]::IsNullOrWhiteSpace($Text) -or $Text.Length -gt [int]$Config.policy.maxTextChars) { Throw-DotbridgeError 'invalid_text' 'Text must be nonempty and within maxTextChars.' }
    if ($ArtifactRef.Length -gt 512 -or $ArtifactRef -match '[\x00-\x1f]') { Throw-DotbridgeError 'invalid_artifact_ref' 'artifactRef must be a bounded reference; files are never read automatically.' }
    if (-not $CorrelationId) { $CorrelationId = Get-DotbridgeShaId 'corr_' "$OriginSessionId|$IdempotencyKey" }
    if ($CorrelationId -notmatch '^[A-Za-z0-9._:-]{1,96}$') { Throw-DotbridgeError 'invalid_correlation_id' 'Invalid correlationId.' }
    $messageId = Get-DotbridgeShaId 'dm_' "$OriginSessionId|$Recipient|$IdempotencyKey"
    $path = Get-DotbridgeExplicitPath $Config $messageId
    $mutex = Enter-DotbridgeMutex $Config 'explicit-messages'
    try {
        $existing = Read-DotbridgeJson $path
        if ($null -ne $existing) {
            if ([string]$existing.sessionId -cne $OriginSessionId -or [string]$existing.directory -cne [string]$route.directory -or [string](Get-DotbridgeProperty $existing 'harness' 'opencode') -cne $Harness -or [string]$existing.recipient -cne $Recipient -or [string]$existing.idempotencyKey -cne $IdempotencyKey -or [string]$existing.text -cne $Text -or [string]$existing.artifactRef -cne $ArtifactRef -or [string]$existing.correlationId -cne $CorrelationId) {
                Throw-DotbridgeError 'idempotency_conflict' 'This key was already used for a different message.'
            }
            $record = $existing
        } else {
            # Freeze only subscriptions eligible at submission time. A retry can
            # finish an interrupted enqueue but cannot recruit later subscribers.
            $targets = @(Get-DotbridgeMatchingExplicitSubscriptions $Config $OriginSessionId $Recipient | ForEach-Object { [string]$_.id })
            if ([bool](Get-DotbridgeProperty $Config.messaging 'requireRecipientSubscription' $false) -and $targets.Count -eq 0) {
                Throw-DotbridgeError 'recipient_unavailable' 'No active eligible recipient subscription exists. No message was accepted or sent.'
            }
            $record = @{
                schemaVersion = 1; messageId = $messageId; submissionVersion = 2
                eventId = Get-DotbridgeShaId 'evt_' "explicit|$messageId"
                sessionId = $OriginSessionId; directory = [string]$route.directory; harness = $Harness; recipient = $Recipient
                text = $Text; artifactRef = $ArtifactRef; correlationId = $CorrelationId
                idempotencyKey = $IdempotencyKey; acceptedAt = [DateTimeOffset]::UtcNow.ToString('o'); reply = $null
                queueTargetIds = $targets
            }
            Write-DotbridgeJson $path $record
        }
    } finally { Exit-DotbridgeMutex $mutex }
    # This is the only enqueue call site. It reads the same durable record
    # again; duplicate submission repairs a record-before-enqueue interruption.
    if ([int](Get-DotbridgeProperty $record 'submissionVersion' 0) -eq 2 -and $null -eq $record.reply) {
        $null=Invoke-DotbridgeExplicitQueue $Config $messageId
    }
    $result = Get-DotbridgeExplicitStatus $Config $messageId $OriginSessionId
    $result['deduplicated'] = ($null -ne $existing)
    return $result
}

function Invoke-DotbridgeExplicitQueue {
    param($Config, [string]$MessageId)
    Assert-DotbridgeExplicitEnabled $Config
    # No directory enumeration, poll, startup or status/read path can enqueue.
    $record = Read-DotbridgeExplicitRecord $Config $MessageId
    if ([int](Get-DotbridgeProperty $record 'submissionVersion' 0) -ne 2 -or $null -ne $record.reply) {
        return @{created=0;skipped=0;subscriptions=0}
    }
    $mutex = Enter-DotbridgeMutex $Config 'events'
    try {
        $created = 0
        $targets = @(Get-DotbridgeProperty $record 'queueTargetIds' @())
        $subscriptions = @(Get-DotbridgeActiveSubscriptions $Config | Where-Object {
            [string]$_.name -ceq 'message.to_dot' -and
            (-not (Get-DotbridgeProperty $_.arguments 'sessionId' '') -or [string]$_.arguments.sessionId -ceq [string]$record.sessionId) -and
            [string]$_.arguments.recipient -ceq [string]$record.recipient -and
            $targets -ccontains [string]$_.id
        })
        $outbox = Get-DotbridgeStatePath $Config 'outbox'
        Ensure-DotbridgeDirectory $outbox
        foreach ($subscription in $subscriptions) {
                $path = Join-Path $outbox ($record.eventId + '__' + $subscription.id + '.json')
                if (Test-Path -LiteralPath $path) { continue }
                $now = [DateTimeOffset]::UtcNow.ToString('o')
                $event = @{
                    eventId = [string]$record.eventId; name = 'message.to_dot'; timestamp = [string]$record.acceptedAt; cursor = $null
                    data = @{
                        messageId = [string]$record.messageId; sessionId = [string]$record.sessionId
                        recipient = [string]$record.recipient; correlationId = [string]$record.correlationId
                        summary = Get-DotbridgeBoundedText ([string]$record.text) $(if ([string](Get-DotbridgeProperty $record 'harness' 'opencode') -eq 'copilot') { [math]::Min(397, [int]$Config.events.summaryMaxChars) } else { [int]$Config.events.summaryMaxChars })
                        artifactRef = [string]$record.artifactRef; explicit = $true
                    }
                }
                Write-DotbridgeJson $path @{schemaVersion=1;eventId=$record.eventId;subscriptionId=$subscription.id;event=$event;state='pending';attempts=0;nextAttemptAt=$now;createdAt=$now;updatedAt=$now}
                $created++
        }
        return @{created=$created;skipped=0;subscriptions=$subscriptions.Count}
    } finally { Exit-DotbridgeMutex $mutex }
}

function Reply-DotbridgeExplicitMessage {
    param($Config, [string]$MessageId, [string]$Text, [string]$IdempotencyKey, [bool]$Wake = $false)
    if ($IdempotencyKey -notmatch '^[A-Za-z0-9._:-]{8,128}$') { Throw-DotbridgeError 'invalid_idempotency_key' 'Use 8-128 safe characters for idempotencyKey.' }
    if ([string]::IsNullOrWhiteSpace($Text) -or $Text.Length -gt [math]::Max(1,([int]$Config.policy.maxTextChars - 256))) { Throw-DotbridgeError 'invalid_text' 'Reply must be nonempty and within the bounded reply size.' }
    $mutex = Enter-DotbridgeMutex $Config ('reply-' + $MessageId)
    try {
        $record = Read-DotbridgeExplicitRecord $Config $MessageId
        if ([string](Get-DotbridgeProperty $record 'harness' 'opencode') -eq 'codex' -and $Wake) { Throw-DotbridgeError 'codex_wake_unsupported' 'Codex replies are available to the exact source by polling; native wake is not supported by this bridge slice.' }
        if ($null -ne $record.reply) {
            if ([string]$record.reply.idempotencyKey -cne $IdempotencyKey -or [string]$record.reply.text -cne $Text -or [bool]$record.reply.wake -ne $Wake) { Throw-DotbridgeError 'reply_conflict' 'A different reply is already recorded for this message.' }
        } else {
            $record.reply = @{text=$Text;idempotencyKey=$IdempotencyKey;wake=$Wake;repliedAt=[DateTimeOffset]::UtcNow.ToString('o');dispatchState='prepared'}
            Write-DotbridgeJson (Get-DotbridgeExplicitPath $Config $MessageId) $record
        }
        # The existing dispatch store reconciles attempted/unknown sends and never
        # repeats an uncertain POST. Reusing the same key is safe after a restart.
        $dispatchKey = Get-DotbridgeShaId 'reply_' "$MessageId|$IdempotencyKey"
        $body = "[dot reply message:$MessageId correlation:$($record.correlationId)]`n$Text"
        $dispatch = if ([string](Get-DotbridgeProperty $record 'harness' 'opencode') -eq 'codex') {
            @{state='available-passive';requestId=$dispatchKey}
        } elseif ([string](Get-DotbridgeProperty $record 'harness' 'opencode') -eq 'copilot') {
            Send-DotbridgeCopilotReply -Config $Config -Record $record -Text $body -IdempotencyKey $dispatchKey -Wake $Wake
        } else {
            Send-DotbridgeMessage -Config $Config -SessionId ([string]$record.sessionId) -Text $body -IdempotencyKey $dispatchKey -Quiet:(-not $Wake) -CorrelationId ([string]$record.correlationId) -ReplyRoute @{directory=[string]$record.directory}
        }
        $record.reply['dispatchState'] = [string]$dispatch.state
        $record.reply['dispatchRequestId'] = [string]$dispatch.requestId
        Write-DotbridgeJson (Get-DotbridgeExplicitPath $Config $MessageId) $record
        return Get-DotbridgeExplicitStatus $Config $MessageId
    } finally { Exit-DotbridgeMutex $mutex }
}

function Get-DotbridgeExplicitEventDefinition {
    param($Config)
    $otherSources = @((Get-DotbridgeProperty $Config.messaging 'copilotSources' @())) + @((Get-DotbridgeProperty $Config.messaging 'codexSources' @()))
    $sourceIds = @(@($Config.allowlist) + @((Get-DotbridgeProperty (Get-DotbridgeProperty $Config 'messaging' @{}) 'sources' @())) + $otherSources) | ForEach-Object { [string]$_.sessionId }
    $copilotIds = @($otherSources | ForEach-Object { [string]$_.sessionId })
    $sessionProperty = if ([string](Get-DotbridgeProperty $Config.messaging 'sourcePolicy' 'pinned') -eq 'all-sessions') {
        if ($copilotIds.Count) { @{anyOf=@(@{type='string';pattern='^ses_[A-Za-z0-9]{8,128}$'},@{type='string';enum=$copilotIds})} }
        else { @{type='string';pattern='^ses_[A-Za-z0-9]{8,128}$'} }
    } elseif (@($sourceIds).Count) { @{type='string';enum=@($sourceIds)} } else { @{type='string';pattern='^$'} }
    return @{
        name='message.to_dot';description='An authenticated source deliberately sent a bounded explicit message. Subscribe by recipient; optional sessionId narrows to one source. This is separate from management session tools and external platform approval.';delivery=@('webhook')
        inputSchema=@{type='object';properties=@{sessionId=$sessionProperty;recipient=@{type='string';enum=@([string]$Config.messaging.recipient)}};required=@('recipient');additionalProperties=$false}
        payloadSchema=@{type='object';properties=@{messageId=@{type='string'};sessionId=@{type='string'};recipient=@{type='string'};correlationId=@{type='string'};summary=@{type='string'};artifactRef=@{type='string'};explicit=@{type='boolean';const=$true}};required=@('messageId','sessionId','recipient','correlationId','summary','artifactRef','explicit');additionalProperties=$false}
    }
}

function Get-DotbridgeExplicitTools {
    param($Config, [ValidateSet('source','dot')][string]$Role)
    $messageId=@{type='string';pattern='^dm_[a-f0-9]{32}$'}
    $key=@{type='string';pattern='^[A-Za-z0-9._:-]{8,128}$'}
    $readSchema=@{type='object';properties=@{messageId=$messageId};required=@('messageId');additionalProperties=$false}
    if ($Role -eq 'source') {
        @{
            name='send_message_to_dot';description='Deliberately send only this bounded text/reference to the configured dot recipient. Returns durable acceptance, not a synchronous assistant answer.'
            inputSchema=@{type='object';properties=@{recipient=@{type='string';enum=@([string]$Config.messaging.recipient)};text=@{type='string';minLength=1;maxLength=[int]$Config.policy.maxTextChars};artifactRef=@{type='string';maxLength=512};correlationId=@{type='string';pattern='^[A-Za-z0-9._:-]{1,96}$'};idempotencyKey=$key};required=@('recipient','text','idempotencyKey');additionalProperties=$false}
        }
        @{name='get_message_status';description='Read accepted, delivered, replied, failure and reply dispatch states for your own explicit message.';inputSchema=$readSchema}
        @{name='read_reply';description='Read your correlated reply, optionally waiting up to 10 seconds. Timeout returns pending and never resends.';inputSchema=@{type='object';properties=@{messageId=$messageId;waitMs=@{type='integer';minimum=0;maximum=10000}};required=@('messageId');additionalProperties=$false}}
    } else {
        @{name='message_read';description='Read one explicitly authorized message by messageId, not session history or control. Returns its truthful delivery/reply states.';inputSchema=$readSchema}
        @{name='message_reply';description='Reply to the saved exact source origin, independent of management pins. OpenCode uses quiet/native dispatch; Codex records a passive own-source reply and rejects wake=true. Recording is distinct from source consumption.';inputSchema=@{type='object';properties=@{messageId=$messageId;text=@{type='string';minLength=1;maxLength=[math]::Max(1,([int]$Config.policy.maxTextChars-256))};idempotencyKey=$key;wake=@{type='boolean'}};required=@('messageId','text','idempotencyKey');additionalProperties=$false}}
    }
}

function Invoke-DotbridgeExplicitTool {
    param($Config, [string]$Role, [string]$Name, $Arguments, [string]$OriginSessionId='', [string]$OriginDirectory='', [ValidateSet('opencode','copilot','codex')][string]$Harness='opencode')
    try {
        Assert-DotbridgeExplicitEnabled $Config
        $definition=@(Get-DotbridgeExplicitTools $Config $Role | Where-Object {$_.name -ceq $Name})
        if ($definition.Count -ne 1) { Throw-DotbridgeError 'unknown_tool' 'This tool is not available to this MCP role.' }
        if ($Role -eq 'source') {
            $caller = Assert-DotbridgeCaller $Config $OriginSessionId $OriginDirectory $Harness
            $OriginSessionId = [string]$caller.sessionId
            $OriginDirectory = [string]$caller.directory
        }
        $null=($Arguments | ConvertTo-Json -Depth 20 -Compress) | Test-Json -Schema ($definition[0].inputSchema | ConvertTo-Json -Depth 20 -Compress) -ErrorAction Stop
        switch ($Name) {
            'send_message_to_dot' { $result=Send-DotbridgeExplicitMessage -Config $Config -OriginSessionId $OriginSessionId -OriginDirectory $OriginDirectory -Recipient ([string]$Arguments.recipient) -Text ([string]$Arguments.text) -ArtifactRef ([string](Get-DotbridgeProperty $Arguments 'artifactRef' '')) -CorrelationId ([string](Get-DotbridgeProperty $Arguments 'correlationId' '')) -IdempotencyKey ([string]$Arguments.idempotencyKey) -Harness $Harness }
            'message_reply' { $result=Reply-DotbridgeExplicitMessage -Config $Config -MessageId ([string]$Arguments.messageId) -Text ([string]$Arguments.text) -IdempotencyKey ([string]$Arguments.idempotencyKey) -Wake:([bool](Get-DotbridgeProperty $Arguments 'wake' $false)) }
            default {
                $result=Get-DotbridgeExplicitStatus -Config $Config -MessageId ([string]$Arguments.messageId) -OriginSessionId $OriginSessionId -IncludeMessage:($Name -eq 'message_read')
                if($Name -eq 'read_reply'){
                    $deadline=[DateTimeOffset]::UtcNow.AddMilliseconds([int](Get-DotbridgeProperty $Arguments 'waitMs' 0))
                    while(-not $result.replyAvailable -and [DateTimeOffset]::UtcNow -lt $deadline){
                        Start-Sleep -Milliseconds 100
                        $result=Get-DotbridgeExplicitStatus -Config $Config -MessageId ([string]$Arguments.messageId) -OriginSessionId $OriginSessionId
                    }
                    $result['pending']=(-not $result.replyAvailable)
                }
            }
        }
        return @{content=@(@{type='text';text=($result|ConvertTo-Json -Depth 30 -Compress)});structuredContent=$result;isError=$false}
    } catch { return New-DotbridgeToolError -Message $_.Exception.Message -Data @{code=(Get-DotbridgeExceptionCode $_.Exception)} }
}

function Get-DotbridgeToolDefinitions {
    param($Config)
    Get-DotbridgeLegacyToolDefinitions $Config
    if(Test-DotbridgeExplicitEnabled $Config){Get-DotbridgeExplicitTools $Config 'dot'}
}

function Get-DotbridgeEventDefinitions {
    param($Config)
    # Retain legacy definitions/subscriptions during migration. Only the explicit
    # poll mode changes the source of newly enqueued events.
    Get-DotbridgeLegacyEventDefinitions $Config
    if(Test-DotbridgeExplicitEnabled $Config){Get-DotbridgeExplicitEventDefinition $Config}
}

function Invoke-DotbridgePoll {
    param($Config)
    if([string](Get-DotbridgeProperty $Config.events 'collectionMode' 'transcript') -eq 'explicit') {
        return @{created=0;skipped=0;subscriptions=0}
    }
    return Invoke-DotbridgeLegacyPoll $Config
}
