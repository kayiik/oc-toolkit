# OpenBot 0.81.3 Local scripts API only. No retired remote Team HTTP transport.
# Native credentials are read at request time from the explicitly selected store.
function Test-OpenBotLocalAddress {
    param($Target)
    $kind = [string](Get-OpenCodeProperty $Target.route 'kind' 'agent')
    $transport = [string](Get-OpenCodeProperty $Target.route 'transport' '')
    $kind -ceq 'agent' -and $transport -ceq 'local-scripts'
}

function Get-OpenBotServiceStore {
    param($Route)
    $directory = [string](Get-OpenCodeProperty $Route 'automationDir' '')
    if (-not $directory -or -not [IO.Path]::IsPathFullyQualified($directory)) {
        throw 'OpenBot requires an explicit absolute route.automationDir; no live default is selected.'
    }
    foreach ($name in $Route.Keys) {
        if ($name -notin @('automationDir','kind','transport')) { throw 'Unsupported OpenBot route field; use native store references, not credentials or an invented server URL.' }
    }
    $urlFile = Join-Path $directory 'url'
    $tokenFile = Join-Path $directory 'token'
    foreach ($file in @($urlFile,$tokenFile)) {
        if (-not [IO.File]::Exists($file) -or ([IO.FileInfo]::new($file)).Length -gt 65536) {
            throw 'The selected OpenBot native automation store is unavailable or invalid. No setting was changed.'
        }
    }
    $url = [IO.File]::ReadAllText($urlFile).Trim()
    if ($url -cnotmatch '^http://127\.0\.0\.1:([1-9][0-9]{0,4})/?$' -or [int]$Matches[1] -gt 65535) {
        throw 'OpenBot Local scripts requires its literal HTTP 127.0.0.1 origin with a port; no remote endpoint or redirect is allowed.'
    }
    $token = [IO.File]::ReadAllText($tokenFile).Trim()
    if (-not $token -or $token -match '[\r\n]') { throw 'The selected OpenBot native credential is unavailable or invalid.' }
    @{url=$url.TrimEnd('/');token=$token}
}

function Invoke-OpenBotServiceRequest {
    param(
        $Target,
        [ValidateSet('agents','send','delivery')][string]$Operation,
        $Body,
        [string]$DeliveryId,
        [ValidateRange(1,120)][int]$TimeoutSeconds=30
    )
    if (-not (Test-OpenBotLocalAddress $Target)) { throw 'This adapter only supports explicitly configured Local scripts agent destinations, not channels, threads or remote Team HTTP.' }
    if ($Target.session -cnotmatch '^[A-Za-z0-9][A-Za-z0-9._:-]{0,255}$') { throw 'An exact native OpenBot agent ID is required.' }
    if ($Operation -eq 'delivery' -and $DeliveryId -cnotmatch '^[A-Za-z0-9][A-Za-z0-9._:-]{0,255}$') { throw 'An exact native delivery ID is required.' }
    $store = Get-OpenBotServiceStore $Target.route
    $agent = [uri]::EscapeDataString($Target.session)
    $suffix = switch ($Operation) {
        'agents' { '/v1/agents' }
        'send' { "/v1/agents/$agent/messages" }
        'delivery' { "/v1/agents/$agent/deliveries/$([uri]::EscapeDataString($DeliveryId))" }
    }
    $handler = [Net.Http.HttpClientHandler]::new()
    $handler.AllowAutoRedirect=$false; $handler.UseProxy=$false
    $client = [Net.Http.HttpClient]::new($handler)
    $cancellation = [Threading.CancellationTokenSource]::new([TimeSpan]::FromSeconds($TimeoutSeconds))
    $request = [Net.Http.HttpRequestMessage]::new($(if($Operation -eq 'send'){'POST'}else{'GET'}), $store.url+$suffix)
    $response = $null; $stream = $null; $buffered = [IO.MemoryStream]::new()
    try {
        $request.Headers.Authorization=[Net.Http.Headers.AuthenticationHeaderValue]::new('Bearer',$store.token)
        if ($null -ne $Body) { $request.Content=[Net.Http.StringContent]::new(($Body|ConvertTo-Json -Depth 20 -Compress),[Text.Encoding]::UTF8,'application/json') }
        try {
            $response=$client.SendAsync($request,[Net.Http.HttpCompletionOption]::ResponseHeadersRead,$cancellation.Token).GetAwaiter().GetResult()
        } catch { throw 'The explicitly selected OpenBot local service did not respond. Admission is unconfirmed; no retry was made.' }
        $expected=if($Operation -eq 'send'){202}else{200}
        if ([int]$response.StatusCode -ne $expected) {
            throw "OpenBot local service returned HTTP $([int]$response.StatusCode). No redirect, response-body disclosure or retry was performed."
        }
        if ($response.Content.Headers.ContentType.MediaType -ne 'application/json') { throw 'OpenBot local service returned non-JSON content.' }
        $stream=$response.Content.ReadAsStreamAsync($cancellation.Token).GetAwaiter().GetResult()
        $buffer=[byte[]]::new(16384)
        do {
            $count=$stream.ReadAsync($buffer,0,$buffer.Length,$cancellation.Token).GetAwaiter().GetResult()
            if ($buffered.Length+$count -gt 1048576) { throw 'OpenBot local service response exceeded the bounded read limit.' }
            $buffered.Write($buffer,0,$count)
        } while ($count -gt 0)
        try { $value=[Text.Encoding]::UTF8.GetString($buffered.ToArray())|ConvertFrom-Json -AsHashtable -Depth 40 -DateKind String }
        catch { throw 'OpenBot local service returned invalid JSON.' }
        $value
    } finally {
        if ($stream) { $stream.Dispose() }; if ($response) { $response.Dispose() }
        $buffered.Dispose(); $request.Dispose(); $client.Dispose(); $cancellation.Dispose()
        $store.token=$null
    }
}

