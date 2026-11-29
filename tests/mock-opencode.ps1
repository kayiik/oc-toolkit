param(
    [int]$Port,
    [string]$Directory,
    [string]$SessionId,
    [string]$DecoySessionId
)

$ErrorActionPreference = 'Stop'
$password = [Environment]::GetEnvironmentVariable('MCP_MOCK_PASSWORD')
if ([string]::IsNullOrEmpty($password)) { throw 'MCP_MOCK_PASSWORD is required.' }
$expectedAuth = 'Basic ' + [Convert]::ToBase64String([System.Text.Encoding]::UTF8.GetBytes("opencode:$password"))

function Send-Json {
    param($Response, [int]$Status, $Value)
    $json = if ($null -eq $Value) { '' } else { ConvertTo-Json -InputObject $Value -Depth 30 -Compress }
    $bytes = [System.Text.Encoding]::UTF8.GetBytes($json)
    $Response.StatusCode = $Status
    if ($json) {
        $Response.ContentType = 'application/json'
        $Response.OutputStream.Write($bytes, 0, $bytes.Length)
    }
}

function Read-Body {
    param($Request)
    $reader = [System.IO.StreamReader]::new($Request.InputStream, [System.Text.Encoding]::UTF8)
    try { return $reader.ReadToEnd() } finally { $reader.Dispose() }
}

function Get-QueryValue {
    param($Request, [string] $Name)
    $query = [string]$Request.Url.Query
    if ($query.StartsWith('?')) { $query = $query.Substring(1) }
    foreach ($pair in $query.Split('&')) {
        if (-not $pair) { continue }
        $parts = $pair.Split('=', 2)
        if ([uri]::UnescapeDataString($parts[0]) -eq $Name) {
            if ($parts.Count -eq 2) { return [uri]::UnescapeDataString($parts[1]) }
            return ''
        }
    }
    return $null
}

$messages = @(
    @{
        info = @{
            id = 'msg_complete'
            role = 'assistant'
            finish = 'stop'
            time = @{ created = 1; completed = 2 }
        }
        parts = @(@{ type = 'text'; text = 'Completed bounded task.' })
    }
    @{
        info = @{
            id = 'msg_error'
            role = 'assistant'
            finish = 'error'
            time = @{ created = 2 }
            error = @{ name = 'ProviderError' }
        }
        parts = @(@{ type = 'text'; text = 'Provider failed.' })
    }
    @{
        info = @{
            id = 'msg_question'
            role = 'assistant'
            time = @{ created = 3 }
        }
        parts = @(@{ type = 'tool'; tool = 'question'; state = @{ status = 'pending'; input = @{ question = 'Proceed with the bounded task?' } } })
    }
    @{
        info = @{
            id = 'msg_long'
            role = 'assistant'
            finish = 'stop'
            time = @{ created = 4; completed = 5 }
        }
        parts = @(@{ type = 'text'; text = ('x' * 5000) })
    }
    @{
        info = @{
            id = 'msg_tool_round'
            role = 'assistant'
            finish = 'tool-calls'
            time = @{ created = 5 }
        }
        parts = @(@{ type = 'tool'; tool = 'bash'; state = @{ status = 'running'; input = @{ command = 'bounded' } } })
    }
    @{
        info = @{
            id = 'msg_outbound'
            role = 'assistant'
            finish = 'stop'
            time = @{ created = 6; completed = 7 }
        }
        parts = @(@{ type = 'text'; text = '[dotbridge-out:req_test12345678 root:root_test12345678 hop:1] must not be forwarded' })
    }
    @{
        info = @{
            id = 'msg_user'
            role = 'user'
            time = @{ created = 6 }
        }
        parts = @(@{ type = 'text'; text = 'User prompt' })
    }
)

$stats = @{ sends = 0; lastText = ''; lastDirectory = ''; testMessages = 0; lastResume = $null }
$inbox = @()

function ConvertTo-NativeMessage($Message) {
    $result = @{ id = $Message.info.id; type = $Message.info.role; time = $Message.info.time }
    foreach ($field in @('finish','error')) { if ($Message.info.ContainsKey($field)) { $result[$field] = $Message.info[$field] } }
    if ($result.type -eq 'user') { $result.text = ($Message.parts | Where-Object type -eq 'text' | ForEach-Object text) -join "`n" }
    else {
        $result.content = @($Message.parts | ForEach-Object {
            if ($_.type -eq 'tool') { @{ type = 'tool'; name = $_.tool; state = $_.state; time = @{ created = $Message.info.time.created } } }
            else { $_ }
        })
    }
    $result
}

