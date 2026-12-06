param(
    [ValidateSet('stdio', 'http')]
    [string]$Transport = 'stdio',
    [int]$Port = 8788,
    [string]$Config = (Join-Path $PSScriptRoot 'config.json')
)

$ErrorActionPreference = 'Stop'
Import-Module (Join-Path $PSScriptRoot 'Dotbridge.psm1') -Force -DisableNameChecking
$bridgeConfig = Read-DotbridgeConfig -Path $Config

function Write-JsonLine {
    param($Value)
    [Console]::Out.WriteLine(($Value | ConvertTo-Json -Depth 50 -Compress))
}

function Invoke-StdioTransport {
    [Console]::InputEncoding = [System.Text.UTF8Encoding]::new($false)
    [Console]::OutputEncoding = [System.Text.UTF8Encoding]::new($false)
    $connection = New-DotbridgeMcpConnection
    while ($null -ne ($line = [Console]::In.ReadLine())) {
        if ([string]::IsNullOrWhiteSpace($line)) { continue }
        try {
            $message = $line | ConvertFrom-Json -AsHashtable -Depth 50
        } catch {
            Write-JsonLine @{ jsonrpc = '2.0'; id = $null; error = @{ code = -32700; message = 'Parse error' } }
            continue
        }
        $response = Invoke-DotbridgeConnectionMessage -Config $bridgeConfig -Message $message -Connection $connection -Principal 'local-stdio'
        if ($null -ne $response) { Write-JsonLine $response }
    }
}

