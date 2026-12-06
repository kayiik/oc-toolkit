# OpenBot 0.81.3 native Team HTTP thread operations. No Local scripts fallback.
function Test-OpenBotThreadAddress {
    param($Target)
    ([string](Get-OpenCodeProperty $Target.route 'kind' '') -ceq 'thread') -and
        ([string](Get-OpenCodeProperty $Target.route 'transport' '') -ceq 'team-http')
}

function Get-OpenBotTeamConnection {
    param($Target)
    if (-not (Test-OpenBotThreadAddress $Target)) { throw 'An explicit native Team HTTP thread address is required.' }
    foreach ($name in $Target.route.Keys) {
        if ($name -notin @('kind','transport','server','serverId','agentId','threadId','sessionFile')) {
            throw 'Unsupported OpenBot thread route field. Use the native encrypted session reference, not inline credentials.'
        }
    }
    foreach ($value in @($Target.session, $Target.route.serverId, $Target.route.agentId, $Target.route.threadId)) {
        if ([string]$value -cnotmatch '^[A-Za-z0-9][A-Za-z0-9._:-]{0,255}$') {
            throw 'Exact native server, agent, task and provider-thread IDs are required.'
        }
    }
    $origin = $null
    if (-not [uri]::TryCreate([string]$Target.route.server, [UriKind]::Absolute, [ref]$origin) -or
        $origin.UserInfo -or $origin.Query -or $origin.Fragment -or $origin.AbsolutePath -ne '/' -or
        ($origin.Scheme -ne 'https' -and -not ($origin.Scheme -eq 'http' -and $origin.Host -ceq '127.0.0.1'))) {
        throw 'A credential-free HTTPS origin (or literal 127.0.0.1 HTTP test origin) is required.'
    }
    $file = [string]$Target.route.sessionFile
    if (-not [IO.Path]::IsPathFullyQualified($file) -or -not [IO.File]::Exists($file) -or
        ([IO.FileInfo]$file).Length -gt 65536) { throw 'The native encrypted session file is unavailable or invalid.' }
    try { $saved = [IO.File]::ReadAllText($file) | ConvertFrom-Json -AsHashtable -Depth 10 -DateKind String }
    catch { throw 'The native session file could not be decoded; no sign-in or credential export was attempted.' }
    try {
        $savedOrigin = [uri][string]$saved.endpoint
        $expires = [DateTimeOffset]::Parse([string]$saved.expires_at)
        $valid = $savedOrigin.AbsoluteUri -ceq $origin.AbsoluteUri -and
            [string]$saved.server_id -ceq [string]$Target.route.serverId -and $expires -gt [DateTimeOffset]::UtcNow
    } catch { $valid = $false }
    if (-not $valid) { throw 'The native session origin, server identity or expiry does not match this exact address.' }
    try {
        $secure = ConvertTo-SecureString ([string]$saved.token_dpapi) -ErrorAction Stop
        $token = [PSCredential]::new('session', $secure).GetNetworkCredential().Password
    } catch { throw 'The native session cannot be unlocked by this OS user. No credential transfer or login was attempted.' }
    if ([string]::IsNullOrWhiteSpace($token)) { throw 'The native session credential is empty.' }
    @{ server = $origin.GetLeftPart([UriPartial]::Authority); token = $token }
}

function Invoke-OpenBotTeamHttp {
    param($Connection, [string]$Path, $Body, [int]$ExpectedStatus = 200,
        [ValidateRange(1,120)][int]$TimeoutSeconds = 30)
    if ($Path -notin @('/v1/identity','/v1/agent-tasks/list','/v1/agent-tasks/read','/v1/agent-tasks/send')) {
        throw 'This connector only supports native identity and pinned thread list/read/send.'
    }
    $handler = [Net.Http.HttpClientHandler]::new()
    $handler.AllowAutoRedirect = $false; $handler.UseProxy = $false
    $client = [Net.Http.HttpClient]::new($handler)
    $cancel = [Threading.CancellationTokenSource]::new([TimeSpan]::FromSeconds($TimeoutSeconds))
    $request = [Net.Http.HttpRequestMessage]::new($(if ($Path -ceq '/v1/identity') { 'GET' } else { 'POST' }), $Connection.server + $Path)
    $response = $null; $stream = $null; $buffered = [IO.MemoryStream]::new()
    try {
        try { $request.Headers.Authorization = [Net.Http.Headers.AuthenticationHeaderValue]::new('Bearer', $Connection.token) }
        catch { throw 'The native session credential cannot be used as an authorization header; its value was withheld.' }
        $null = $request.Headers.TryAddWithoutValidation('OpenBot-Protocol-Version', '9')
        $null = $request.Headers.TryAddWithoutValidation('OpenBot-App-Version', '0.81.3')
        $null = $request.Headers.TryAddWithoutValidation('OpenBot-Capabilities', 'agent-tasks-v1,message-client-id-v1,agent-threads-v1')
        if ($null -ne $Body) {
            $request.Content = [Net.Http.StringContent]::new(($Body | ConvertTo-Json -Depth 20 -Compress), [Text.Encoding]::UTF8, 'application/json')
        }
        try { $response = $client.SendAsync($request, [Net.Http.HttpCompletionOption]::ResponseHeadersRead, $cancel.Token).GetAwaiter().GetResult() }
        catch { throw 'The selected native OpenBot thread service did not respond. No retry was made.' }
        if ([int]$response.StatusCode -ne $ExpectedStatus) {
            throw "OpenBot native thread service returned HTTP $([int]$response.StatusCode). No redirect, response-body disclosure or retry was performed."
        }
        if ($response.Content.Headers.ContentType.MediaType -ne 'application/json') { throw 'OpenBot native thread service returned non-JSON content.' }
        $stream = $response.Content.ReadAsStreamAsync($cancel.Token).GetAwaiter().GetResult()
        $buffer = [byte[]]::new(16384)
        do {
            $count = $stream.ReadAsync($buffer, 0, $buffer.Length, $cancel.Token).GetAwaiter().GetResult()
            if ($buffered.Length + $count -gt 1048576) { throw 'OpenBot native thread response exceeded the bounded read limit.' }
            $buffered.Write($buffer, 0, $count)
        } while ($count -gt 0)
        try { [Text.Encoding]::UTF8.GetString($buffered.ToArray()) | ConvertFrom-Json -AsHashtable -Depth 50 -DateKind String }
        catch { throw 'OpenBot native thread service returned invalid JSON.' }
    } finally {
        if ($stream) { $stream.Dispose() }; if ($response) { $response.Dispose() }
        $buffered.Dispose(); $request.Dispose(); $client.Dispose(); $cancel.Dispose()
    }
}