$listener = [System.Net.HttpListener]::new()
$listener.Prefixes.Add("http://127.0.0.1:$Port/")
$listener.Start()
[Console]::Error.WriteLine("mock-openCode listening on 127.0.0.1:$Port")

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
            if ($request.Url.AbsolutePath -eq '/shutdown') {
                Send-Json -Response $response -Status 200 -Value @{ ok = $true }
                $listener.Stop()
                break
            }
            if ([string]$request.Headers['Authorization'] -ne $expectedAuth) {
                Send-Json -Response $response -Status 401 -Value $null
                continue
            }
            if ($request.Url.AbsolutePath -eq '/stats') {
                Send-Json -Response $response -Status 200 -Value @{
                    sends = $stats.sends
                    lastText = $stats.lastText
                    lastDirectory = $stats.lastDirectory
                    messageCount = $messages.Count
                    testMessages = $stats.testMessages
                    lastResume = $stats.lastResume
                }
                continue
            }
            if ($request.Url.AbsolutePath -eq '/test/message' -and $request.HttpMethod -eq 'POST') {
                $body = Read-Body -Request $request | ConvertFrom-Json -AsHashtable -Depth 20
                $text = [string]$body.text
                $stats.testMessages++
                $messages += @{ info = @{ id = "msg_test_$($stats.testMessages)"; role = 'assistant'; finish = 'stop'; time = @{ created = 100 + $stats.testMessages; completed = 101 + $stats.testMessages } }; parts = @(@{ type = 'text'; text = $text }) }
                Send-Json -Response $response -Status 200 -Value @{ ok = $true; id = "msg_test_$($stats.testMessages)" }
                continue
            }
            # No v1 or paginated-list escape hatch: adapters must use the exact
            # v2 route and the location returned by the authenticated server.
            if (-not $request.Url.AbsolutePath.StartsWith('/api/session/')) {
                Send-Json -Response $response -Status 404 -Value $null
                continue
            }
            $segments = @($request.Url.AbsolutePath.Substring(4).Trim('/').Split('/'))
            $requestDirectory = Get-QueryValue -Request $request -Name 'directory'
            if ($segments.Count -eq 2 -and $request.HttpMethod -eq 'GET') {
                $id = [uri]::UnescapeDataString($segments[1])
                if ([string]$requestDirectory -ne $Directory -or $id -notin @($SessionId, $DecoySessionId, 'ses_child_mock')) {
                    Send-Json $response 404 $null
                } else {
                    $session = @{ id = $id; location = @{ directory = $Directory }; title = 'Pinned mock session'; time = @{ updated = 1000 } }
                    if ($id -eq 'ses_child_mock') { $session.parentID = $SessionId }
                    Send-Json $response 200 @{ data = $session }
                }
                continue
            }
            if ($segments.Count -eq 3 -and $segments[2] -eq 'inbox' -and $request.HttpMethod -eq 'GET') {
                Send-Json $response 200 @{ data = @($inbox) }
                continue
            }
            if ($segments.Count -ge 3 -and $segments[0] -eq 'session' -and $segments[2] -eq 'message') {
                $sessionId = [uri]::UnescapeDataString($segments[1])
                $requestDirectory = Get-QueryValue -Request $request -Name 'directory'
                if ([string]$requestDirectory -ne $Directory -or ($sessionId -ne $SessionId -and $sessionId -ne $DecoySessionId)) {
                    Send-Json -Response $response -Status 404 -Value $null
                } else {
                    Send-Json -Response $response -Status 200 -Value @{ data = @($messages | ForEach-Object { ConvertTo-NativeMessage $_ }); cursor = @{} }
                }
                continue
            }
            if ($segments.Count -ge 3 -and $segments[0] -eq 'session' -and $segments[2] -eq 'prompt' -and $request.HttpMethod -eq 'POST') {
                $sessionId = [uri]::UnescapeDataString($segments[1])
                $requestDirectory = Get-QueryValue -Request $request -Name 'directory'
                if ($sessionId -ne $SessionId -or [string]$requestDirectory -ne $Directory) {
                    Send-Json -Response $response -Status 404 -Value $null
                    continue
                }
                $body = Read-Body -Request $request | ConvertFrom-Json -AsHashtable -Depth 30
                if ($body.ContainsKey('parts') -or $body.ContainsKey('noReply') -or $body.resume -isnot [bool] -or $body.delivery -ne 'queue') {
                    Send-Json $response 400 $null
                    continue
                }
                $text = [string]$body.text
                $stats.sends++
                $stats.lastResume = $body.resume
                $stats.lastText = $text
                $stats.lastDirectory = [string]$requestDirectory
                if ($text.Contains('fail-before-store')) {
                    Send-Json -Response $response -Status 503 -Value $null
                    continue
                }
                $inputRecord = @{ id = "msg_send_$($stats.sends)"; type = 'user'; payload = @{ text = $text }; delivery = 'queue' }
                if ($text.Contains('inbox-only') -or -not $body.resume) { $inbox += $inputRecord }
                else { $messages += @{ info = @{ id = "msg_send_$($stats.sends)"; role = 'user'; time = @{ created = 200 + $stats.sends } }; parts = @(@{ type = 'text'; text = $text }) } }
                if ($text.Contains('fail-after-store')) {
                    Send-Json -Response $response -Status 503 -Value $null
                    continue
                }
                Send-Json -Response $response -Status 200 -Value @{ data = $inputRecord }
                continue
            }
            Send-Json -Response $response -Status 404 -Value $null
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

