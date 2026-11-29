$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSScriptRoot
$modulePath = Join-Path $root 'mcp\Dotbridge.psm1'
Import-Module $modulePath -Force -DisableNameChecking
$serverPath = Join-Path $root 'mcp\server.ps1'
$mockOpenCodePath = Join-Path $PSScriptRoot 'mock-opencode.ps1'
$mockCallbackPath = Join-Path $PSScriptRoot 'mock-callback.ps1'
$pwsh = Join-Path $PSHOME 'pwsh.exe'
$sessionId = 'ses_fixtureprimary1234567890'
$decoySessionId = 'ses_decoy000000000000000000'
$mockDirectory = 'C:\mock\pinned'
$wrongDirectory = 'C:\mock\wrong'

$script:Passed = 0
$script:Failed = 0

function Assert-True {
    param([bool] $Condition, [string] $Name, [string] $Detail = '')
    if ($Condition) {
        $script:Passed++
        Write-Host "PASS $Name"
    } else {
        $script:Failed++
        Write-Host "FAIL $Name $Detail"
    }
}

function Get-FreePort {
    $listener = [System.Net.Sockets.TcpListener]::new([System.Net.IPAddress]::Loopback, 0)
    $listener.Start()
    try { return ([System.Net.IPEndPoint]$listener.LocalEndpoint).Port } finally { $listener.Stop() }
}

function Wait-Health {
    param([int] $Port)
    for ($i = 0; $i -lt 50; $i++) {
        try {
            $response = Invoke-WebRequest -Uri "http://127.0.0.1:$Port/health" -NoProxy -TimeoutSec 1 -SkipHttpErrorCheck
            if ([int]$response.StatusCode -eq 200) { return }
        } catch { }
        Start-Sleep -Milliseconds 100
    }
    throw "Mock did not become healthy on port $Port"
}

function Start-MockProcess {
    param([string] $Script, [string[]] $Arguments, [hashtable] $Environment)
    $psi = [System.Diagnostics.ProcessStartInfo]::new($pwsh)
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.ArgumentList.Add('-NoProfile')
    $psi.ArgumentList.Add('-File')
    $psi.ArgumentList.Add($Script)
    foreach ($argument in $Arguments) { $psi.ArgumentList.Add($argument) }
    foreach ($key in $Environment.Keys) { $psi.Environment[$key] = [string]$Environment[$key] }
    return [System.Diagnostics.Process]::Start($psi)
}

function Send-Mcp {
    param($Process, $Message)
    $json = $Message | ConvertTo-Json -Depth 40 -Compress
    $Process.StandardInput.WriteLine($json)
    $Process.StandardInput.Flush()
    $line = $Process.StandardOutput.ReadLine()
    if ([string]::IsNullOrWhiteSpace($line)) { throw 'MCP server returned no response.' }
    return ($line | ConvertFrom-Json -AsHashtable -Depth 40)
}

function Get-MockStats {
    param([int] $Port, [string] $Password)
    $basic = [Convert]::ToBase64String([System.Text.Encoding]::UTF8.GetBytes("opencode:$Password"))
    return Invoke-RestMethod -Uri "http://127.0.0.1:$Port/stats" -Headers @{ Authorization = "Basic $basic" } -NoProxy -TimeoutSec 3
}

function Add-MockMessage {
    param([int] $Port, [string] $Password, [string] $Text)
    $basic = [Convert]::ToBase64String([System.Text.Encoding]::UTF8.GetBytes("opencode:$Password"))
    $null = Invoke-RestMethod -Uri "http://127.0.0.1:$Port/test/message" -Method Post -Headers @{ Authorization = "Basic $basic" } -ContentType 'application/json' -Body (@{ text = $Text } | ConvertTo-Json -Compress) -NoProxy -TimeoutSec 3
}

$password = 'mock-password-' + [guid]::NewGuid().ToString('N')
$secretBytes = [byte[]]::new(32)
[System.Security.Cryptography.RandomNumberGenerator]::Fill($secretBytes)
$secret = 'whsec_' + [Convert]::ToBase64String($secretBytes)
$env:MCP_MOCK_PASSWORD = $password
$env:MCP_TEST_WEBHOOK_SECRET = $secret
$env:OPENCODE_SERVER_PASSWORD = $password

