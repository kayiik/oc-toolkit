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
    while ($null -ne ($line = [Console]::In.ReadLine())) {
        if ([string]::IsNullOrWhiteSpace($line)) { continue }
        try {
            $message = $line | ConvertFrom-Json -AsHashtable -Depth 50
        } catch {
            Write-JsonLine @{ jsonrpc = '2.0'; id = $null; error = @{ code = -32700; message = 'Parse error' } }
            continue
        }
        $response = Invoke-DotbridgeMcpMessage -Config $bridgeConfig -Message $message -Principal 'local-stdio'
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
                if ($request.HttpMethod -ne 'POST' -or $request.Url.AbsolutePath -ne '/mcp') {
                    $response.StatusCode = 404
                    continue
                }
                if ($request.ContentLength64 -gt 1048576) {
                    $response.StatusCode = 413
                    continue
                }
                $reader = [System.IO.StreamReader]::new($request.InputStream, [System.Text.Encoding]::UTF8)
                try { $body = $reader.ReadToEnd() } finally { $reader.Dispose() }
                try { $message = $body | ConvertFrom-Json -AsHashtable -Depth 50 }
                catch {
                    $payload = @{ jsonrpc = '2.0'; id = $null; error = @{ code = -32700; message = 'Parse error' } } | ConvertTo-Json -Depth 10 -Compress
                    $bytes = [System.Text.Encoding]::UTF8.GetBytes($payload)
                    $response.StatusCode = 200
                    $response.ContentType = 'application/json'
                    $response.OutputStream.Write($bytes, 0, $bytes.Length)
                    continue
                }
                $mcpResponse = Invoke-DotbridgeMcpMessage -Config $bridgeConfig -Message $message -Principal 'local-http'
                if ($null -eq $mcpResponse) {
                    $response.StatusCode = 202
                } else {
                    $payload = $mcpResponse | ConvertTo-Json -Depth 50 -Compress
                    $bytes = [System.Text.Encoding]::UTF8.GetBytes($payload)
                    $response.StatusCode = 200
                    $response.ContentType = 'application/json'
                    $response.Headers['MCP-Protocol-Version'] = '2026-07-28'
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

