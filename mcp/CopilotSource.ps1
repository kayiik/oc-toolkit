# Copilot source-only transport. The extension owns the native SDK session;
# the bridge never treats a Copilot route as an OpenCode management endpoint.
function Get-DotbridgeCopilotPipeName {
    param($Config, [string]$SessionId, [string]$Directory)
    $material = ([IO.Path]::GetFullPath([string]$Config._configPath).ToLowerInvariant() + '|' + $SessionId + '|' + [IO.Path]::GetFullPath($Directory).ToLowerInvariant())
    return (Get-DotbridgeShaId 'dotbridge-copilot-' $material)
}

function Invoke-DotbridgeCopilotPipe {
    param($Config, [string]$SessionId, [string]$Directory, $Request)
    $pipeName = Get-DotbridgeCopilotPipeName $Config $SessionId $Directory
    $pipe = [IO.Pipes.NamedPipeClientStream]::new('.', $pipeName, [IO.Pipes.PipeDirection]::InOut)
    try {
        $pipe.Connect(1200)
        $writer = [IO.StreamWriter]::new($pipe, [Text.UTF8Encoding]::new($false), 1024, $true)
        $reader = [IO.StreamReader]::new($pipe, [Text.UTF8Encoding]::new($false), $true, 1024, $true)
        try {
            $writer.AutoFlush = $true
            $writer.WriteLine(($Request | ConvertTo-Json -Depth 12 -Compress))
            $line = $reader.ReadLineAsync().WaitAsync([TimeSpan]::FromMilliseconds(2500)).GetAwaiter().GetResult()
            if (-not $line) { throw 'Copilot extension returned no acknowledgement.' }
            return ($line | ConvertFrom-Json -AsHashtable -Depth 12)
        } finally { $writer.Dispose(); $reader.Dispose() }
    } finally { $pipe.Dispose() }
}

function Send-DotbridgeCopilotReply {
    param($Config, $Record, [string]$Text, [string]$IdempotencyKey, [bool]$Wake)
    $route = Get-DotbridgeSourceRoute $Config ([string]$Record.sessionId) 'copilot'
    if ([string]$route.directory -cne [string]$Record.directory) { Throw-DotbridgeError 'route_changed' 'Copilot reply route changed.' }
    $requestId = Get-DotbridgeShaId 'req_' "$($Record.sessionId)|$IdempotencyKey"
    $path = Get-DotbridgeDispatchPath $Config $requestId
    $existing = Read-DotbridgeJson $path
    if ($null -ne $existing) {
        if ([string]$existing.sessionId -cne [string]$route.sessionId -or [string]$existing.directory -cne [string]$route.directory -or [string]$existing.textSha256 -cne (Get-DotbridgeShaId 'sha_' $Text) -or [bool]$existing.wake -ne $Wake) {
            Throw-DotbridgeError 'reply_conflict' 'The Copilot dispatch key was used for another reply.'
        }
        if ([string]$existing.state -in @('attempted','unknown')) {
            try {
                $found = Invoke-DotbridgeCopilotPipe $Config $route.sessionId $route.directory @{operation='find';marker=[string]$existing.marker}
                if ($found.found -eq $true) { $existing.state='accepted-reconciled';$existing.detail='Marker found; not resent.' }
                else { $existing.state='unknown';$existing.detail='Marker not observed; outcome remains uncertain. No automatic retry.' }
            } catch { $existing.state='unknown';$existing.detail='Reconciliation unavailable; no automatic retry.' }
            Write-DotbridgeJson $path $existing
        }
        return (New-DotbridgeSendResult $existing $true)
    }
    $marker = "[dotbridge-out:$requestId root:$($Record.correlationId) hop:1]"
    $receipt = @{schemaVersion=1;requestId=$requestId;idempotencyKey=$IdempotencyKey;sessionId=[string]$route.sessionId;directory=[string]$route.directory;harness='copilot';wake=$Wake;marker=$marker;textSha256=(Get-DotbridgeShaId 'sha_' $Text);state='prepared';receipt=$path;detail='';preparedAt=[DateTimeOffset]::UtcNow.ToString('o')}
    Write-DotbridgeJson $path $receipt
    if (-not $Wake) {
        # SDK send() only injects a new user prompt, even with mode=enqueue.
        # Never silently turn a requested quiet reply into an agent wake.
        $receipt.state='rejected';$receipt.detail='Copilot SDK does not offer verified quiet reply delivery; request wake=true explicitly.'
    } else {
        $receipt.state='attempted';$receipt.attemptedAt=[DateTimeOffset]::UtcNow.ToString('o')
        Write-DotbridgeJson $path $receipt
        try {
            $response = Invoke-DotbridgeCopilotPipe $Config $route.sessionId $route.directory @{operation='send';marker=$marker;text=$Text;sessionId=[string]$route.sessionId;directory=[string]$route.directory}
            if ($response.accepted -eq $true) { $receipt.state='accepted';$receipt.detail='SDK accepted an enqueued user prompt; completion is not implied.' }
            else { $receipt.state='unknown';$receipt.detail='Copilot extension did not acknowledge SDK acceptance; reconcile before retry.' }
        } catch {
            $receipt.state='unknown';$receipt.detail='Copilot reply transport outcome unknown; reconcile before retry.'
            try {
                $found = Invoke-DotbridgeCopilotPipe $Config $route.sessionId $route.directory @{operation='find';marker=$marker}
                if ($found.found -eq $true) { $receipt.state='accepted-reconciled';$receipt.detail='Marker found after uncertain transport; no resend.' }
            } catch { }
        }
    }
    $receipt.updatedAt=[DateTimeOffset]::UtcNow.ToString('o')
    Write-DotbridgeJson $path $receipt
    return (New-DotbridgeSendResult $receipt $false)
}