$temp = Join-Path $env:TEMP ('dotbridge-test-' + [guid]::NewGuid().ToString('N'))
$null = New-Item -ItemType Directory -Path $temp -Force
$openCodeProcess = $null
$callbackProcess = $null
$badCallbackProcess = $null
$failCallbackProcess = $null
$stdioProcess = $null

try {
    $openCodePort = Get-FreePort
    $callbackPort = Get-FreePort
    $badCallbackPort = Get-FreePort
    $failCallbackPort = Get-FreePort

    $openCodeProcess = Start-MockProcess -Script $mockOpenCodePath -Arguments @('-Port', [string]$openCodePort, '-Directory', $mockDirectory, '-SessionId', $sessionId, '-DecoySessionId', $decoySessionId) -Environment @{ MCP_MOCK_PASSWORD = $password }
    Wait-Health -Port $openCodePort
    $callbackProcess = Start-MockProcess -Script $mockCallbackPath -Arguments @('-Port', [string]$callbackPort) -Environment @{ MCP_TEST_WEBHOOK_SECRET = $secret }
    Wait-Health -Port $callbackPort
    $badCallbackProcess = Start-MockProcess -Script $mockCallbackPath -Arguments @('-Port', [string]$badCallbackPort, '-BadChallenge') -Environment @{ MCP_TEST_WEBHOOK_SECRET = $secret }
    Wait-Health -Port $badCallbackPort
    $failCallbackProcess = Start-MockProcess -Script $mockCallbackPath -Arguments @('-Port', [string]$failCallbackPort, '-FailFirst') -Environment @{ MCP_TEST_WEBHOOK_SECRET = $secret }
    Wait-Health -Port $failCallbackPort

    $configPath = Join-Path $temp 'config.json'
    $config = @{
        schemaVersion = 1
        opencode = @{ url = "http://127.0.0.1:$openCodePort"; username = 'opencode'; passwordEnv = 'MCP_MOCK_PASSWORD'; requestTimeoutSeconds = 2 }
        allowlist = @(@{ sessionId = $sessionId; directory = $mockDirectory; label = 'pinned'; role = 'coordinator' })
        events = @{
            enabled = $true
            stateDirectory = '.state'
            pollLimit = 50
            summaryMaxChars = 120
            retentionDays = 7
            callbackMode = 'mock'
            allowLoopbackCallbacks = $true
            defaultTtlSeconds = 3600
            maxTtlSeconds = 86400
            maxAttempts = 3
            deliveryTimeoutSeconds = 2
            verificationCacheSeconds = 600
        }
        policy = @{ maxHops = 2; maxTextChars = 2000; maxReadMessages = 20; maxReadChars = 500 }
    }
    $config | ConvertTo-Json -Depth 20 | Set-Content -LiteralPath $configPath -Encoding utf8NoBOM
    $bridge = Read-DotbridgeConfig -Path $configPath

    $badConfigPath = Join-Path $temp 'wrong-dir.json'
    $wrongConfig = $config.Clone()
    $wrongConfig.allowlist = @(@{ sessionId = $sessionId; directory = $wrongDirectory; label = 'wrong'; role = 'coordinator' })
    $wrongConfig.events = $config.events.Clone()
    $wrongConfig.opencode = $config.opencode.Clone()
    $wrongConfig.policy = $config.policy.Clone()
    $wrongConfig | ConvertTo-Json -Depth 20 | Set-Content -LiteralPath $badConfigPath -Encoding utf8NoBOM
    $wrongBridge = Read-DotbridgeConfig -Path $badConfigPath

    $httpsConfigPath = Join-Path $temp 'https.json'
    $httpsConfig = $config.Clone()
    $httpsConfig.allowlist = $config.allowlist
    $httpsConfig.opencode = $config.opencode
    $httpsConfig.policy = $config.policy
    $httpsConfig.events = $config.events.Clone()
    $httpsConfig.events.callbackMode = 'https'
    $httpsConfig | ConvertTo-Json -Depth 20 | Set-Content -LiteralPath $httpsConfigPath -Encoding utf8NoBOM
    $httpsBridge = Read-DotbridgeConfig -Path $httpsConfigPath
    $httpsUrlCheck = Test-DotbridgeCallbackUrl -Config $httpsBridge -Url 'https://example.com/callback'
    Assert-True ($httpsUrlCheck.ok -and $httpsUrlCheck.mode -eq 'https') 'HTTPS callback mode validates without network'
    $httpsPost = Invoke-DotbridgeHttpPost -Config $httpsBridge -Url 'https://127.0.0.1/callback' -Headers @{ 'webhook-id' = 'msg_test'; 'webhook-timestamp' = '1'; 'webhook-signature' = 'v1,test'; 'X-MCP-Subscription-Id' = 'sub_test' } -BodyBytes ([Text.Encoding]::UTF8.GetBytes('{}'))

    Assert-True (-not $httpsPost.ok -and $httpsPost.reason -eq 'non_public_callback_address') 'HTTPS helper rejects loopback without network'

    $stdioPsi = [System.Diagnostics.ProcessStartInfo]::new($pwsh)
    $stdioPsi.UseShellExecute = $false
    $stdioPsi.CreateNoWindow = $true
    $stdioPsi.RedirectStandardInput = $true
    $stdioPsi.RedirectStandardOutput = $true
    $stdioPsi.RedirectStandardError = $true
    $stdioPsi.ArgumentList.Add('-NoProfile')
    $stdioPsi.ArgumentList.Add('-File')
    $stdioPsi.ArgumentList.Add($serverPath)
    $stdioPsi.ArgumentList.Add('-Transport')
    $stdioPsi.ArgumentList.Add('stdio')
    $stdioPsi.ArgumentList.Add('-Config')
    $stdioPsi.ArgumentList.Add($configPath)
    $stdioPsi.Environment['MCP_MOCK_PASSWORD'] = $password
    $stdioProcess = [System.Diagnostics.Process]::Start($stdioPsi)

    $init = Send-Mcp -Process $stdioProcess -Message @{ jsonrpc = '2.0'; id = 1; method = 'initialize'; params = @{ protocolVersion = '2026-07-28'; capabilities = @{}; clientInfo = @{ name = 'test'; version = '1' } } }
    Assert-True ($init.result.protocolVersion -eq '2026-07-28') 'MCP initialize protocol'
    $discover = Send-Mcp -Process $stdioProcess -Message @{ jsonrpc = '2.0'; id = 2; method = 'server/discover'; params = @{} }
    Assert-True ($discover.result.resultType -eq 'complete' -and $discover.result.capabilities.events -ne $null) 'MCP server/discover advertises events'
    $tools = Send-Mcp -Process $stdioProcess -Message @{ jsonrpc = '2.0'; id = 3; method = 'tools/list'; params = @{} }
    $toolNames = @($tools.result.tools | ForEach-Object { [string]$_.name })
    Assert-True (($toolNames -contains 'sessions_list') -and ($toolNames -contains 'session_read') -and ($toolNames -contains 'session_send') -and ($toolNames -contains 'session_reconcile')) 'MCP tools/list'
    $eventList = Send-Mcp -Process $stdioProcess -Message @{ jsonrpc = '2.0'; id = 4; method = 'events/list'; params = @{} }
    $eventNames = @($eventList.result.events | ForEach-Object { [string]$_.name })
    Assert-True ($eventNames.Count -eq 3 -and $eventNames -contains 'session.completion' -and $eventNames -contains 'session.question' -and $eventNames -contains 'session.error') 'events/list'

    $listResult = Send-Mcp -Process $stdioProcess -Message @{ jsonrpc = '2.0'; id = 5; method = 'tools/call'; params = @{ name = 'sessions_list'; arguments = @{} } }
    $listed = @($listResult.result.structuredContent.sessions)
    Assert-True ($listed.Count -eq 1 -and $listed[0].sessionId -eq $sessionId) 'sessions_list returns only pinned session'
    $listedIds = @($listed | ForEach-Object { [string]$_.sessionId })
    Assert-True (-not ($listedIds -contains $decoySessionId) -and -not ($listedIds -contains 'ses_child_mock')) 'sessions_list excludes decoy and child'
    $prefixedBridge = $bridge.Clone()
    $prefixedBridge.opencode = $bridge.opencode.Clone()
    $prefixedBridge.opencode.url += '/api'
    $prefixedSession = Assert-DotbridgeSession -Config $prefixedBridge -SessionId $sessionId
    Assert-True ($prefixedSession.session.id -eq $sessionId) 'an explicit /api base is normalized once without a v1 fallback'

    $readResult = Send-Mcp -Process $stdioProcess -Message @{ jsonrpc = '2.0'; id = 6; method = 'tools/call'; params = @{ name = 'session_read'; arguments = @{ sessionId = $sessionId; limit = 10 } } }
    Assert-True ($readResult.result.structuredContent.count -ge 3 -and [int]$readResult.result.structuredContent.skippedOutbound -eq 1) 'session_read bounded read'
    Assert-True (-not ($readResult.result.structuredContent.messages.text -join ' ').Contains('must not be forwarded')) 'session_read skips outbound marker'

    $sendResult = Send-Mcp -Process $stdioProcess -Message @{ jsonrpc = '2.0'; id = 7; method = 'tools/call'; params = @{ name = 'session_send'; arguments = @{ sessionId = $sessionId; text = 'hello pinned session'; idempotencyKey = 'idem-hello-0001' } } }
    Assert-True ($sendResult.result.structuredContent.state -eq 'accepted') 'session_send accepted'
    $stats1 = Get-MockStats -Port $openCodePort -Password $password
    Assert-True ([int]$stats1.sends -eq 1) 'session_send made one request'
    $dupResult = Send-Mcp -Process $stdioProcess -Message @{ jsonrpc = '2.0'; id = 8; method = 'tools/call'; params = @{ name = 'session_send'; arguments = @{ sessionId = $sessionId; text = 'hello pinned session'; idempotencyKey = 'idem-hello-0001' } } }
    $stats2 = Get-MockStats -Port $openCodePort -Password $password
    Assert-True ([bool]$dupResult.result.structuredContent.deduplicated -and [int]$stats2.sends -eq 1) 'duplicate send is idempotent'

    $missingResult = Send-Mcp -Process $stdioProcess -Message @{ jsonrpc = '2.0'; id = 9; method = 'tools/call'; params = @{ name = 'session_send'; arguments = @{ sessionId = $decoySessionId; text = 'not allowed'; idempotencyKey = 'idem-decoy-0001' } } }
    Assert-True ([bool]$missingResult.result.isError) 'non-allowlisted session rejected'
    $wrongRejected = $false
    try { $null = Assert-DotbridgeSession -Config $wrongBridge -SessionId $sessionId } catch { $wrongRejected = (Get-DotbridgeExceptionCode -Exception $_.Exception) -eq 'session_not_found' }
    Assert-True $wrongRejected 'wrong directory rejected'
    $stats3 = Get-MockStats -Port $openCodePort -Password $password
    Assert-True ([int]$stats3.sends -eq 1) 'rejections did not reach transport'

    $unknownResult = Send-Mcp -Process $stdioProcess -Message @{ jsonrpc = '2.0'; id = 11; method = 'tools/call'; params = @{ name = 'session_send'; arguments = @{ sessionId = $sessionId; text = 'fail-before-store'; idempotencyKey = 'idem-unknown-0001' } } }
    Assert-True ($unknownResult.result.structuredContent.state -eq 'unknown') 'transport error becomes unknown'
    $unknownDup = Send-Mcp -Process $stdioProcess -Message @{ jsonrpc = '2.0'; id = 12; method = 'tools/call'; params = @{ name = 'session_send'; arguments = @{ sessionId = $sessionId; text = 'fail-before-store'; idempotencyKey = 'idem-unknown-0001' } } }
    $stats4 = Get-MockStats -Port $openCodePort -Password $password
    Assert-True ($unknownDup.result.structuredContent.state -eq 'unknown' -and [int]$stats4.sends -eq 2) 'unknown send is not retried blindly'
    $notObserved = Reconcile-DotbridgeMessage -Config $bridge -SessionId $sessionId -IdempotencyKey 'idem-unknown-0001'
    $stillUnknown = Send-DotbridgeMessage -Config $bridge -SessionId $sessionId -Text 'fail-before-store' -IdempotencyKey 'idem-unknown-0001'
    $notObservedStats = Get-MockStats -Port $openCodePort -Password $password
    Assert-True ($notObserved.state -eq 'not-observed' -and $stillUnknown.state -eq 'unknown' -and $notObservedStats.sends -eq $stats4.sends) 'not-observed reconciliation never authorizes another POST'
    $unknownPath = Get-DotbridgeDispatchPath -Config $bridge -RequestId $stillUnknown.requestId
    $unknownRecord = Read-DotbridgeJson $unknownPath
    $unknownRecord.state = 'unrecognized-fixture-state'
    Write-DotbridgeJson $unknownPath $unknownRecord
    $invalidStateRejected = $false
    try { $null = Send-DotbridgeMessage -Config $bridge -SessionId $sessionId -Text 'fail-before-store' -IdempotencyKey 'idem-unknown-0001' }
    catch { $invalidStateRejected = (Get-DotbridgeExceptionCode $_.Exception) -eq 'dispatch_state_invalid' }
    $unknownRecord.state = 'unknown'
    Write-DotbridgeJson $unknownPath $unknownRecord
    $invalidStateStats = Get-MockStats -Port $openCodePort -Password $password
    Assert-True ($invalidStateRejected -and $invalidStateStats.sends -eq $stats4.sends) 'an unrecognized durable state fails closed without a replacement POST'

    $reconciledResult = Send-Mcp -Process $stdioProcess -Message @{ jsonrpc = '2.0'; id = 13; method = 'tools/call'; params = @{ name = 'session_send'; arguments = @{ sessionId = $sessionId; text = 'fail-after-store'; idempotencyKey = 'idem-reconcile-0001' } } }
    Assert-True ($reconciledResult.result.structuredContent.state -eq 'accepted-reconciled') 'marker reconciliation after transport error'
    $stats5 = Get-MockStats -Port $openCodePort -Password $password
    $reconciledDup = Send-Mcp -Process $stdioProcess -Message @{ jsonrpc = '2.0'; id = 14; method = 'tools/call'; params = @{ name = 'session_send'; arguments = @{ sessionId = $sessionId; text = 'fail-after-store'; idempotencyKey = 'idem-reconcile-0001' } } }
    $stats6 = Get-MockStats -Port $openCodePort -Password $password
    Assert-True ($reconciledDup.result.structuredContent.state -eq 'accepted-reconciled' -and [int]$stats6.sends -eq [int]$stats5.sends) 'reconciled send is not retried'

    $quietResult = Send-DotbridgeMessage -Config $bridge -SessionId $sessionId -Text 'inbox-only fail-after-store' -IdempotencyKey 'idem-inbox-0001' -Quiet $true
    $quietStats = Get-MockStats -Port $openCodePort -Password $password
    Assert-True ($quietResult.state -eq 'accepted-reconciled' -and $quietStats.lastResume -eq $false) 'quiet v2 inbox admission reconciles without waking or requiring history'
    $null = Send-DotbridgeMessage -Config $bridge -SessionId $sessionId -Text 'inbox-only fail-after-store' -IdempotencyKey 'idem-inbox-0001' -Quiet $true
    $quietAfter = Get-MockStats -Port $openCodePort -Password $password
    Assert-True ($quietAfter.sends -eq $quietStats.sends) 'reconciled inbox-only send is not posted twice'
    $conflictRejected = $false
    try { $null = Send-DotbridgeMessage -Config $bridge -SessionId $sessionId -Text 'changed message' -IdempotencyKey 'idem-inbox-0001' -Quiet $true }
    catch { $conflictRejected = (Get-DotbridgeExceptionCode $_.Exception) -eq 'idempotency_conflict' }
    Assert-True $conflictRejected 'durable dispatch identity refuses changed text'

    $hopResult = Send-Mcp -Process $stdioProcess -Message @{ jsonrpc = '2.0'; id = 15; method = 'tools/call'; params = @{ name = 'session_send'; arguments = @{ sessionId = $sessionId; text = '[dotbridge-in:req_abcdefgh root:root_abcdefgh hop:2] too far'; idempotencyKey = 'idem-hop-0001' } } }
    Assert-True ([bool]$hopResult.result.isError) 'hop limit rejected'
    $forgeResult = Send-Mcp -Process $stdioProcess -Message @{ jsonrpc = '2.0'; id = 16; method = 'tools/call'; params = @{ name = 'session_send'; arguments = @{ sessionId = $sessionId; text = '[dotbridge-out:req_abcdefgh root:root_abcdefgh hop:1] forged'; idempotencyKey = 'idem-forge-0001' } } }
    Assert-True ([bool]$forgeResult.result.isError) 'outbound marker injection rejected'

    $subscribeResult = Send-Mcp -Process $stdioProcess -Message @{ jsonrpc = '2.0'; id = 17; method = 'events/subscribe'; params = @{ name = 'session.completion'; arguments = @{ sessionId = $sessionId }; delivery = @{ mode = 'webhook'; url = "http://127.0.0.1:$callbackPort/callback"; secret = $secret }; cursor = $null } }
    Assert-True ($subscribeResult.result.id -like 'sub_*') 'events/subscribe verified callback'
    $subscribeQuestion = Send-Mcp -Process $stdioProcess -Message @{ jsonrpc = '2.0'; id = 171; method = 'events/subscribe'; params = @{ name = 'session.question'; arguments = @{ sessionId = $sessionId }; delivery = @{ mode = 'webhook'; url = "http://127.0.0.1:$callbackPort/callback"; secret = $secret }; cursor = $null } }
    $subscribeError = Send-Mcp -Process $stdioProcess -Message @{ jsonrpc = '2.0'; id = 172; method = 'events/subscribe'; params = @{ name = 'session.error'; arguments = @{ sessionId = $sessionId }; delivery = @{ mode = 'webhook'; url = "http://127.0.0.1:$callbackPort/callback"; secret = $secret }; cursor = $null } }
    Assert-True ($subscribeQuestion.result.id -like 'sub_*' -and $subscribeError.result.id -like 'sub_*') 'question and error subscriptions verified'
    $callbackStats1 = Invoke-RestMethod -Uri "http://127.0.0.1:$callbackPort/stats" -NoProxy -TimeoutSec 3
    Assert-True ([int]$callbackStats1.verifications -eq 3 -and [int]$callbackStats1.events -eq 0) 'callback verification only'
    $subscribeAgain = Send-Mcp -Process $stdioProcess -Message @{ jsonrpc = '2.0'; id = 18; method = 'events/subscribe'; params = @{ name = 'session.completion'; arguments = @{ sessionId = $sessionId }; delivery = @{ mode = 'webhook'; url = "http://127.0.0.1:$callbackPort/callback"; secret = $secret }; cursor = $null } }
    $callbackStats2 = Invoke-RestMethod -Uri "http://127.0.0.1:$callbackPort/stats" -NoProxy -TimeoutSec 3
    Assert-True ($subscribeAgain.result.id -eq $subscribeResult.result.id -and [int]$callbackStats2.verifications -eq 3) 'subscription refresh is idempotent'

    $badSubscribe = Send-Mcp -Process $stdioProcess -Message @{ jsonrpc = '2.0'; id = 19; method = 'events/subscribe'; params = @{ name = 'session.completion'; arguments = @{ sessionId = $sessionId }; delivery = @{ mode = 'webhook'; url = "http://127.0.0.1:$badCallbackPort/callback"; secret = $secret }; cursor = $null } }
    Assert-True ([int]$badSubscribe.error.code -eq -32015 -and $badSubscribe.error.data.detail.reason -eq 'challenge_failed') 'callback verification failure is classified'
    $nonLoopback = Send-Mcp -Process $stdioProcess -Message @{ jsonrpc = '2.0'; id = 20; method = 'events/subscribe'; params = @{ name = 'session.completion'; arguments = @{ sessionId = $sessionId }; delivery = @{ mode = 'webhook'; url = 'https://example.com/callback'; secret = $secret }; cursor = $null } }
    Assert-True ([int]$nonLoopback.error.code -eq -32015) 'non-loopback callback rejected without network access'

    $poll1 = Invoke-DotbridgePoll -Config $bridge
    Assert-True ([int]$poll1.created -eq 4) 'poll created four selected events'
    $delivery1 = Invoke-DotbridgeDelivery -Config $bridge
    Assert-True ([int]$delivery1.delivered -eq 4) 'mock callback received four signed events'
    $callbackStats3 = Invoke-RestMethod -Uri "http://127.0.0.1:$callbackPort/stats" -NoProxy -TimeoutSec 3
    Assert-True ([int]$callbackStats3.events -eq 4 -and [bool]$callbackStats3.lastSignatureValid) 'callback signatures verified'
    $kinds = @($callbackStats3.eventsData | ForEach-Object { [string]$_.data.kind })
    Assert-True (($kinds -contains 'completion') -and ($kinds -contains 'question') -and ($kinds -contains 'error')) 'completion/question/error forwarded'
    $toolRoundEvents = @($callbackStats3.eventsData | Where-Object { [string]$_.data.messageId -eq 'msg_tool_round' })
    Assert-True ($toolRoundEvents.Count -eq 0) 'intermediate tool round did not emit completion'
    $outboundEvents = @($callbackStats3.eventsData | Where-Object { [string]$_.data.messageId -eq 'msg_outbound' })
    Assert-True ($outboundEvents.Count -eq 0) 'injected outbound marker did not emit an event'
    $questionEvent = @($callbackStats3.eventsData | Where-Object { [string]$_.data.kind -eq 'question' })[0]
    Assert-True ($questionEvent.data.summary.Length -le 123 -and -not ($questionEvent.data.PSObject.Properties.Name -contains 'granted') -and -not ($questionEvent.data.PSObject.Properties.Name -contains 'approved')) 'question event is bounded and non-approving'
    $poll2 = Invoke-DotbridgePoll -Config $bridge
    $delivery2 = Invoke-DotbridgeDelivery -Config $bridge
    $callbackStats4 = Invoke-RestMethod -Uri "http://127.0.0.1:$callbackPort/stats" -NoProxy -TimeoutSec 3
    Assert-True ([int]$poll2.created -eq 0 -and [int]$delivery2.delivered -eq 0 -and [int]$callbackStats4.events -eq 4) 'duplicate events are suppressed'

    $storeRaw = Get-Content -LiteralPath (Join-Path $temp '.state\subscriptions.json') -Raw
    Assert-True (-not $storeRaw.Contains('whsec_') -and $storeRaw.Contains('secretProtected')) 'subscription secret is protected at rest'

    $unsubscribe = Send-Mcp -Process $stdioProcess -Message @{ jsonrpc = '2.0'; id = 21; method = 'events/unsubscribe'; params = @{ name = 'session.completion'; arguments = @{ sessionId = $sessionId }; delivery = @{ mode = 'webhook'; url = "http://127.0.0.1:$callbackPort/callback"; secret = $secret } } }
    Add-MockMessage -Port $openCodePort -Password $password -Text 'After unsubscribe completion'
    $poll3 = Invoke-DotbridgePoll -Config $bridge
    $delivery3 = Invoke-DotbridgeDelivery -Config $bridge
    $callbackStats5 = Invoke-RestMethod -Uri "http://127.0.0.1:$callbackPort/stats" -NoProxy -TimeoutSec 3
    Assert-True ([int]$poll3.created -eq 0 -and [int]$delivery3.delivered -eq 0 -and [int]$callbackStats5.events -eq 4) 'unsubscribe stops delivery'

    $failSubscribe = Send-Mcp -Process $stdioProcess -Message @{ jsonrpc = '2.0'; id = 22; method = 'events/subscribe'; params = @{ name = 'session.completion'; arguments = @{ sessionId = $sessionId }; delivery = @{ mode = 'webhook'; url = "http://127.0.0.1:$failCallbackPort/callback"; secret = $secret }; cursor = $null } }
    Add-MockMessage -Port $openCodePort -Password $password -Text 'Retry completion'
    $poll4 = Invoke-DotbridgePoll -Config $bridge
    $delivery4 = Invoke-DotbridgeDelivery -Config $bridge
    $callbackStats6 = Invoke-RestMethod -Uri "http://127.0.0.1:$failCallbackPort/stats" -NoProxy -TimeoutSec 3
    Assert-True ([int]$poll4.created -eq 1 -and [int]$delivery4.retried -eq 1 -and [int]$callbackStats6.events -eq 0) 'failed callback is retried'
    $delivery5 = Invoke-DotbridgeDelivery -Config $bridge -IgnoreSchedule
    $callbackStats7 = Invoke-RestMethod -Uri "http://127.0.0.1:$failCallbackPort/stats" -NoProxy -TimeoutSec 3
    Assert-True ([int]$delivery5.delivered -eq 1 -and [int]$callbackStats7.events -eq 1) 'retry uses the same event id'

    $notify = & $pwsh -NoProfile -File (Join-Path $root 'mcp\notify.ps1') -Config $configPath -Once
    Assert-True ($null -ne ($notify | ConvertFrom-Json)) 'notify.ps1 one-shot local roundtrip'

    Write-Host ""
    Write-Host "MCP bridge tests: $script:Passed passed, $script:Failed failed"
    if ($script:Failed -gt 0) { exit 1 }
} finally {
    foreach ($process in @($stdioProcess, $openCodeProcess, $callbackProcess, $badCallbackProcess, $failCallbackProcess)) {
        if ($null -ne $process -and -not $process.HasExited) {
            try { $process.Kill($true); $null = $process.WaitForExit(3000) } catch { }
        }
    }
    if (Test-Path -LiteralPath $temp) { Remove-Item -LiteralPath $temp -Recurse -Force -ErrorAction SilentlyContinue }
}
