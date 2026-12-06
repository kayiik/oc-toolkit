[CmdletBinding()]
param([string]$RustBinary)
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$repo = Split-Path -Parent $PSScriptRoot
$relay = Join-Path $repo 'bin/relay.ps1'
$temp = Join-Path ([IO.Path]::GetTempPath()) ('opencode/toolkit-openbot-thread-' + [guid]::NewGuid().ToString('N'))
$store = Join-Path $temp 'native-store'
$state = Join-Path $temp 'state'
$sessionFile = Join-Path $temp 'session.json'
$process = $null; $url = $null; $passed = 0
function Check([bool]$Condition, [string]$Name) { if (-not $Condition) { throw "FAIL: $Name" }; $script:passed++; "PASS $Name" }
function Relay([string]$Action, [hashtable]$Parameters = @{}) { & $relay $Action -StateHome $state @Parameters | ConvertFrom-Json -AsHashtable -Depth 50 }
function Address([string]$Task = 'one') {
    @{ tool = 'openbot'; session = "task-$Task"; route = @{
        kind = 'thread'; transport = 'team-http'; server = $url; serverId = 'server-one'
        agentId = 'agent-one'; threadId = "thread-$Task"; sessionFile = $sessionFile
    } }
}
function Api([string]$Path, $Body = $null) {
    $args = @{ Uri = "$url/test/$Path"; NoProxy = $true; TimeoutSec = 3 }
    if ($null -ne $Body) { $args.Method = 'POST'; $args.ContentType = 'application/json'; $args.Body = $Body | ConvertTo-Json -Depth 20 }
    Invoke-RestMethod @args
}
function Refused($Address, [string]$Id) {
    try { $null = Relay send @{ AddressJson = ($Address | ConvertTo-Json -Depth 20 -Compress); MessageId = $Id; Text = 'Never fall back to main chat.' }; $false }
    catch { $true }
}
try {
    $start = [Diagnostics.ProcessStartInfo]::new((Get-Command node).Source)
    $start.UseShellExecute = $false; $start.CreateNoWindow = $true
    $start.RedirectStandardOutput = $true; $start.RedirectStandardError = $true
    foreach ($arg in @((Join-Path $PSScriptRoot 'mock-openbot-team.mjs'), $store)) { $start.ArgumentList.Add($arg) }
    $process = [Diagnostics.Process]::Start($start)
    $ready = $process.StandardOutput.ReadLineAsync()
    if (-not $ready.Wait(10000)) { throw 'Native-thread fixture did not become ready.' }
    $url = ($ready.Result | ConvertFrom-Json).url
    $token = [IO.File]::ReadAllText((Join-Path $store 'token'))
    $saved = @{
        endpoint = $url; server_id = 'server-one'; expires_at = [DateTimeOffset]::UtcNow.AddHours(1).ToString('o')
        token_dpapi = ConvertFrom-SecureString (ConvertTo-SecureString $token -AsPlainText -Force)
    }
    [IO.File]::WriteAllText($sessionFile, ($saved | ConvertTo-Json))
    $one = Address
    $two = Address two
    $null = Relay announce @{ AddressJson = ($one | ConvertTo-Json -Depth 20 -Compress); Label = 'thread-one' }
    $null = Relay announce @{ AddressJson = ($two | ConvertTo-Json -Depth 20 -Compress); Label = 'thread-two' }
    $sent = Relay send @{ To = 'thread-one'; From = 'thread-two'; MessageId = 'thread-question'; CorrelationId = 'thread-root'; Text = 'Native-thread fixture question.' }
    Check ($sent.state -eq 'accepted' -and $sent.nativeReference.taskId -eq 'task-one' -and
        $sent.nativeReference.threadId -eq 'thread-one') 'send pins native agent, task and provider-thread IDs'
    $report = Api report
    $wire = @($report.requests | Where-Object path -eq '/v1/agent-tasks/send')[0].body
    Check ($wire.taskId -ceq 'task-one' -and $wire.agentId -ceq 'agent-one' -and
        $wire.clientMessageId -ceq $sent.nativeKey -and $wire.text.Contains('correlation-id: thread-root')) 'native send reuses collision-safe toolkit idempotency and correlation'
    $again = Relay send @{ To = 'thread-one'; From = 'thread-two'; MessageId = 'thread-question'; CorrelationId = 'thread-root'; Text = 'Native-thread fixture question.' }
    Check ($again.repeated -and (Api report).sends -eq 1) 'same toolkit key does not repeat native thread admission'
    $incoming = @(Relay receive @{ To = 'thread-one' })
    Check ($incoming.Count -eq 1 -and $incoming[0].observedIn -eq 'native-thread' -and
        $incoming[0].replyTo.session -eq 'task-two') 'receive imports only the selected native thread and saves its carried return address'
    Check ($incoming[0].nativeReference -ceq $sent.nativeReference.deliveryId -and
        $sent.nativeReference.messageId -cne $sent.nativeReference.deliveryId) 'native delivery ID maps to the persisted user message, not the separate admission message ID'
    $reply = Relay reply @{ ReceiptPath = $incoming[0].receipt; From = 'thread-one'; MessageId = 'thread-answer'; Text = 'Generated-text fixture, not a model claim.' }
    Check ($reply.state -eq 'accepted' -and $reply.target.session -eq 'task-two' -and
        $reply.inReplyTo -eq 'thread-question' -and $reply.correlationId -eq 'thread-root') 'reply returns to the exact saved native thread with root correlation'
    $read = Relay read @{ To = 'thread-two' }
    Check ($read.conversation.threadId -eq 'thread-two' -and
        $read.conversation.messages[0].text.Contains('[relay:thread-answer]')) 'read returns the matching native conversation, not a delivery-status substitute'
    Check ($read.conversation.messages[0].text.Contains('in-reply-to: thread-question') -and
        $read.conversation.messages[0].text.Contains('correlation-id: thread-root')) 'the actual native reply envelope preserves both the request link and root correlation'
    $unicode = ([string][char]0x201c) + 'caf' + [char]0xe9 + [char]0x201d + ' ' + [char]0x2014 + ' native text'
    $null = Api seed @{ taskId = 'task-one'; messages = @(@{
        id = 'unicode-native'; author = 'user'; itemType = 'message'; text = $unicode
    }) }
    $rawRead = (& $relay read -StateHome $state -To thread-one -Limit 20) -join "`n"
    Check (-not [regex]::IsMatch($rawRead, '[^\x00-\x7f]')) 'structured CLI JSON is ASCII-safe under legacy Windows console encodings'
    $decodedUnicode = $rawRead | ConvertFrom-Json -AsHashtable -Depth 50
    Check ($decodedUnicode.conversation.messages[0].text -ceq $unicode) 'Unicode quotes and accents round-trip without corrupting JSON or native text'
    $null = Api seed @{ taskId = 'task-one'; messages = @(@{
        id = 'agent-output'; author = 'agent'; itemType = 'message'
        text = "[relay:not-a-user-input]`n`nAssistant text must not become a received toolkit message."
    }) }
    Check (@(Relay receive @{ To = 'thread-one' }).Count -eq 0) 'assistant text is never relabeled as an incoming native user envelope'
    $before = (Api report).sends
    $bad = Address; $bad.route.threadId = 'another-thread'
    Check (Refused $bad 'bad-provider-thread') 'wrong provider-thread binding is refused before submission'
    $bad = Address; $bad.route.agentId = 'another-agent'
    Check (Refused $bad 'bad-agent') 'wrong native agent cannot silently redirect a task'
    $bad = Address; $bad.route.serverId = 'another-server'
    Check (Refused $bad 'bad-server-id') 'saved native server identity must match the address'
    $bad = Address; $bad.route.server = 'https://example.invalid'
    Check (Refused $bad 'bad-origin') 'session credential cannot be forwarded to a different origin'
    $bad = Address; $bad.route.token = 'not-an-inline-credential'
    Check (Refused $bad 'bad-inline-token') 'inline credential fields are refused'
    foreach ($origin in @('http://example.invalid:123','https://example.invalid/path','https://example.invalid/?token=fixture','https://user:fixture@example.invalid/')) {
        $bad = Address; $bad.route.server = $origin
        Check (Refused $bad ('invalid-origin-' + [guid]::NewGuid().ToString('N'))) 'unsafe native origin is refused without exporting the session credential'
    }
    $null = Api mode @{ mode = 'identity' }
    Check (Refused (Address) 'bad-live-identity') 'live server identity is checked before native thread operations'
    $null = Api mode @{ mode = 'read-binding' }
    $refused = $false
    try { $null = Relay receive @{ To = 'thread-one' } } catch { $refused = $true }
    Check $refused 'mismatched native conversation identity is not imported as an incoming receipt'
    $null = Api mode @{ mode = '' }
    Check ((Api report).sends -eq $before) 'all identity and route refusals cause no native message submission'
    foreach ($mode in @('drop','redirect','rejected','recipient')) {
        $null = Api mode @{ mode = $mode }
        $count = (Api report).sends
        $first = Relay send @{ To = 'thread-one'; MessageId = "unknown-$mode"; Text = 'One bounded native attempt.' }
        $repeat = Relay send @{ To = 'thread-one'; MessageId = "unknown-$mode"; Text = 'One bounded native attempt.' }
        Check ($first.state -eq 'unknown' -and $repeat.repeated -and (Api report).sends -eq $count + 1) "$mode retains an uncertain receipt without resubmission"
    }
    Check ((Api report).redirects -eq 0) 'native session bearer never follows redirects'
    $all = @(Get-ChildItem (Join-Path $state 'messages') -Filter '*.json' | ForEach-Object { [IO.File]::ReadAllText($_.FullName) }) -join "`n"
    Check (-not $all.Contains($token)) 'credentials and potentially secret-bearing error bodies stay out of receipts'
    $null = Api mode @{ mode = '' }
    if ($RustBinary) {
        $beforeRelay=$env:OC_TOOLKIT_LEGACY_RELAY
        try {
            $env:OC_TOOLKIT_LEGACY_RELAY=Join-Path $state 'must-not-run.ps1'
            $count=(Api report).sends
            $params=@('send','--state',$state,'--to','thread-one','--from','thread-two','--id','rust-team-note','--root','rust-team-root','--text','Cross-caller notice.')
            $throughRust=& $RustBinary @params | ConvertFrom-Json
            $throughRelay=Relay send @{To='thread-one';From='thread-two';MessageId='rust-team-note';CorrelationId='rust-team-root';Text='Cross-caller notice.'}
            Check ($throughRust.state -eq 'accepted' -and $throughRelay.repeated -and $throughRust.nativeReference.deliveryId -ceq $throughRelay.nativeReference.deliveryId -and (Api report).sends -eq $count+1) 'Rust DPAPI/native HTTP adapter sends once without legacy delegation; legacy caller reads the same receipt'
            $null=Api mode @{mode='drop'}
            $params=@('send','--state',$state,'--to','thread-one','--id','rust-team-drop','--text','One uncertain submission.')
            $unknown=& $RustBinary @params | ConvertFrom-Json
            $again=& $RustBinary @params | ConvertFrom-Json
            Check ($unknown.state -ceq 'unknown' -and $again.repeated -and (Api report).sends -eq $count+2) 'one retained-provider attempt survives ambiguous admission, without retry or second adapter'
        } finally { $env:OC_TOOLKIT_LEGACY_RELAY=$beforeRelay;$null=Api mode @{mode=''} }
    }
    $saved.expires_at = [DateTimeOffset]::UtcNow.AddHours(-1).ToString('o')
    [IO.File]::WriteAllText($sessionFile, ($saved | ConvertTo-Json))
    Check (Refused (Address) 'expired-native-session') 'expired native sessions are not refreshed or used implicitly'
    # Positive remote-origin regression at the transport seam: no DNS, TLS,
    # external service or shared trust-store changes are used by this fixture.
    & {
        . (Join-Path $repo 'bin/opencode-session.ps1')
        . (Join-Path $repo 'bin/openbot-team.ps1')
        $remote = Address
        $remote.route.server = 'https://native-thread.example.invalid:9443'
        $remote.route.sessionFile = Join-Path $temp 'remote-fixture-session.json'
        $remoteSaved = $saved.Clone()
        $remoteSaved.endpoint = $remote.route.server
        $remoteSaved.expires_at = [DateTimeOffset]::UtcNow.AddHours(1).ToString('o')
        [IO.File]::WriteAllText($remote.route.sessionFile, ($remoteSaved | ConvertTo-Json))
        $calls = [Collections.Generic.List[object]]::new()
        $failure = ''
        function Invoke-OpenBotTeamHttp {
            param($Connection, [string]$Path, $Body, [int]$ExpectedStatus = 200, [int]$TimeoutSeconds = 30)
            $calls.Add(@{ server = $Connection.server; path = $Path; body = $Body; expected = $ExpectedStatus })
            switch ($Path) {
                '/v1/identity' {
                    @{ serverId = $(if ($failure -eq 'identity') { 'wrong-server' } else { 'server-one' }) }
                }
                '/v1/agent-tasks/list' {
                    @{ agentId = 'agent-one'; tasks = @(@{ id = 'task-one'; agentId = 'agent-one'; threadId = 'thread-one' }) }
                }
                '/v1/agent-tasks/send' {
                    if ($failure -eq 'send') { throw 'Synthetic remote transport unavailable; no retry.' }
                    @{ messageId = 'remote-admission'; deliveries = @(@{ id = 'remote-delivery'; recipientAgentId = 'agent-one' }) }
                }
                default { throw 'Unexpected fixture operation.' }
            }
        }
        $localSends = (Api report).sends
        $native = Submit-OpenBotThreadMessage $remote 'Remote fixture body.' 'remote-fixture-key' 3
        Check ($calls.Count -eq 4 -and
            @($calls | Where-Object server -CNE $remote.route.server).Count -eq 0 -and
            $native.deliveryId -ceq 'remote-delivery') 'configured HTTPS host and nondefault port reach every native operation without local fallback'
        $remoteWire = @($calls | Where-Object path -CEQ '/v1/agent-tasks/send')[0]
        Check ($remoteWire.expected -eq 202 -and $remoteWire.body.agentId -ceq 'agent-one' -and
            $remoteWire.body.taskId -ceq 'task-one' -and $remoteWire.body.clientMessageId -ceq 'remote-fixture-key' -and
            $remoteWire.body.text -ceq 'Remote fixture body.' -and
            @($remoteWire.body.Keys | Where-Object { $_ -notin @('agentId','taskId','clientMessageId','text') }).Count -eq 0
        ) 'configured remote send preserves exact destination and idempotency without model or provider overrides'
        $calls.Clear(); $failure = 'identity'; $refused = $false
        try { $null = Submit-OpenBotThreadMessage $remote 'Must not send.' 'remote-identity-key' 3 } catch { $refused = $true }
        Check ($refused -and $calls.Count -eq 1 -and (Api report).sends -eq $localSends
        ) 'configured remote identity failure stops before submission and never falls back to the local server'
        $calls.Clear(); $failure = 'send'; $refused = $false
        try { $null = Submit-OpenBotThreadMessage $remote 'One bounded attempt.' 'remote-failure-key' 3 } catch { $refused = $true }
        Check ($refused -and @($calls | Where-Object path -CEQ '/v1/agent-tasks/send').Count -eq 1 -and
            @($calls | Where-Object server -CNE $remote.route.server).Count -eq 0 -and (Api report).sends -eq $localSends
        ) 'configured remote transport failure makes one attempt with no retry, fallback or local message'
    }
    "OpenBot native-thread fixtures: $passed passed (synthetic HTTP/store; no live account, agent or model)"
} finally {
    if ($url) { try { $null = Api stop @{} } catch {} }
    if ($process) { if (-not $process.WaitForExit(3000)) { $process.Kill($true) }; $process.Dispose() }
    if (Test-Path -LiteralPath $temp) { Remove-Item -LiteralPath $temp -Recurse -Force }
}
