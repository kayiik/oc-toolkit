# Shared envelope parsing only. A native observation is not sender attestation.
function ConvertTo-RelayCanonical {
    param($Value)
    if ($Value -is [Collections.IDictionary]) {
        $ordered = [ordered]@{}
        foreach ($key in @($Value.Keys | Sort-Object)) { $ordered[$key] = ConvertTo-RelayCanonical $Value[$key] }
        return $ordered
    }
    if ($Value -is [array]) { return ,@($Value | ForEach-Object { ConvertTo-RelayCanonical $_ }) }
    $Value
}

function Get-RelayFingerprint {
    param($Value)
    $bytes = [Text.Encoding]::UTF8.GetBytes((ConvertTo-Json -InputObject (ConvertTo-RelayCanonical $Value) -Depth 40 -Compress))
    [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData($bytes)).ToLowerInvariant()
}

function Get-RelayNativeText {
    param($Message)
    $text = Get-OpenCodeProperty $Message 'text'
    if ($null -ne $text) { return [string]$text }
    $payload = Get-OpenCodeProperty $Message 'payload'
    $text = Get-OpenCodeProperty $payload 'text'
    if ($null -ne $text) { return [string]$text }
    $parts = Get-OpenCodeProperty $Message 'parts' (Get-OpenCodeProperty $Message 'content' @())
    @($parts | Where-Object { (Get-OpenCodeProperty $_ 'type') -eq 'text' } |
        ForEach-Object { [string](Get-OpenCodeProperty $_ 'text' '') }) -join "`n"
}

function ConvertFrom-RelayEnvelope {
    param([string]$Text)
    if ($Text.Length -gt 262144 -or $Text -notmatch '\A\[relay:([A-Za-z0-9][A-Za-z0-9._-]{0,95})\]\r?\n') { return $null }
    $id = $Matches[1]
    $sections = ([regex]'\r?\n\r?\n').Split($Text, 2)
    if ($sections.Count -ne 2) { return $null }
    $headers = @{}
    foreach ($line in @($sections[0] -split '\r?\n' | Select-Object -Skip 1)) {
        if ($line -notmatch '^(from|reply-to|in-reply-to|correlation-id|context): (.*)$') { return $null }
        $key = $Matches[1]; $value = $Matches[2]
        if ($headers.ContainsKey($key)) { return $null }
        $headers[$key] = $value
    }
    foreach ($name in @('in-reply-to','correlation-id')) {
        if ($headers.ContainsKey($name) -and $headers[$name] -notmatch '^[A-Za-z0-9][A-Za-z0-9._-]{0,95}$') { return $null }
    }
    $returnAddress = $null
    if ($headers.ContainsKey('reply-to')) {
        try { $returnAddress = $headers['reply-to'] | ConvertFrom-Json -AsHashtable -Depth 30 -ErrorAction Stop }
        catch { return $null }
        if ($returnAddress -isnot [Collections.IDictionary]) { return $null }
    }
    @{
        messageId = $id
        body = $sections[1]
        senderLabel = $(if ($headers.ContainsKey('from')) { $headers['from'] } else { '' })
        replyTo = $returnAddress
        inReplyTo = $(if ($headers.ContainsKey('in-reply-to')) { $headers['in-reply-to'] } else { $null })
        correlationId = $(if ($headers.ContainsKey('correlation-id')) { $headers['correlation-id'] } else { $id })
    }
}
