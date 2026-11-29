[CmdletBinding()]
param(
    [Parameter(Position=0)]
    [ValidateSet('help','announce','list','find','forget','resolve','send','reply','reconcile','read','inbox','status','discover','create','attach','resume','interrupt','delete-session','capabilities')]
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
    [string]$Text,
    [string]$TextFile,
    [string]$Context,
    [string]$MessageId,
    [string]$InReplyTo,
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
function Output($Value) { ConvertTo-Json -InputObject $Value -Depth 50 }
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
    if ($Value -is [Collections.IDictionary]) {
        $ordered = [ordered]@{}
        foreach ($key in @($Value.Keys | Sort-Object)) { $ordered[$key] = Canonical $Value[$key] }
        return $ordered
    }
    if ($Value -is [array]) { return ,@($Value | ForEach-Object { Canonical $_ }) }
    $Value
}
function Hash($Value) {
    $bytes = [Text.Encoding]::UTF8.GetBytes((ConvertTo-Json -InputObject (Canonical $Value) -Depth 40 -Compress))
    [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData($bytes)).ToLowerInvariant()
}
function Message-Path([string]$Id) {
    if ($Id -notmatch '^[A-Za-z0-9][A-Za-z0-9._-]{0,95}$') { throw 'Message/request ID must use 1-96 letters, digits, dot, underscore, or hyphen.' }
    Join-Path $StateHome "messages/$Id.json"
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
    if ($Record.state -in @('accepted','accepted-reconciled','unavailable')) { return $Record }
    if ($Record.target.tool -ne 'opencode') {
        $Record.detail = 'No standalone native queue inspection is implemented here. Preserve this receipt and inspect the native thread; no resubmission was made.'
        return $Record
    }
    try {
        $where = Find-OpenCodeMessage (Connection $Record.target) $Record.target.session $Record.marker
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
  send, reply, reconcile                     OpenCode v2 / native Codex queue
  read, inbox, status                        OpenCode v2 observation
  discover, create, attach, resume            runtime session choices
  interrupt, delete-session                  explicit native lifecycle (-Yes)
  capabilities                               operation-specific support
Use -StateHome <durable directory>, COORDINATION_HOME, or the per-user default.
Addresses: -To <label/id>, -AddressFile <json>, -AddressJson <json>,
or -Session <native id> -Server <origin> [-Directory <working directory>].
send/reply: -Text/-TextFile, optional -From/-ReplyTo/-InReplyTo/-Context,
-MessageId <stable key>, -Delivery active|context. Context uses resume:false.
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
           operations = @('send','context','read','inbox','reconcile','status','discover','create','attach','resume','interrupt','delete-session')
           evidence = 'Operation-specific fixtures and bounded native evidence; see docs/COMMUNICATION.md. No universal read/completion guarantee.' },
        @{ tool = 'codex'; standaloneRelay = $true; operations = @('native-queue-send','request-native-resume')
           evidence = 'CLI-contract fixtures and bounded native queue/pickup/relay-return coverage on codex-cli 0.172.0. The selected host owns execution and thread settings; explicit --resume acceptance does not certify processing.'
           limits = 'No quiet-context, read, activity, or standalone native-queue reconciliation. Existing profile-bound source tools remain a separate path.' },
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
if ($Action -in @('send','reply')) {
    if ($TextFile) {
        if ($PSBoundParameters.ContainsKey('Text')) { throw 'Use -Text or -TextFile, not both.' }
        $Text = Get-Content -Raw -Encoding UTF8 -LiteralPath $TextFile
    }
    if ([string]::IsNullOrWhiteSpace($Text)) { throw 'A nonempty -Text or -TextFile is required.' }
    if ($Action -eq 'reply') {
        $incoming = Read-RelayJson $(if ($ReceiptPath) { $ReceiptPath } else { Message-Path $InReplyTo })
        $InReplyTo = [string]$incoming.messageId
        $returnAddress = Field $incoming 'replyTo'
        if (-not $returnAddress) { throw 'This message has no reply address. Ask for one or use send with an explicit destination.' }
        $target = Address $returnAddress
    } else { $target = Destination }
    if ($target.tool -eq 'dot') { Output (Native-Requirement $target); return }
    if ($target.tool -notin @('opencode','codex')) { Output @{ state = 'unsupported'; submitted = $false; target = $target; detail = 'No implemented standalone transport for this tool. Use a verified native path or manual relay.' }; return }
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
    if (-not $MessageId) { $MessageId = 'msg_' + [guid]::NewGuid().ToString('N') }
    $path = Message-Path $MessageId
    $payload = [ordered]@{ target = $target; body = $Text; sender = $sender; replyTo = $returnAddress; inReplyTo = $InReplyTo; context = $Context; delivery = $Delivery; wake = [bool]$Wake }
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
        }
        $marker = "[relay:$MessageId]"
        $lines = @($marker)
        if ($From) { $lines += "from: $From" }
        if ($returnAddress) { $lines += 'reply-to: ' + (ConvertTo-Json -InputObject $returnAddress -Depth 20 -Compress) }
        if ($InReplyTo) { $lines += "in-reply-to: $InReplyTo" }
        if ($Context) { $lines += "context: $Context" }
        $lines += @('', $Text)
        $record = [ordered]@{ schemaVersion = 1; messageId = $MessageId; target = $target; sender = $sender; replyTo = $returnAddress; inReplyTo = $InReplyTo; body = $Text; delivery = $Delivery; payloadHash = $payloadHash; marker = $marker; state = 'prepared'; receipt = $path; createdAt = [DateTimeOffset]::UtcNow.ToString('o'); nativeReference = $null; detail = $null }
        Write-RelayJson $path $record
        $record.state = 'unknown'
        $record.attemptedAt = [DateTimeOffset]::UtcNow.ToString('o')
        Write-RelayJson $path $record
        try {
            if ($target.tool -eq 'codex') {
                $native = Submit-CodexQueue $target.session ($lines -join "`n") ([string](Field $target.route 'codexPath' 'codex')) ([string](Field $target.route 'directory' '')) ([bool]$Wake) $TimeoutSeconds
                $record.state = $native.state; $record.detail = $native.detail
                $record.exitCode = $native.exitCode; $record.wakeRequested = [bool]$Wake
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
if ($Action -in @('status','read','inbox','attach','resume')) { Touch-Participant $target }
