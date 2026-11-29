param(
    [int]$Port,
    [switch]$FailFirst,
    [switch]$BadChallenge
)

$ErrorActionPreference = 'Stop'
$secret = [Environment]::GetEnvironmentVariable('MCP_TEST_WEBHOOK_SECRET')
if ([string]::IsNullOrEmpty($secret) -or -not $secret.StartsWith('whsec_')) { throw 'MCP_TEST_WEBHOOK_SECRET is required.' }
$key = [Convert]::FromBase64String($secret.Substring(6))

function Send-Json {
    param($Response, [int]$Status, $Value)
    $json = $Value | ConvertTo-Json -Depth 30 -Compress
    $bytes = [System.Text.Encoding]::UTF8.GetBytes($json)
    $Response.StatusCode = $Status
    $Response.ContentType = 'application/json'
    $Response.OutputStream.Write($bytes, 0, $bytes.Length)
}

function Read-Body {
    param($Request)
    $reader = [System.IO.StreamReader]::new($Request.InputStream, [System.Text.Encoding]::UTF8)
    try { return $reader.ReadToEnd() } finally { $reader.Dispose() }
}

function Test-Signature {
    param([string] $Id, [string] $Timestamp, [string] $Body, [string] $Signature)
    $signed = "$Id.$Timestamp.$Body"
    $hmac = [System.Security.Cryptography.HMACSHA256]::new($key)
    try { $expected = 'v1,' + [Convert]::ToBase64String($hmac.ComputeHash([System.Text.Encoding]::UTF8.GetBytes($signed))) }
    finally { $hmac.Dispose() }
    return ($Signature -eq $expected)
}

$stats = @{
    verifications = 0
    events = 0
    failedOnce = 0
    invalidSignatures = 0
    lastEventId = ''
    lastSignatureValid = $false
    eventIds = @()
    eventsData = @()
    lastEvent = $null
}

$listener = [System.Net.HttpListener]::new()
$listener.Prefixes.Add("http://127.0.0.1:$Port/")
$listener.Start()
[Console]::Error.WriteLine("mock-callback listening on 127.0.0.1:$Port")

try {
    while ($listener.IsListening) {
        $context = $listener.GetContext()
        $request = $context.Request
        $response = $context.Response
        try {
            if ($request.Url.AbsolutePath -eq '/health') {
                Send-Json -Response $response -Status 200 -Value @{ ok = $true }
                continue
            }
            if ($request.Url.AbsolutePath -eq '/stats') {
                Send-Json -Response $response -Status 200 -Value $stats
                continue
            }
            if ($request.Url.AbsolutePath -eq '/shutdown') {
                Send-Json -Response $response -Status 200 -Value @{ ok = $true }
                $listener.Stop()
                break
            }
            if ($request.Url.AbsolutePath -ne '/callback' -or $request.HttpMethod -ne 'POST') {
                Send-Json -Response $response -Status 404 -Value $null
                continue
            }
            $body = Read-Body -Request $request
            $id = [string]$request.Headers['webhook-id']
            $timestamp = [string]$request.Headers['webhook-timestamp']
            $signature = [string]$request.Headers['webhook-signature']
            if (-not (Test-Signature -Id $id -Timestamp $timestamp -Body $body -Signature $signature)) {
                $stats.invalidSignatures++
                Send-Json -Response $response -Status 401 -Value $null
                continue
            }
            $payload = $body | ConvertFrom-Json -AsHashtable -Depth 30
            if ([string]$payload.type -eq 'verification') {
                $stats.verifications++
                $returned = if ($BadChallenge) { 'wrong-challenge' } else { [string]$payload.challenge }
                Send-Json -Response $response -Status 200 -Value @{ challenge = $returned }
                continue
            }
            if ($FailFirst -and $stats.failedOnce -eq 0) {
                $stats.failedOnce++
                Send-Json -Response $response -Status 500 -Value $null
                continue
            }
            $stats.events++
            $stats.lastEventId = $id
            $stats.lastSignatureValid = $true
            $stats.eventIds += $id
            $stats.eventsData += $payload
            $stats.lastEvent = $payload
            Send-Json -Response $response -Status 200 -Value @{ ok = $true }
        } catch {
            try { Send-Json -Response $response -Status 500 -Value $null } catch { }
        } finally {
            try { $response.Close() } catch { }
        }
    }
} finally {
    try { $listener.Stop() } catch { }
    try { $listener.Close() } catch { }
}