function Get-OpenBotServiceAgent {
    param($Target,[int]$TimeoutSeconds=30)
    $agents=@(Invoke-OpenBotServiceRequest $Target 'agents' -TimeoutSeconds $TimeoutSeconds)
    $exact=@($agents|Where-Object { [string](Get-OpenCodeProperty $_ 'id' '') -ceq $Target.session })
    if ($exact.Count -ne 1) { throw 'No unique exact native agent is enabled in the selected OpenBot local service. Names are not destination IDs.' }
    $exact[0]
}

function Submit-OpenBotServiceMessage {
    param($Target,[string]$Text,[string]$MessageId,[int]$TimeoutSeconds=30)
    if ($Text.Length -gt 262144) { throw 'OpenBot relay input exceeds the bounded text limit.' }
    if ($MessageId -cnotmatch '^[A-Za-z0-9][A-Za-z0-9._-]{0,127}$') { throw 'A stable native OpenBot message key is required.' }
    $receipt=Invoke-OpenBotServiceRequest $Target 'send' @{text=$Text;clientMessageId=$MessageId} -TimeoutSeconds $TimeoutSeconds
    $deliveries=@((Get-OpenCodeProperty $receipt 'deliveries' @())|Where-Object { [string](Get-OpenCodeProperty $_ 'recipientAgentId' '') -ceq $Target.session })
    $nativeMessage=[string](Get-OpenCodeProperty $receipt 'messageId' '')
    if (-not $nativeMessage -or $deliveries.Count -ne 1 -or
        [string](Get-OpenCodeProperty $deliveries[0] 'id' '') -cnotmatch '^[A-Za-z0-9][A-Za-z0-9._:-]{0,255}$' -or
        [string](Get-OpenCodeProperty $deliveries[0] 'status' '') -notin @('queued','starting','running','completed','failed','interrupted','cancelled')) {
        throw 'OpenBot admission response did not identify the selected agent and delivery. Preserve the unknown receipt; do not resend.'
    }
    @{messageId=$nativeMessage;deliveryId=[string]$deliveries[0].id;status=[string]$deliveries[0].status}
}

function Get-OpenBotServiceDelivery {
    param($Target,[string]$DeliveryId,[int]$TimeoutSeconds=30)
    $delivery=Invoke-OpenBotServiceRequest $Target 'delivery' -DeliveryId $DeliveryId -TimeoutSeconds $TimeoutSeconds
    if ([string](Get-OpenCodeProperty $delivery 'id' '') -cne $DeliveryId -or
        [string](Get-OpenCodeProperty $delivery 'status' '') -notin @('queued','starting','running','completed','failed','interrupted','cancelled')) {
        throw 'OpenBot returned no matching native delivery/status.'
    }
    $delivery
}