function Invoke-HttpTransport {
    $token = [Environment]::GetEnvironmentVariable('DOTBRIDGE_LOCAL_TOKEN')
    if ([string]::IsNullOrEmpty($token)) {
        throw 'DOTBRIDGE_LOCAL_TOKEN must be set for the local authenticated HTTP transport.'
    }
    $prefix = "http://127.0.0.1:$Port/"
    $listener = [System.Net.HttpListener]::new()
    $listener.Prefixes.Add($prefix)
    $listener.Start()
    $sessions = [Collections.Hashtable]::new([StringComparer]::Ordinal)
    [Console]::Error.WriteLine("dotbridge local MCP listening on $prefix (loopback only)")
    try {
        while ($listener.IsListening) {
            $context = $listener.GetContext()
            $request = $context.Request
            $response = $context.Response
            try {
                if ($request.HttpMethod -eq 'GET' -and $request.Url.AbsolutePath -eq '/health') {
                    $bytes = [System.Text.Encoding]::UTF8.GetBytes('{"ok":true}')
                    $response.StatusCode = 200
                    $response.ContentType = 'application/json'
                    $response.OutputStream.Write($bytes, 0, $bytes.Length)
                    continue
                }
                $authorization = [string]$request.Headers['Authorization']
                $expected = "Bearer $token"
                if (-not (Test-DotbridgeConstantTimeEquals -Left $authorization -Right $expected)) {
                    $response.StatusCode = 401
                    continue
                }
                if ($request.Url.AbsolutePath -ne '/mcp') {
                    $response.StatusCode = 404
                    continue
                }
                $version = [string]$request.Headers['MCP-Protocol-Version']
                $sessionId = [string]$request.Headers['MCP-Session-Id']
                if ($version -and $version -cnotin (Get-DotbridgeProtocolVersions)) { $response.StatusCode=400; continue }
                $session = $null
                if ($sessionId) {
                    if (-not $sessions.ContainsKey($sessionId)) { $response.StatusCode=404; continue }
                    $session = $sessions[$sessionId]
                    if ($session.expiresAt -le [DateTimeOffset]::UtcNow) { $sessions.Remove($sessionId); $response.StatusCode=404; continue }
                    if ($version -and $version -cne $session.connection.protocolVersion) { $response.StatusCode=400; continue }
                    $version = $session.connection.protocolVersion
                }
                if ($version -ceq '2025-11-25') {
                    # This local transport is not a browser-facing ingress or CORS host.
                    if ($request.Headers['Origin']) { $response.StatusCode=403; continue }
                    if ($request.HttpMethod -eq 'DELETE') {
                        if (-not $session) { $response.StatusCode=400; continue }
                        $sessions.Remove($sessionId); $response.StatusCode=204; continue
                    }
                    if ($request.HttpMethod -ne 'POST') { $response.StatusCode=405; continue }
                } elseif ($request.HttpMethod -ne 'POST') { $response.StatusCode=404; continue }
                if ($request.ContentLength64 -gt 1048576) {
                    $response.StatusCode = 413
                    continue
                }
                $buffered = [IO.MemoryStream]::new()
                $readTimeout = [Threading.CancellationTokenSource]::new([TimeSpan]::FromSeconds(30))
                $tooLarge = $false
                try {
                    $buffer = [byte[]]::new(16384)
                    do {
                        $count = $request.InputStream.ReadAsync($buffer,0,$buffer.Length,$readTimeout.Token).GetAwaiter().GetResult()
                        if ($buffered.Length+$count -gt 1048576) { $tooLarge=$true; break }
                        $buffered.Write($buffer,0,$count)
                    } while ($count -gt 0)
                    $body = [Text.Encoding]::UTF8.GetString($buffered.ToArray())
                } finally { $buffered.Dispose(); $readTimeout.Dispose() }
                if ($tooLarge) { $response.StatusCode=413; continue }
                try { $message = $body | ConvertFrom-Json -AsHashtable -Depth 50 }
                catch {
                    $payload = @{ jsonrpc = '2.0'; id = $null; error = @{ code = -32700; message = 'Parse error' } } | ConvertTo-Json -Depth 10 -Compress
                    $bytes = [System.Text.Encoding]::UTF8.GetBytes($payload)
                    $response.StatusCode = 200
                    $response.ContentType = 'application/json'
                    $response.OutputStream.Write($bytes, 0, $bytes.Length)
                    continue
                }
                $method = [string](Get-DotbridgeProperty $message 'method' '')
                $requested = [string](Get-DotbridgeProperty (Get-DotbridgeProperty $message 'params' @{}) 'protocolVersion' '')
                $standard = $version -ceq '2025-11-25' -or ($method -ceq 'initialize' -and $requested -ceq '2025-11-25')
                if ($standard) {
                    if ($request.Headers['Origin']) { $response.StatusCode=403; continue }
                    $accept = [string]$request.Headers['Accept']
                    if ($accept -notmatch '(?i)(?:^|,)\s*application/json(?:\s*;[^,]*)?(?:,|$)' -or
                        $accept -notmatch '(?i)(?:^|,)\s*text/event-stream(?:\s*;[^,]*)?(?:,|$)' -or
                        ([string]$request.ContentType).Split(';')[0].Trim() -ne 'application/json' -or
                        $message -isnot [Collections.IDictionary] -or
                        ($version -and $method -ceq 'initialize' -and $version -cne $requested)) { $response.StatusCode=400; continue }
                    if (-not $session) {
                        if ($method -cne 'initialize' -or $null -eq (Get-DotbridgeProperty $message 'id')) { $response.StatusCode=400; continue }
                        foreach ($key in @($sessions.Keys)) { if ($sessions[$key].expiresAt -le [DateTimeOffset]::UtcNow) { $sessions.Remove($key) } }
                        if ($sessions.Count -ge 128) { $response.StatusCode=503; continue }
                        $sessionId='mcp_'+[guid]::NewGuid().ToString('N')
                        $session=@{connection=(New-DotbridgeMcpConnection);expiresAt=[DateTimeOffset]::UtcNow.AddMinutes(30)}
                        $sessions[$sessionId]=$session
                    }
                    $mcpResponse = Invoke-DotbridgeConnectionMessage -Config $bridgeConfig -Message $message -Connection $session.connection -Principal 'local-http'
                    if (-not $session.connection.negotiated) {
                        # A failed initialize must not mint a usable legacy/session route.
                        $sessions.Remove($sessionId)
                        $response.Headers['MCP-Protocol-Version']='2025-11-25'
                    } else {
                        $response.Headers['MCP-Session-Id']=$sessionId
                        $response.Headers['MCP-Protocol-Version']=$session.connection.protocolVersion
                    }
                } else {
                    $mcpResponse = Invoke-DotbridgeMcpMessage -Config $bridgeConfig -Message $message -Principal 'local-http'
                    $response.Headers['MCP-Protocol-Version']='2026-07-28'
                }
                if ($null -eq $mcpResponse) {
                    $response.StatusCode = 202
                } else {
                    $payload = $mcpResponse | ConvertTo-Json -Depth 50 -Compress
                    $bytes = [System.Text.Encoding]::UTF8.GetBytes($payload)
                    $response.StatusCode = 200
                    $response.ContentType = 'application/json'
                    $response.OutputStream.Write($bytes, 0, $bytes.Length)
                }
            } catch {
                try { $response.StatusCode = 500 } catch { }
            } finally {
                try { $response.Close() } catch { }
            }
        }
    } finally {
        try { $listener.Stop() } catch { }
        try { $listener.Close() } catch { }
    }
}

if ($Transport -eq 'http') {
    Invoke-HttpTransport
} else {
    Invoke-StdioTransport
}

