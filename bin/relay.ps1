[CmdletBinding()]
param(
    [Parameter(Position=0)]
    [ValidateSet('help','announce','list','find','forget','resolve','send','reply','receive','reconcile','delivery','read','inbox','status','discover','create','attach','resume','interrupt','delete-session','capabilities')]
    [string]$Action = 'help',
    [string]$StateHome,
    [string]$To,
    [string]$AddressFile,
    [string]$AddressJson,
    [string]$Tool,
    [string]$Session,
    [string]$Server,
    [string]$Directory,
    [string]$Username = 'opencode',
    [string]$PasswordEnv = 'OPENCODE_SERVER_PASSWORD',
    [string]$Label,
    [string]$Project,
    [string]$Notes,
    [string]$Query,
    [string]$From,
    [string]$ReplyTo,
    [string]$ReplyAddressFile,
    [string]$ReplyAddressJson,
    [string]$Text,
    [string]$TextFile,
    [string]$Context,
    [string]$MessageId,
    [string]$InReplyTo,
    [string]$CorrelationId,
    [string]$ReceiptPath,
    [ValidateSet('active','context')][string]$Delivery = 'active',
    [switch]$Wake,
    [ValidateRange(1,100)][int]$Limit = 20,
    [ValidateRange(1,120)][int]$TimeoutSeconds = 30,
    [string]$Title,
    [string]$RequestId,
    [switch]$Yes
)
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'opencode-session.ps1')
. (Join-Path $PSScriptRoot 'codex-queue.ps1')
. (Join-Path $PSScriptRoot 'codex-session.ps1')
. (Join-Path $PSScriptRoot 'openbot-service.ps1')
. (Join-Path $PSScriptRoot 'openbot-team.ps1')
. (Join-Path $PSScriptRoot 'relay-envelope.ps1')
if (-not $StateHome) { $StateHome = $env:COORDINATION_HOME }
if (-not $StateHome) {
    $base = [Environment]::GetFolderPath('LocalApplicationData')
    if (-not $base) { $base = Join-Path ([Environment]::GetFolderPath('UserProfile')) '.local/share' }
    $StateHome = Join-Path $base 'coordination-toolkit/state'
}
$StateHome = [IO.Path]::GetFullPath($StateHome)
$registryPath = Join-Path $StateHome 'participants.json'

