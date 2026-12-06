# Optional native app-server seam; never starts/resumes a server or a turn.
# The caller explicitly selects its endpoint and opts into experimental queue reads.
function Get-CodexReadFlag {
    param($Route, [string]$Name)
    $value = Get-OpenCodeProperty $Route $Name $false
    if ($value -isnot [bool]) { throw "route.$Name must be a JSON boolean." }
    $value
}

function Invoke-CodexAppServerRequest {
    param(
        $Route,
        [ValidateSet('thread/read','thread/list','thread/items/list','thread/queue/list','thread/start')][string]$Method,
        [hashtable]$Parameters,
        [ValidateRange(1,120)][int]$TimeoutSeconds=30,
        [switch]$AllowCreate
    )
    if ($Method -eq 'thread/start' -and -not $AllowCreate) { throw 'Native session creation requires explicit -AllowCreate.' }
    $remote = [string](Get-OpenCodeProperty $Route 'remote' '')
    $tokenName = [string](Get-OpenCodeProperty $Route 'remoteAuthTokenEnv' '')
    $uri = Get-CodexRemoteUri $remote $tokenName
    $experimental = Get-CodexReadFlag $Route 'experimentalQueue'
    if ($Method -eq 'thread/queue/list' -and -not $experimental) { throw 'Native queue observation needs explicit route.experimentalQueue=true and a compatible app-server.' }
    $socket = [Net.WebSockets.ClientWebSocket]::new()
    $cancellation = [Threading.CancellationTokenSource]::new([TimeSpan]::FromSeconds($TimeoutSeconds))
    try {
        if ($tokenName) {
            $value = [Environment]::GetEnvironmentVariable($tokenName)
            if (-not $value) { $value = [Environment]::GetEnvironmentVariable($tokenName, 'User') }
            if (-not $value) { throw 'Configured Codex remote credential reference is unavailable.' }
            $socket.Options.SetRequestHeader('Authorization', "Bearer $value")
        }
        $null = $socket.ConnectAsync($uri, $cancellation.Token).GetAwaiter().GetResult()
        function Send-CodexFrame($Value) {
            $bytes = [Text.Encoding]::UTF8.GetBytes(($Value | ConvertTo-Json -Depth 80 -Compress))
            $null = $socket.SendAsync([ArraySegment[byte]]::new($bytes), [Net.WebSockets.WebSocketMessageType]::Text, $true, $cancellation.Token).GetAwaiter().GetResult()
        }
        function Read-CodexResult([int]$Id) {
            for ($count=0; $count -lt 512; $count++) {
                $stream = [IO.MemoryStream]::new()
                try {
                    do {
                        $buffer = [byte[]]::new(16384)
                        $frame = $socket.ReceiveAsync([ArraySegment[byte]]::new($buffer), $cancellation.Token).GetAwaiter().GetResult()
                        if ($frame.MessageType -eq [Net.WebSockets.WebSocketMessageType]::Close) { throw 'Codex closed the app-server connection before a result.' }
                        $stream.Write($buffer,0,$frame.Count)
                        if ($stream.Length -gt 5242880) { throw 'Codex app-server response exceeded the bounded read limit.' }
                    } while (-not $frame.EndOfMessage)
                    $message = [Text.Encoding]::UTF8.GetString($stream.ToArray()) | ConvertFrom-Json -AsHashtable -Depth 100 -DateKind String
                } finally { $stream.Dispose() }
                if ($message.ContainsKey('id') -and $message.id -eq $Id) {
                    if ($message.ContainsKey('error')) { throw "Codex app-server rejected the request (code $($message.error.code)); no retry or permission response was sent." }
                    return $message.result
                }
                if ($message.ContainsKey('method') -and $message.ContainsKey('id')) { throw 'Unexpected interactive request during native observation; no approval or answer was sent.' }
            }
            throw 'Codex app-server returned too many notifications before the selected result.'
        }
        Send-CodexFrame @{jsonrpc='2.0';id=1;method='initialize';params=@{clientInfo=@{name='oc-toolkit';version='0.2.0'};capabilities=@{experimentalApi=$experimental}}}
        $null = Read-CodexResult 1
        Send-CodexFrame @{jsonrpc='2.0';method='initialized'}
        Send-CodexFrame @{jsonrpc='2.0';id=2;method=$Method;params=$Parameters}
        Read-CodexResult 2
    } finally {
        $socket.Dispose()
        $cancellation.Dispose()
    }
}

function Get-CodexNativeMessages {
    param($Target, [ValidateRange(1,100)][int]$Limit=20, [int]$TimeoutSeconds=30)
    $history = Get-CodexReadFlag $Target.route 'nativeRead'
    $queue = Get-CodexReadFlag $Target.route 'experimentalQueue'
    if (-not $history -and -not $queue) { throw 'Native Codex receive requires explicit route.nativeRead or route.experimentalQueue and a compatible app-server.' }
    $info = Invoke-CodexAppServerRequest $Target.route 'thread/read' @{threadId=$Target.session;includeTurns=$false} $TimeoutSeconds
    if ([string]$info.thread.id -cne [string]$Target.session) { throw 'Codex returned a different native thread.' }
    $directory = [string](Get-OpenCodeProperty $Target.route 'directory' '')
    if ($directory -and $directory.Replace('\','/').TrimEnd('/') -cne ([string]$info.thread.cwd).Replace('\','/').TrimEnd('/')) {
        throw 'Codex thread does not match the configured native working directory.'
    }
    if ($history) {
        $items = Invoke-CodexAppServerRequest $Target.route 'thread/items/list' @{threadId=$Target.session;limit=$Limit;sortDirection='desc'} $TimeoutSeconds
        foreach ($entry in @($items.data)) {
            if ($entry.item.type -eq 'userMessage') { @{id=$entry.item.id;type='user';content=$entry.item.content;observedIn='native-codex-history'} }
        }
    }
    if ($queue) {
        $result = Invoke-CodexAppServerRequest $Target.route 'thread/queue/list' @{threadId=$Target.session;limit=$Limit} $TimeoutSeconds
        foreach ($entry in @($result.data)) {
            @{id=$entry.id;type='user';content=$entry.input;observedIn='native-codex-queue'}
        }
    }
}