function Invoke-OpenBotThreadRequest {
    param($Target, [ValidateSet('list','read','send')][string]$Operation, $Body,
        [ValidateRange(1,120)][int]$TimeoutSeconds = 30)
    $connection = Get-OpenBotTeamConnection $Target
    try {
        $identity = Invoke-OpenBotTeamHttp $connection '/v1/identity' $null -TimeoutSeconds $TimeoutSeconds
        if ([string](Get-OpenCodeProperty $identity 'serverId' '') -cne [string]$Target.route.serverId) {
            throw 'The live native OpenBot server identity does not match the pinned thread address.'
        }
        $payload = @{ agentId = [string]$Target.route.agentId }
        if ($Operation -ne 'list') { $payload.taskId = [string]$Target.session }
        if ($Operation -eq 'send') {
            $payload.text = [string]$Body.text
            $payload.clientMessageId = [string]$Body.clientMessageId
        }
        Invoke-OpenBotTeamHttp $connection "/v1/agent-tasks/$Operation" $payload `
            -ExpectedStatus $(if ($Operation -eq 'send') { 202 } else { 200 }) -TimeoutSeconds $TimeoutSeconds
    } finally { $connection.token = $null }
}

function Get-OpenBotTeamThread {
    param($Target, [int]$TimeoutSeconds = 30)
    $snapshot = Invoke-OpenBotThreadRequest $Target list -TimeoutSeconds $TimeoutSeconds
    if ([string](Get-OpenCodeProperty $snapshot 'agentId' '') -cne [string]$Target.route.agentId) {
        throw 'Native thread listing does not match the pinned agent.'
    }
    $matches = @((Get-OpenCodeProperty $snapshot 'tasks' @()) | Where-Object { [string]$_.id -ceq [string]$Target.session })
    if ($matches.Count -ne 1 -or [string]$matches[0].agentId -cne [string]$Target.route.agentId -or
        [string]$matches[0].threadId -cne [string]$Target.route.threadId) {
        throw 'No unique native task/provider-thread binding matches this exact agent address.'
    }
    $matches[0]
}

function Read-OpenBotTeamThread {
    param($Target, [int]$TimeoutSeconds = 30)
    $thread = Get-OpenBotTeamThread $Target $TimeoutSeconds
    $conversation = Invoke-OpenBotThreadRequest $Target read -TimeoutSeconds $TimeoutSeconds
    if ([string](Get-OpenCodeProperty $conversation 'agentId' '') -cne [string]$Target.route.agentId -or
        [string](Get-OpenCodeProperty $conversation 'threadId' '') -cne [string]$Target.route.threadId -or
        $conversation -isnot [Collections.IDictionary] -or -not $conversation.Contains('messages') -or
        $conversation.messages -isnot [array]) {
        throw 'The native conversation does not match the pinned agent/provider thread.'
    }
    @{ thread = $thread; conversation = $conversation }
}

function Submit-OpenBotThreadMessage {
    param($Target, [string]$Text, [string]$NativeKey, [int]$TimeoutSeconds = 30)
    $null = Get-OpenBotTeamThread $Target $TimeoutSeconds
    $receipt = Invoke-OpenBotThreadRequest $Target send @{ text = $Text; clientMessageId = $NativeKey } $TimeoutSeconds
    $deliveries = @((Get-OpenCodeProperty $receipt 'deliveries' @()) | Where-Object {
        [string](Get-OpenCodeProperty $_ 'recipientAgentId' '') -ceq [string]$Target.route.agentId
    })
    $messageId = [string](Get-OpenCodeProperty $receipt 'messageId' '')
    if (-not $messageId -or $deliveries.Count -ne 1 -or -not [string]$deliveries[0].id) {
        throw 'Native thread admission did not identify the exact recipient and delivery. Preserve the unknown receipt; do not resend.'
    }
    @{ messageId = $messageId; deliveryId = [string]$deliveries[0].id
        agentId = [string]$Target.route.agentId; taskId = [string]$Target.session; threadId = [string]$Target.route.threadId }
}