function Field($Object, [string]$Name, $Default = $null) {
    if ($null -eq $Object) { return $Default }
    if ($Object -is [Collections.IDictionary]) {
        if ($Object.Contains($Name)) { return $Object[$Name] }
    } elseif ($Object.PSObject.Properties[$Name]) { return $Object.$Name }
    $Default
}
function Write-RelayJson([string]$Path, $Value) {
    [IO.Directory]::CreateDirectory((Split-Path -Parent $Path)) | Out-Null
    $temp = "$Path.$([guid]::NewGuid().ToString('N')).tmp"
    [IO.File]::WriteAllText($temp, (ConvertTo-Json -InputObject $Value -Depth 50), [Text.UTF8Encoding]::new($false))
    [IO.File]::Move($temp, $Path, $true)
}
function Read-RelayJson([string]$Path) {
    Get-Content -Raw -Encoding UTF8 -LiteralPath $Path | ConvertFrom-Json -AsHashtable -Depth 50 -DateKind String
}
function Output($Value) { ConvertTo-Json -InputObject $Value -Depth 50 -EscapeHandling EscapeNonAscii }
function Registry {
    if (Test-Path -LiteralPath $registryPath) { @(Read-RelayJson $registryPath) }
}
function Matches([string]$Selector) {
    @(Registry | Where-Object {
        [string]$_.id -ceq $Selector -or [string](Field $_ 'label' '') -ceq $Selector -or [string]$_.address.session -ceq $Selector
    })
}
function Select-Participant([string]$Selector) {
    $matches = @(Matches $Selector)
    if ($matches.Count -eq 0) { throw "No participant '$Selector'. Use list/find, or supply an explicit address." }
    if ($matches.Count -ne 1) { throw "Ambiguous participant '$Selector'. Choose one of these IDs: $($matches.id -join ', ')." }
    $matches[0]
}
function Address($Value) {
    $toolName = [string](Field $Value 'tool' '')
    $nativeId = [string](Field $Value 'session' '')
    if (-not $toolName.Trim() -or -not $nativeId.Trim()) { throw 'An address needs tool and session.' }
    $route = Field $Value 'route' @{}
    if ($route -isnot [Collections.IDictionary]) { throw 'Address route must be an object.' }
    [ordered]@{ tool = $toolName.ToLowerInvariant(); session = $nativeId; route = $route }
}
function Destination {
    $sources = @(@($To, $AddressFile, $AddressJson, $Session) | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })
    if ($sources.Count -ne 1) { throw 'Specify exactly one of -To, -AddressFile, -AddressJson, or -Session (with -Server).' }
    if ($To) { return Address (Select-Participant $To).address }
    if ($AddressFile) { return Address (Read-RelayJson $AddressFile) }
    if ($AddressJson) { return Address ($AddressJson | ConvertFrom-Json -AsHashtable -Depth 30) }
    $route = [ordered]@{}
    if ($Server) { $route.server = $Server }
    if ($Directory) { $route.directory = [IO.Path]::GetFullPath($Directory) }
    $route.username = $Username
    $route.passwordEnv = $PasswordEnv
    Address @{ tool = $(if ($Tool) { $Tool } else { 'opencode' }); session = $Session; route = $route }
}
function Connection($Target) {
    $url = [string](Field $Target.route 'server' '')
    if (-not $url) { throw 'The OpenCode address needs route.server; credentials remain environment/store references.' }
    [ordered]@{ url = $url; username = [string](Field $Target.route 'username' 'opencode'); passwordEnv = [string](Field $Target.route 'passwordEnv' 'OPENCODE_SERVER_PASSWORD') }
}
function Canonical($Value) {
    ConvertTo-RelayCanonical $Value
}
function Hash($Value) {
    Get-RelayFingerprint $Value
}
function Message-Path([string]$Id) {
    if ($Id -notmatch '^[A-Za-z0-9][A-Za-z0-9._-]{0,95}$') { throw 'Message/request ID must use 1-96 letters, digits, dot, underscore, or hyphen.' }
    Join-Path $StateHome "messages/$Id.json"
}
function Reply-Record([string]$Id) {
    $outgoing = Message-Path $Id
    if (Test-Path -LiteralPath $outgoing) { return Read-RelayJson $outgoing }
    $folder = Join-Path $StateHome 'incoming'
    $candidates = @(if (Test-Path -LiteralPath $folder) {
        Get-ChildItem -LiteralPath $folder -Filter "$Id.json" -File -Recurse | ForEach-Object FullName
    })
    if ($From) {
        $self = (Select-Participant $From).address
        $candidates = @($candidates | Where-Object { (Hash (Read-RelayJson $_).target) -ceq (Hash $self) })
    }
    if ($candidates.Count -ne 1) { throw 'No unique incoming receipt. Use -ReceiptPath, or -From with the exact receiving participant.' }
    Read-RelayJson $candidates[0]
}
function Receive-Native($Target) {
    $observations = @()
    if ($Target.tool -eq 'opencode') {
        $connection = Connection $Target
        $null = Get-OpenCodeSession $connection $Target.session ([string](Field $Target.route 'directory' ''))
        $history = @(Invoke-OpenCodeApi $connection GET "/session/$($Target.session)/message?limit=$Limit&order=desc" '' $null)
        foreach ($message in $history) { $observations += @{ message=$message; observedIn='history' } }
        $inbox = @(Invoke-OpenCodeApi $connection GET "/session/$($Target.session)/inbox" '' $null)
        foreach ($message in $inbox) { $observations += @{ message=$message; observedIn='native-inbox' } }
    } elseif ($Target.tool -eq 'openbot' -and (Test-OpenBotThreadAddress $Target)) {
        $native = Read-OpenBotTeamThread $Target $TimeoutSeconds
        foreach ($message in @($native.conversation.messages | Select-Object -Last $Limit)) {
            if ([string](Field $message 'author' '') -cne 'user') { continue }
            $observations += @{ message = @{
                type = 'user'; id = [string](Field $message 'id' '')
                text = Get-RelayNativeText $message
            }; observedIn = 'native-thread' }
        }
    } elseif ($Target.tool -eq 'codex') {
        foreach ($message in @(Get-CodexNativeMessages $Target $Limit $TimeoutSeconds)) { $observations += @{message=$message;observedIn=$message.observedIn} }
    } else { throw 'No native receive adapter for the selected tool.' }
    $results = @{}
    foreach ($observation in $observations) {
        $message = $observation.message
        $role = [string](Field $message 'type' (Field (Field $message 'info') 'role' ''))
        if ($role -notin @('user','synthetic')) { continue }
        $envelope = ConvertFrom-RelayEnvelope (Get-RelayNativeText $message)
        if (-not $envelope) { continue }
        try { $returnAddress = if ($envelope.replyTo) { Address $envelope.replyTo } else { $null } }
        catch { continue }
        $sourceKey = Hash $(if ($returnAddress) { @{address=$returnAddress} } else { @{label=$envelope.senderLabel} })
        $incomingPath = Join-Path $StateHome "incoming/$(Hash $Target)/$sourceKey/$($envelope.messageId).json"
        $payloadHash = Hash @{ target=$Target; sender=$envelope.senderLabel; replyTo=$returnAddress; body=$envelope.body; inReplyTo=$envelope.inReplyTo; correlationId=$envelope.correlationId }
        [IO.Directory]::CreateDirectory((Split-Path -Parent $incomingPath)) | Out-Null
        $guard = [IO.File]::Open("$incomingPath.lock", 'OpenOrCreate', 'ReadWrite', 'None')
        try {
            if (Test-Path -LiteralPath $incomingPath) {
                $record = Read-RelayJson $incomingPath
                if ($record.payloadHash -cne $payloadHash) { throw 'Incoming message ID conflicts with an already observed payload; no receipt was replaced.' }
            } else {
                $record = [ordered]@{
                    schemaVersion=1; direction='incoming'; messageId=$envelope.messageId; target=$Target
                    sender=@{ label=$envelope.senderLabel; address=$returnAddress; attested=$false }
                    replyTo=$returnAddress; inReplyTo=$envelope.inReplyTo; correlationId=$envelope.correlationId
                    body=$envelope.body; state='received'; payloadHash=$payloadHash; receipt=$incomingPath
                    observedIn=$observation.observedIn; nativeReference=(Field $message 'id' (Field (Field $message 'info') 'id'))
                    receivedAt=[DateTimeOffset]::UtcNow.ToString('o')
                    detail='Observed in the explicitly selected native destination. Envelope sender/return address are assertions, not native caller authentication. No reply, enrollment or wake was performed.'
                }
                Write-RelayJson $incomingPath $record
            }
            $results[$incomingPath] = $record
        } finally { $guard.Dispose() }
    }
    @($results.Values)
}
function Touch-Participant($Target) {
    if (-not (Test-Path -LiteralPath $registryPath)) { return }
    $guard = $null
    try {
        $guard = [IO.File]::Open((Join-Path $StateHome 'participants.lock'), 'OpenOrCreate', 'ReadWrite', 'None')
        $rows = @(Registry); $key = Hash $Target; $changed = $false
        foreach ($row in $rows) {
            if ((Hash $row.address) -ceq $key) { $row.lastSeen = [DateTimeOffset]::UtcNow.ToString('o'); $changed = $true }
        }
        if ($changed) { Write-RelayJson $registryPath $rows }
    } catch [IO.IOException] { # A busy registry need not invalidate an accepted send.
    } finally { if ($guard) { $guard.Dispose() } }
}
function Reconcile-Record($Record) {
    if ($Record.state -in @('accepted','accepted-reconciled','unavailable','refused')) { return $Record }
    if ($Record.target.tool -ne 'opencode') {
        $Record.detail = 'No automatic admission reconciliation is implemented for this transport. Preserve this receipt and inspect the selected native destination; no resubmission was made.'
        return $Record
    }
    try {
        $where = if ($env:OC_TOOLKIT_RUST_CORE) {
            $seen = Invoke-SelectedRustCore observe @{target=$Record.target;marker=$Record.marker}
            if ($seen.nativeReference) { $Record.nativeReference=$seen.nativeReference }
            $seen.observedIn
        } else { Find-OpenCodeMessage (Connection $Record.target) $Record.target.session $Record.marker }
        if ($where) {
            $Record.state = 'accepted-reconciled'
            $Record.observedIn = $where
            $Record.detail = 'Native admission observed; not proof of a response or completed work. Do not resend.'
        } else { $Record.detail = 'Not observed in bounded native history/inbox. Nondelivery is not proven; no retry was made.' }
    } catch { $Record.detail = 'Reconciliation unavailable; no retry was made. ' + $_.Exception.Message }
    $Record
}
function Native-Requirement($Target) {
    $name = if ($Target.tool -eq 'codex') { 'peer-message_send_message' } else { 'shared-message_send_message_to_dot' }
    [ordered]@{
        state = 'native-context-required'; target = $Target; submitted = $false
        nativeTool = $name
        detail = 'Use the existing enabled native source tool with its real caller context, configured recipient, and stable message key. The standalone relay did not submit anything or change enrollment.'
        reference = $(if ($Target.tool -eq 'codex') { 'docs/OPENCODE-CODEX-PEER.md' } else { 'docs/DOT-BRIDGE-PRODUCT.md' })
    }
}

if ($Action -eq 'help') {
    @'
relay.ps1: lightweight participant discovery and native destination routing.
  announce, list, find, forget, resolve       optional shared participant list
  send, reply, reconcile                     OpenCode / Codex / OpenBot agents
  delivery                                   read saved OpenBot delivery receipt
  read, inbox, receive, status               OpenCode v2 observation
  discover, create, attach, resume            runtime session choices
  interrupt, delete-session                  explicit native lifecycle (-Yes)
  capabilities                               operation-specific support
Use -StateHome <durable directory>, COORDINATION_HOME, or the per-user default.
Addresses: -To <label/id>, -AddressFile <json>, -AddressJson <json>,
or -Session <native id> -Server <origin> [-Directory <working directory>].
send/reply: -Text/-TextFile, optional -From/-ReplyTo/-InReplyTo/-Context,
-MessageId <stable key>, -CorrelationId <root>, -Delivery active|context.
receive imports bounded native envelopes into this StateHome; it never wakes.
reply can use that incoming receipt even when peers do not share a StateHome.
Return addresses are assertions, not authentication or enrollment authority.
Codex supports queue submission (not quiet context); -Wake explicitly requests
its documented --resume. Acceptance does not guarantee consumption or resume.
No task state, coordinator, watcher, or cloud subscription is created.
See docs/COMMUNICATION.md and docs/PROTOCOL.md.
'@
    return
}
if ($Action -eq 'capabilities') {
    $rows = @(
        @{ tool = 'opencode'; transport = 'OpenCode v2 /api'; standaloneRelay = $true
           operations = @('send','context','read','inbox','receive','reconcile','status','discover','create','attach','resume','interrupt','delete-session')
           evidence = 'Operation-specific fixtures and bounded native evidence; see docs/COMMUNICATION.md. No universal read/completion guarantee.' },
        @{ tool = 'codex'; standaloneRelay = $true; operations = @('native-queue-send','request-native-resume','configured-app-server-receive')
           evidence = 'CLI-contract fixtures and bounded native queue/pickup/relay-return coverage on codex-cli 0.172.0. The selected host owns execution and thread settings; explicit --resume acceptance does not certify processing.'
           limits = 'Receive requires an explicit compatible app-server plus nativeRead=true for bounded history and/or experimentalQueue=true for queued inputs. No quiet-context, activity, or queue-send reconciliation is promised; native host scheduling is not controlled by queue admission.' },
        @{ tool = 'openbot'; standaloneRelay = $true; operations = @('local-agent-send','saved-delivery-read','native-http-thread-send','native-http-thread-read','native-http-thread-receive')
           evidence = 'OpenBot 0.81.3 contracts, isolated fixtures and a bounded real-agent contextual two-turn OpenBot/OpenCode exchange with same-session replies and original-thread native readbacks. The already-admitted follow-up required recovery through an existing configured model route after the original alias hit upstream HTTP 429/404; no peer resend or uninterrupted original-route success is claimed.'
           limits = 'Local scripts requires automationDir/exact enabled agent. Native Team HTTP threads require a current encrypted native session and exact origin/server/agent/task/provider-thread binding. No quiet context, channel fallback, registry/permission changes or WebRTC bootstrap.' },
        @{ tool = 'dot'; standaloneRelay = $false; operations = @('existing-native-source-send','existing-native-own-status','existing-native-own-reply')
           evidence = 'Native OpenCode Project-source callback, correlated own-reply read, and quiet same-source return have bounded end-to-end coverage. Other native source adapters and installation scopes need their own qualification.'
           requirement = 'Existing enabled source tool/profile and recipient route; dot is a participant, not the control plane.' }
    )
    if ($Tool) { $rows = @($rows | Where-Object tool -eq $Tool) }
    Output $rows; return
}
if ($Action -in @('list','find')) {
    $rows = @(Registry)
    if ($Action -eq 'find' -and $To) { $rows = @(Matches $To) }
    elseif ($Query) { $rows = @($rows | Where-Object { (ConvertTo-Json -InputObject $_ -Depth 20 -Compress).IndexOf($Query, [StringComparison]::OrdinalIgnoreCase) -ge 0 }) }
    Output $rows; return
}
if ($Action -in @('announce','forget')) {
    [IO.Directory]::CreateDirectory($StateHome) | Out-Null
    # This is only a short file-write lock, not membership/role authorization.
    $guard = [IO.File]::Open((Join-Path $StateHome 'participants.lock'), 'OpenOrCreate', 'ReadWrite', 'None')
    try {
        $rows = @(Registry)
        if ($Action -eq 'forget') {
            $selected = Select-Participant $To
            Write-RelayJson $registryPath @($rows | Where-Object id -cne $selected.id)
            Output @{ removed = $selected.id; nativeSessionStopped = $false }; return
        }
        $target = Destination
        $id = 'p_' + (Hash $target).Substring(0,20)
        $existing = @($rows | Where-Object id -ceq $id)
        $row = [ordered]@{ id = $id; address = $target; lastSeen = [DateTimeOffset]::UtcNow.ToString('o') }
        foreach ($fieldName in @('label','project','notes')) {
            $variable = Get-Variable -Name $fieldName -ValueOnly
            if ($PSBoundParameters.ContainsKey($fieldName)) { $row[$fieldName] = $variable }
            elseif ($existing.Count -eq 1 -and $existing[0].Contains($fieldName)) { $row[$fieldName] = $existing[0][$fieldName] }
        }
        Write-RelayJson $registryPath (@($rows | Where-Object id -cne $id) + @($row))
        Output $row; return
    } finally { $guard.Dispose() }
}
if ($Action -eq 'reconcile') {
    $path = if ($ReceiptPath) { [IO.Path]::GetFullPath($ReceiptPath) } else { Message-Path $MessageId }
    $record = Reconcile-Record (Read-RelayJson $path)
    Write-RelayJson $path $record
    Output $record; return
}
if ($Action -eq 'delivery') {
    $path = if ($ReceiptPath) { [IO.Path]::GetFullPath($ReceiptPath) } else { Message-Path $MessageId }
    $record = Read-RelayJson $path
    if ($record.target.tool -cne 'openbot' -or -not (Field (Field $record 'nativeReference') 'deliveryId')) {
        throw 'Use an existing OpenBot outgoing receipt with a confirmed native delivery ID. No destination or delivery ID is guessed.'
    }
    $nativeDelivery = Get-OpenBotServiceDelivery $record.target $record.nativeReference.deliveryId $TimeoutSeconds
    Output @{state='observed';target=$record.target;receipt=$path;nativeDelivery=$nativeDelivery;detail='Native per-delivery status/answer only. Not caller attestation, independent review, general chat history or a new relay reply.'}
    return
}
if ($Action -in @('send','reply')) {
    if ($TextFile) {
        if ($PSBoundParameters.ContainsKey('Text')) { throw 'Use -Text or -TextFile, not both.' }
        $Text = Get-Content -Raw -Encoding UTF8 -LiteralPath $TextFile
    }
    if ([string]::IsNullOrWhiteSpace($Text)) { throw 'A nonempty -Text or -TextFile is required.' }
    if ($Action -eq 'reply') {
        $incoming = if ($ReceiptPath) { Read-RelayJson $ReceiptPath } else { Reply-Record $InReplyTo }
        $InReplyTo = [string]$incoming.messageId
        if (-not $CorrelationId) { $CorrelationId = [string](Field $incoming 'correlationId' $incoming.messageId) }
        $returnAddress = Field $incoming 'replyTo'
        if (-not $returnAddress) { throw 'This message has no reply address. Ask for one or use send with an explicit destination.' }
        $target = Address $returnAddress
    } else { $target = Destination }
    if ($target.tool -eq 'dot') { Output (Native-Requirement $target); return }
    if ($target.tool -eq 'openbot' -and ((-not (Test-OpenBotLocalAddress $target) -and -not (Test-OpenBotThreadAddress $target)) -or $Delivery -eq 'context')) {
        Output @{state='unsupported';submitted=$false;target=$target;detail='OpenBot requires explicit Local scripts agent or pinned native Team HTTP thread routing. Quiet context and channel fallback are unsupported. No service request was made.'}; return
    }
    if ($target.tool -notin @('opencode','codex','openbot')) { Output @{ state = 'unsupported'; submitted = $false; target = $target; detail = 'No implemented standalone transport for this tool. Use a verified native path or manual relay.' }; return }
    if ($target.tool -eq 'codex' -and $Delivery -eq 'context') { Output @{state='unsupported';submitted=$false;target=$target;detail='Native Codex queue does not promise quiet context. No command was run.'}; return }
    if ($Wake -and $target.tool -ne 'codex') { throw '-Wake is a Codex queue resume request. OpenCode uses -Delivery active|context.' }
    $sender = [ordered]@{}
    $returnAddress = $null
    if ($From) {
        $sender.label = $From
        $matches = @(Matches $From)
        if ($matches.Count -gt 1) { throw 'Ambiguous sender label; use its participant ID.' }
        if ($matches.Count -eq 1) { $sender.address = $matches[0].address; $returnAddress = $matches[0].address }
    }
    if ($ReplyTo) { $returnAddress = (Select-Participant $ReplyTo).address }
    if ($ReplyAddressFile) { $returnAddress = Address (Read-RelayJson $ReplyAddressFile) }
    if ($ReplyAddressJson) {
        if ($ReplyAddressFile -or $ReplyTo) { throw 'Choose one explicit reply-address source.' }
        $returnAddress = Address ($ReplyAddressJson | ConvertFrom-Json -AsHashtable -Depth 30)
    }
    if (-not $MessageId) { $MessageId = 'msg_' + [guid]::NewGuid().ToString('N') }
    if ($CorrelationId -and $CorrelationId -notmatch '^[A-Za-z0-9][A-Za-z0-9._-]{0,95}$') { throw 'Invalid correlation ID.' }
    if ($InReplyTo -and $InReplyTo -notmatch '^[A-Za-z0-9][A-Za-z0-9._-]{0,95}$') { throw 'Invalid in-reply-to ID.' }
    if ($From -match '[\r\n]' -or $Context -match '[\r\n]') { throw 'Envelope header values must be single-line; put multiline content in -Text.' }
    $path = Message-Path $MessageId
    $payload = [ordered]@{ target = $target; body = $Text; sender = $sender; replyTo = $returnAddress; inReplyTo = $InReplyTo; context = $Context; delivery = $Delivery; wake = [bool]$Wake }
    if ($CorrelationId) { $payload.correlationId = $CorrelationId }
    $payloadHash = Hash $payload
    [IO.Directory]::CreateDirectory((Split-Path -Parent $path)) | Out-Null
    $guard = [IO.File]::Open("$path.lock", 'OpenOrCreate', 'ReadWrite', 'None')
    try {
        if (Test-Path -LiteralPath $path) {
            $record = Read-RelayJson $path
            if ($record.payloadHash -cne $payloadHash) { throw 'This message ID already refers to a different payload or destination.' }
            $record = Reconcile-Record $record
            $record.repeated = $true
            Write-RelayJson $path $record; Output $record; return
        }
        $connection = $null
        if ($target.tool -eq 'opencode') {
            $connection = Connection $target
            $null = Get-OpenCodeSession $connection $target.session ([string](Field $target.route 'directory' ''))
        } elseif ($target.tool -eq 'openbot') {
            if (Test-OpenBotThreadAddress $target) { $null = Get-OpenBotTeamThread $target $TimeoutSeconds }
            else { $null = Get-OpenBotServiceAgent $target $TimeoutSeconds }
        }
        $marker = "[relay:$MessageId]"
        $lines = @($marker)
        if ($From) { $lines += "from: $From" }
        if ($returnAddress) { $lines += 'reply-to: ' + (ConvertTo-Json -InputObject $returnAddress -Depth 20 -Compress) }
        if ($InReplyTo) { $lines += "in-reply-to: $InReplyTo" }
        if ($CorrelationId) { $lines += "correlation-id: $CorrelationId" }
        if ($Context) { $lines += "context: $Context" }
        $lines += @('', $Text)
        $record = [ordered]@{ schemaVersion = 1; messageId = $MessageId; target = $target; sender = $sender; replyTo = $returnAddress; inReplyTo = $InReplyTo; body = $Text; delivery = $Delivery; payloadHash = $payloadHash; marker = $marker; state = 'prepared'; receipt = $path; createdAt = [DateTimeOffset]::UtcNow.ToString('o'); nativeReference = $null; detail = $null }
        if ($CorrelationId) { $record.correlationId = $CorrelationId }
        if ($target.tool -eq 'openbot') { $record.nativeKey = 'relay-' + (Hash @{messageId=$MessageId;payloadHash=$payloadHash}) }
        Write-RelayJson $path $record
        $record.state = 'unknown'
        $record.attemptedAt = [DateTimeOffset]::UtcNow.ToString('o')
        Write-RelayJson $path $record
        try {
            if ($target.tool -eq 'codex') {
                $native = Submit-CodexQueue -Session $target.session -Text ($lines -join "`n") `
                    -Program ([string](Field $target.route 'codexPath' 'codex')) -Directory ([string](Field $target.route 'directory' '')) `
                    -Wake ([bool]$Wake) -TimeoutSeconds $TimeoutSeconds -Remote ([string](Field $target.route 'remote' '')) `
                    -RemoteAuthTokenEnv ([string](Field $target.route 'remoteAuthTokenEnv' '')) -CodexHome ([string](Field $target.route 'codexHome' ''))
                $record.state = $native.state; $record.detail = $native.detail
                $record.exitCode = $native.exitCode; $record.wakeRequested = [bool]$Wake
            } elseif ($target.tool -eq 'openbot') {
                if (Test-OpenBotThreadAddress $target) {
                    $native = Submit-OpenBotThreadMessage $target ($lines -join "`n") $record.nativeKey $TimeoutSeconds
                } else { $native = Submit-OpenBotServiceMessage $target ($lines -join "`n") $record.nativeKey $TimeoutSeconds }
                $record.state = 'accepted'; $record.nativeReference = $native
                $record.detail = 'OpenBot admitted this exact native destination. Admission is not delivery, a completed turn or independent review.'
            } elseif ($env:OC_TOOLKIT_RUST_CORE) {
                $record.transport='rust-opencode'
                $native=Invoke-SelectedRustCore submit @{target=$target;text=($lines -join "`n");quiet=($Delivery -eq 'context');queue=$true;directoryQuery=$false;timeoutSeconds=$TimeoutSeconds}
                $record.state=$native.state; $record.nativeReference=$native.nativeReference; $record.detail=$native.detail
                if ($native.state -eq 'unknown') { $record=Reconcile-Record $record }
            } else {
                $endpoint = if ($Delivery -eq 'context') { 'synthetic' } else { 'prompt' }
                $body = @{ text = ($lines -join "`n"); resume = ($Delivery -eq 'active'); delivery = 'queue' }
                if ($endpoint -eq 'synthetic') { $body.description = 'coordination context' }
                $native = Invoke-OpenCodeApi $connection POST "/session/$($target.session)/$endpoint" '' $body $TimeoutSeconds
                $record.state = 'accepted'
                $record.nativeReference = Field $native 'id'
                $record.detail = 'Native endpoint accepted the input. This does not prove delivery, a response, or completed work.'
            }
        } catch {
            $record.detail = $_.Exception.Message
            $record = Reconcile-Record $record
        }
        Write-RelayJson $path $record
        if ($record.state -in @('accepted','accepted-reconciled')) { Touch-Participant $target }
        Output $record
    } finally { $guard.Dispose() }
    return
}
if ($Action -in @('discover','create')) {
    if ($Tool -and $Tool -ne 'opencode') { Output @{ state = 'unsupported'; submitted = $false; detail = 'Use this tool''s verified native session lifecycle. No adapter is implemented here.' }; return }
    if (-not $Server) { throw '-Server is required.' }
    $connection = @{ url = $Server; username = $Username; passwordEnv = $PasswordEnv }
    if ($Action -eq 'discover') {
        $suffix = '?limit=' + $Limit + '&order=desc'
        Output @(Invoke-OpenCodeApi $connection GET "/session$suffix" $Directory $null); return
    }
    if (-not $Directory) { throw '-Directory is required when creating a session.' }
    if (-not $RequestId) { $RequestId = 'create_' + [guid]::NewGuid().ToString('N') }
    $null = Message-Path $RequestId
    $path = Join-Path $StateHome "creations/$RequestId.json"
    $inputHash = Hash @{ server = $Server; directory = [IO.Path]::GetFullPath($Directory); title = $Title }
    [IO.Directory]::CreateDirectory((Split-Path -Parent $path)) | Out-Null
    $guard = [IO.File]::Open("$path.lock", 'OpenOrCreate', 'ReadWrite', 'None')
    try {
        if (Test-Path -LiteralPath $path) {
            $prior = Read-RelayJson $path
            if ($prior.inputHash -cne $inputHash) { throw 'Creation request ID is already used with different inputs.' }
            Output $prior; return
        }
        $null = Get-OpenCodePassword $connection
        $record = [ordered]@{ requestId = $RequestId; state = 'unknown'; server = $Server; directory = [IO.Path]::GetFullPath($Directory); title = $Title; inputHash = $inputHash; receipt = $path; address = $null; attach = $null; detail = 'Creation attempted; reconcile this record and native discovery before any new request.' }
        Write-RelayJson $path $record
        try {
            $native = Invoke-OpenCodeApi $connection POST '/session' '' @{ title = $(if ($Title) { $Title } else { 'Agent session' }); location = @{ directory = $record.directory } } 60
            $record.address = @{ tool = 'opencode'; session = $native.id; route = @{ server = $Server; directory = $record.directory; username = $Username; passwordEnv = $PasswordEnv } }
            $record.state = 'created'
            $record.attach = Format-OpenCodeAttach $Server $native.id $record.directory
            $record.detail = 'Native session created. No role, announcement, prompt, or supervision was assigned; attach interactively or send work headlessly.'
        } catch { $record.detail += ' ' + $_.Exception.Message }
        Write-RelayJson $path $record; Output $record; return
    } finally { $guard.Dispose() }
}
$target = Destination
if ($Action -eq 'resolve') { Output $target; return }
if ($Action -eq 'receive') {
    if ($target.tool -notin @('opencode','codex') -and -not ($target.tool -eq 'openbot' -and (Test-OpenBotThreadAddress $target))) { Output @{state='unsupported';submitted=$false;target=$target}; return }
    Output @(Receive-Native $target); return
}
if ($target.tool -eq 'openbot' -and (Test-OpenBotThreadAddress $target) -and $Action -in @('read','status')) {
    if ($Action -eq 'read') {
        $native = Read-OpenBotTeamThread $target $TimeoutSeconds
        $native.conversation.messages = @($native.conversation.messages | Select-Object -Last $Limit)
        Output $native
    } else {
        $thread = Get-OpenBotTeamThread $target $TimeoutSeconds
        Output @{ target = $target; nativeThread = $thread; safeToNudge = $false
            detail = 'Native task status only; no complete pending-tool/approval observation or wake authority is implied.' }
    }
    Touch-Participant $target
    return
}
if ($target.tool -ne 'opencode') {
    if ($target.tool -eq 'dot') { Output (Native-Requirement $target) }
    else { Output @{ state = 'unsupported'; submitted = $false; target = $target } }
    return
}
$connection = Connection $target
$directory = [string](Field $target.route 'directory' '')
$sessionInfo = Get-OpenCodeSession $connection $target.session $directory
switch ($Action) {
    'status' { Output (Get-OpenCodeActivity $connection $target.session $directory) }
    'read' { Output @(Invoke-OpenCodeApi $connection GET "/session/$($target.session)/message?limit=$Limit&order=desc" '' $null) }
    'inbox' { Output @(Invoke-OpenCodeApi $connection GET "/session/$($target.session)/inbox" '' $null) }
    { $_ -in @('attach','resume') } {
        Output @{ address = $target; command = (Format-OpenCodeAttach $connection.url $target.session (Get-OpenCodeDirectory $sessionInfo)); detail = 'Run the command in your chosen terminal to attach/resume interactively. No window was opened; headless work can use send.' }
    }
    'interrupt' {
        if (-not $Yes) { throw 'Use -Yes to interrupt this exact native session; forget only removes discovery.' }
        Output (Invoke-OpenCodeApi $connection POST "/session/$($target.session)/interrupt?resume=false" '' $null)
    }
    'delete-session' {
        if (-not $Yes) { throw 'Use -Yes only to delete this explicitly selected native session.' }
        $null = Invoke-OpenCodeApi $connection DELETE "/session/$($target.session)" '' $null
        Output @{ deleted = $target; registryChanged = $false }
    }
}
if ($Action -in @('status','read','inbox','receive','attach','resume')) { Touch-Participant $target }
