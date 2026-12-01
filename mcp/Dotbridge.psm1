Set-StrictMode -Version Latest

# Source checkout, portable runtime, and native-visible OpenCode runtime layouts.
$transportPaths = @('../bin/opencode-session.ps1', '../opencode-session.ps1', 'core/opencode-session.ps1')
$transport = @($transportPaths | ForEach-Object { Join-Path $PSScriptRoot $_ } | Where-Object { Test-Path -LiteralPath $_ -PathType Leaf })
if ($transport.Count -eq 0) { throw 'The shared OpenCode transport is missing; repair this toolkit installation.' }
. $transport[0]

$script:SchemaPath = Join-Path $PSScriptRoot 'config.schema.json'
$script:ProtocolVersion = '2026-07-28'
$script:ServerVersion = '0.3.0-mcp'
$script:EventNames = @('session.completion', 'session.question', 'session.error')

function Get-DotbridgeProperty {
    param(
        [Parameter(Mandatory = $false)] $Object,
        [Parameter(Mandatory = $true)] [string] $Name,
        [Parameter(Mandatory = $false)] $Default = $null
    )
    if ($null -eq $Object) { return $Default }
    if ($Object -is [System.Collections.IDictionary]) {
        if ($Object.Contains($Name)) { return $Object[$Name] }
        return $Default
    }
    $property = $Object.PSObject.Properties[$Name]
    if ($null -eq $property) { return $Default }
    return $property.Value
}

function New-DotbridgeException {
    param(
        [Parameter(Mandatory = $true)] [string] $Code,
        [Parameter(Mandatory = $true)] [string] $Message,
        [Parameter(Mandatory = $false)] [hashtable] $Data = @{}
    )
    $exception = [System.Exception]::new($Message)
    $exception.Data['dotbridge.code'] = $Code
    $exception.Data['dotbridge.data'] = $Data
    return $exception
}

function Throw-DotbridgeError {
    param(
        [Parameter(Mandatory = $true)] [string] $Code,
        [Parameter(Mandatory = $true)] [string] $Message,
        [Parameter(Mandatory = $false)] [hashtable] $Data = @{}
    )
    throw (New-DotbridgeException -Code $Code -Message $Message -Data $Data)
}

function Get-DotbridgeExceptionCode {
    param([Parameter(Mandatory = $true)] $Exception)
    if ($Exception.Data.Contains('dotbridge.code')) {
        return [string]$Exception.Data['dotbridge.code']
    }
    return 'internal_error'
}

function Get-DotbridgeExceptionData {
    param([Parameter(Mandatory = $true)] $Exception)
    if ($Exception.Data.Contains('dotbridge.data')) {
        return $Exception.Data['dotbridge.data']
    }
    return @{}
}

function Read-DotbridgeConfig {
    param([string] $Path = (Join-Path $PSScriptRoot 'config.json'))

    $fullPath = [System.IO.Path]::GetFullPath($Path)
    if (-not (Test-Path -LiteralPath $fullPath -PathType Leaf)) {
        Throw-DotbridgeError -Code 'config_missing' -Message "Configuration file not found: $fullPath"
    }

    $raw = Get-Content -LiteralPath $fullPath -Raw -Encoding UTF8
    try {
        $null = $raw | Test-Json -SchemaFile $script:SchemaPath -ErrorAction Stop
    } catch {
        Throw-DotbridgeError -Code 'config_invalid' -Message 'Configuration does not match mcp/config.schema.json.'
    }

    $config = $raw | ConvertFrom-Json -AsHashtable -Depth 50
    $config['_configPath'] = $fullPath
    $config['_configDir'] = Split-Path -Parent $fullPath

    $stateDirectory = [string](Get-DotbridgeProperty -Object $config.events -Name 'stateDirectory')
    if ([System.IO.Path]::IsPathRooted($stateDirectory)) {
        $statePath = $stateDirectory
    } else {
        $statePath = [System.IO.Path]::GetFullPath((Join-Path $config['_configDir'] $stateDirectory))
    }
    $config['_stateDir'] = $statePath

    $seenIds = @{}
    foreach ($entry in @($config.allowlist)) {
        $sessionId = [string](Get-DotbridgeProperty -Object $entry -Name 'sessionId')
        if ($seenIds.ContainsKey($sessionId)) {
            Throw-DotbridgeError -Code 'config_invalid' -Message 'Allowlist contains a duplicate sessionId.'
        }
        $seenIds[$sessionId] = $true
        $directory = [string](Get-DotbridgeProperty -Object $entry -Name 'directory')
        if (-not [System.IO.Path]::IsPathRooted($directory)) {
            Throw-DotbridgeError -Code 'config_invalid' -Message 'Allowlist directories must be absolute paths.'
        }
        $entry['directory'] = [System.IO.Path]::GetFullPath($directory)
    }

    # Source-only identities may report and receive a reply, but are never added
    # to the management allowlist used by session_list/read/send and legacy events.
    foreach ($entry in @((Get-DotbridgeProperty -Object (Get-DotbridgeProperty $config 'messaging' @{}) -Name 'sources' -Default @()))) {
        $sessionId = [string]$entry.sessionId
        if ($seenIds.ContainsKey($sessionId)) { Throw-DotbridgeError -Code 'config_invalid' -Message 'Source route duplicates a management route or another source.' }
        $seenIds[$sessionId] = $true
        $directory = [string]$entry.directory
        if (-not [System.IO.Path]::IsPathRooted($directory)) { Throw-DotbridgeError -Code 'config_invalid' -Message 'Source directories must be absolute paths.' }
        $entry['directory'] = [System.IO.Path]::GetFullPath($directory)
    }
    foreach ($entry in @((Get-DotbridgeProperty -Object (Get-DotbridgeProperty $config 'messaging' @{}) -Name 'copilotSources' -Default @()))) {
        $sessionId = [string]$entry.sessionId
        if ($sessionId -match '^ses_' -or $seenIds.ContainsKey($sessionId)) { Throw-DotbridgeError -Code 'config_invalid' -Message 'Copilot source overlaps an OpenCode or management route.' }
        $seenIds[$sessionId] = $true
        $directory = [string]$entry.directory
        if (-not [System.IO.Path]::IsPathRooted($directory)) { Throw-DotbridgeError -Code 'config_invalid' -Message 'Copilot source directories must be absolute paths.' }
        $entry['directory'] = [System.IO.Path]::GetFullPath($directory)
    }

    foreach ($entry in @((Get-DotbridgeProperty -Object (Get-DotbridgeProperty $config 'messaging' @{}) -Name 'codexSources' -Default @()))) {
        $sessionId = [string]$entry.sessionId
        if ($seenIds.ContainsKey($sessionId)) { Throw-DotbridgeError 'config_invalid' 'Codex source duplicates another enrolled identity.' }
        $seenIds[$sessionId] = $true
        if (-not [IO.Path]::IsPathRooted([string]$entry.directory)) { Throw-DotbridgeError 'config_invalid' 'Codex source directories must be absolute paths.' }
        $entry['directory'] = [IO.Path]::GetFullPath([string]$entry.directory)
    }
    $callbackMode = [string](Get-DotbridgeProperty -Object $config.events -Name 'callbackMode')
    if ($callbackMode -eq 'mock' -and -not [bool](Get-DotbridgeProperty -Object $config.events -Name 'allowLoopbackCallbacks')) {
        Throw-DotbridgeError -Code 'config_invalid' -Message 'Mock callback mode requires allowLoopbackCallbacks=true.'
    }

    return $config
}

function Get-DotbridgeStatePath {
    param(
        [Parameter(Mandatory = $true)] $Config,
        [Parameter(Mandatory = $true)] [string] $Child
    )
    return (Join-Path $Config['_stateDir'] $Child)
}

function Ensure-DotbridgeDirectory {
    param([Parameter(Mandatory = $true)] [string] $Path)
    if (-not (Test-Path -LiteralPath $Path -PathType Container)) {
        $null = New-Item -ItemType Directory -Path $Path -Force
    }
}

function Write-DotbridgeJson {
    param(
        [Parameter(Mandatory = $true)] [string] $Path,
        [Parameter(Mandatory = $true)] $Value
    )
    $parent = Split-Path -Parent $Path
    if ($parent) { Ensure-DotbridgeDirectory -Path $parent }
    $json = $Value | ConvertTo-Json -Depth 50 -Compress
    $temporary = "$Path.$([guid]::NewGuid().ToString('N')).tmp"
    [System.IO.File]::WriteAllText($temporary, $json, [System.Text.UTF8Encoding]::new($false))
    [System.IO.File]::Move($temporary, $Path, $true)
}

function Read-DotbridgeJson {
    param(
        [Parameter(Mandatory = $true)] [string] $Path,
        [Parameter(Mandatory = $false)] $Default = $null
    )
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { return $Default }
    $raw = Get-Content -LiteralPath $Path -Raw -Encoding UTF8
    if ([string]::IsNullOrWhiteSpace($raw)) { return $Default }
    try {
        return ($raw | ConvertFrom-Json -AsHashtable -Depth 50 -DateKind String)
    } catch {
        Throw-DotbridgeError -Code 'state_corrupt' -Message "State file is not valid JSON: $Path"
    }
}

function Enter-DotbridgeMutex {
    param(
        [Parameter(Mandatory = $true)] $Config,
        [Parameter(Mandatory = $true)] [string] $Name
    )
    $material = [System.Text.Encoding]::UTF8.GetBytes(([System.IO.Path]::GetFullPath($Config['_stateDir']).ToLowerInvariant() + '|' + $Name))
    $hash = [Convert]::ToHexString([System.Security.Cryptography.SHA256]::HashData($material))
    $mutex = [System.Threading.Mutex]::new($false, "Dotbridge-$hash")
    if (-not $mutex.WaitOne([TimeSpan]::FromSeconds(10))) {
        $mutex.Dispose()
        Throw-DotbridgeError -Code 'state_busy' -Message 'Timed out waiting for the local bridge state lock.'
    }
    return $mutex
}

function Exit-DotbridgeMutex {
    param([Parameter(Mandatory = $true)] $Mutex)
    try { $Mutex.ReleaseMutex() } catch { }
    $Mutex.Dispose()
}

function Get-DotbridgeShaId {
    param(
        [Parameter(Mandatory = $true)] [string] $Prefix,
        [Parameter(Mandatory = $true)] [string] $Material
    )
    $hash = [Convert]::ToHexString([System.Security.Cryptography.SHA256]::HashData([System.Text.Encoding]::UTF8.GetBytes($Material))).ToLowerInvariant()
    return "$Prefix$($hash.Substring(0, 32))"
}

function Invoke-OpenCodeApi {
    param(
        [Parameter(Mandatory = $true)] $Config,
        [Parameter(Mandatory = $true)] [string] $Method,
        [Parameter(Mandatory = $true)] [string] $Path,
        [Parameter(Mandatory = $false)] [string] $Directory,
        [Parameter(Mandatory = $false)] $Body = $null,
        [Parameter(Mandatory = $false)] [int] $TimeoutSeconds = 0
    )

    $password = [string](Get-DotbridgeProperty $Config '_authenticatedPassword' '')
    if (-not $password) { $password = [Environment]::GetEnvironmentVariable([string]$Config.opencode.passwordEnv) }
    if ([string]::IsNullOrEmpty($password)) {
        Throw-DotbridgeError -Code 'opencode_auth_missing' -Message 'The configured OpenCode password environment variable is not set.'
    }
    if ($TimeoutSeconds -lt 1) { $TimeoutSeconds = [int]$Config.opencode.requestTimeoutSeconds }
    # Keep this module's public error contract and process-bound authentication,
    # while sharing v2 URL, JSON, redirect and proxy handling with the relay.
    try {
        return (Invoke-OpenCodeRequest -Connection $Config.opencode -Method $Method -Path $Path -Directory $Directory -Body $Body -TimeoutSeconds $TimeoutSeconds -AuthenticatedPassword $password -AsHashtable)
    } catch {
        $status = [int]$_.Exception.Data['status']
        if ($status -gt 0) {
            $reason = if ($status -in @(401, 403)) { 'authentication_failed' } else { 'http_error' }
            Throw-DotbridgeError -Code "opencode_http_$status" -Message 'The pinned loopback OpenCode server rejected the request.' -Data @{ status = $status; reason = $reason }
        }
        Throw-DotbridgeError -Code 'opencode_unreachable' -Message 'The pinned loopback OpenCode server did not respond.' -Data @{ reason = 'network_or_timeout' }
    }
}

function Get-DotbridgeAllowedRoute {
    param(
        [Parameter(Mandatory = $true)] $Config,
        [Parameter(Mandatory = $true)] [string] $SessionId
    )
    if ([string]::IsNullOrWhiteSpace($SessionId)) {
        Throw-DotbridgeError -Code 'session_not_allowed' -Message 'An explicit sessionId is required.'
    }
    $matches = @($Config.allowlist | Where-Object { [string](Get-DotbridgeProperty -Object $_ -Name 'sessionId') -eq $SessionId })
    if ($matches.Count -ne 1) {
        Throw-DotbridgeError -Code 'session_not_allowed' -Message 'That session is not in the explicit allowlist.' -Data @{ sessionId = $SessionId }
    }
    $entry = $matches[0]
    return @{
        sessionId = [string]$entry.sessionId
        directory = [string]$entry.directory
        label = [string]$entry.label
        role = [string]$entry.role
    }
}

function Get-DotbridgeSourceRoute {
    param($Config, [string]$SessionId, [ValidateSet('opencode','copilot','codex')][string]$Harness = 'opencode', [string]$Directory = '')
    if ($Harness -eq 'codex') {
        $sources = @((Get-DotbridgeProperty $Config.messaging 'codexSources' @()) | Where-Object { [string]$_.sessionId -ceq $SessionId })
        if ($sources.Count -eq 1) { return @{sessionId=[string]$sources[0].sessionId;directory=[string]$sources[0].directory;harness='codex'} }
        Throw-DotbridgeError 'session_not_allowed' 'Codex session has no exact source-only enrollment.'
    }
    if ($Harness -eq 'copilot') {
        $sources = @((Get-DotbridgeProperty -Object (Get-DotbridgeProperty $Config 'messaging' @{}) -Name 'copilotSources' -Default @()) | Where-Object { [string]$_.sessionId -ceq $SessionId })
        if ($sources.Count -eq 1) { return @{sessionId=[string]$sources[0].sessionId;directory=[string]$sources[0].directory;harness='copilot'} }
        Throw-DotbridgeError -Code 'session_not_allowed' -Message 'Copilot session has no exact source-only route.'
    }
    $source = @((Get-DotbridgeProperty -Object (Get-DotbridgeProperty $Config 'messaging' @{}) -Name 'sources' -Default @()) | Where-Object { [string]$_.sessionId -ceq $SessionId })
    if ($source.Count -eq 1) { return @{sessionId=[string]$source[0].sessionId;directory=[string]$source[0].directory} }
    $managed = @($Config.allowlist | Where-Object { [string]$_.sessionId -ceq $SessionId })
    if ($managed.Count -eq 1) { return @{sessionId=[string]$managed[0].sessionId;directory=[string]$managed[0].directory} }
    if ([string](Get-DotbridgeProperty $Config.messaging 'sourcePolicy' 'pinned') -eq 'all-sessions') {
        if ($SessionId -notmatch '^ses_[A-Za-z0-9]{8,128}$' -or -not $Directory -or -not [IO.Path]::IsPathRooted($Directory)) {
            Throw-DotbridgeError 'caller_identity_missing' 'An actual source session and absolute directory are required.'
        }
        $fullDirectory = [IO.Path]::GetFullPath($Directory)
        $session = Invoke-OpenCodeApi -Config $Config -Method GET -Path ('/session/' + [uri]::EscapeDataString($SessionId)) -Directory $fullDirectory
        $actualDirectory = Get-OpenCodeDirectory $session
        if ([string](Get-DotbridgeProperty $session 'id' '') -cne $SessionId -or
            -not $actualDirectory -or
            -not [string]::Equals([IO.Path]::GetFullPath($actualDirectory), $fullDirectory, [StringComparison]::OrdinalIgnoreCase)) {
            Throw-DotbridgeError 'source_metadata_mismatch' 'The authenticated server does not confirm this source session and directory.'
        }
        return @{sessionId=$SessionId;directory=$fullDirectory}
    }
    Throw-DotbridgeError -Code 'session_not_allowed' -Message 'That session has no source reporting route.'
}

function Assert-DotbridgeSession {
    param(
        [Parameter(Mandatory = $true)] $Config,
        [Parameter(Mandatory = $true)] [string] $SessionId,
        [Parameter(Mandatory = $false)] $ReplyRoute = $null
    )
    $route = if ($null -ne $ReplyRoute) {
        $pinned = Get-DotbridgeSourceRoute -Config $Config -SessionId $SessionId -Directory ([string]$ReplyRoute.directory)
        if ([string]$ReplyRoute.directory -cne [string]$pinned.directory) { Throw-DotbridgeError -Code 'route_changed' -Message 'Reply route no longer matches the source route.' }
        $pinned
    } else { Get-DotbridgeAllowedRoute -Config $Config -SessionId $SessionId }
    if ($null -ne $ReplyRoute -and [string](Get-DotbridgeProperty $Config.messaging 'sourcePolicy' 'pinned') -eq 'all-sessions' -and
        @($Config.allowlist | Where-Object { [string]$_.sessionId -ceq $SessionId }).Count -eq 0 -and
        @((Get-DotbridgeProperty $Config.messaging 'sources' @()) | Where-Object { [string]$_.sessionId -ceq $SessionId }).Count -eq 0) {
        # Dynamic children need not appear in /session listings. The exact
        # authenticated GET /session/{id} above already checked their route.
        return @{route=$route;session=@{id=$SessionId;directory=$route.directory}}
    }
    # Direct lookup is not limited by list pagination and works for old sessions.
    try { $session = Invoke-OpenCodeApi -Config $Config -Method 'GET' -Path "/session/$SessionId" -Directory $route.directory }
    catch {
        if ((Get-DotbridgeExceptionCode $_.Exception) -ne 'opencode_http_404') { throw }
        Throw-DotbridgeError -Code 'session_not_found' -Message 'The allowlisted session was not found in its exact directory.' -Data @{ sessionId = $SessionId }
    }
    if ([string](Get-DotbridgeProperty $session 'id' '') -cne $SessionId) {
        Throw-DotbridgeError -Code 'session_not_found' -Message 'The server did not return the exact allowlisted session.' -Data @{ sessionId = $SessionId }
    }
    if ($null -eq $ReplyRoute -and (Get-DotbridgeProperty -Object $session -Name 'parentID' -Default $null)) {
        Throw-DotbridgeError -Code 'child_session' -Message 'Child sessions cannot be selected as bridge endpoints.' -Data @{ sessionId = $SessionId }
    }
    $actualDirectory = Get-OpenCodeDirectory $session
    if (-not $actualDirectory -or -not [string]::Equals([System.IO.Path]::GetFullPath($actualDirectory), $route.directory, [System.StringComparison]::OrdinalIgnoreCase)) {
        Throw-DotbridgeError -Code 'directory_mismatch' -Message 'The session directory does not match the pinned allowlist.' -Data @{ sessionId = $SessionId }
    }
    return @{ route = $route; session = $session }
}

function Get-DotbridgeAllowedSessions {
    param([Parameter(Mandatory = $true)] $Config)
    $result = @()
    foreach ($entry in @($Config.allowlist)) {
        try {
            $asserted = Assert-DotbridgeSession -Config $Config -SessionId ([string]$entry.sessionId)
            $result += @{
                sessionId = [string]$entry.sessionId
                label = [string]$entry.label
                role = [string]$entry.role
                directory = [string]$entry.directory
                title = [string](Get-DotbridgeProperty -Object $asserted.session -Name 'title' -Default '')
                updated = [long](Get-DotbridgeProperty -Object (Get-DotbridgeProperty -Object $asserted.session -Name 'time' -Default @{}) -Name 'updated' -Default 0)
            }
        } catch {
            $result += @{
                sessionId = [string]$entry.sessionId
                label = [string]$entry.label
                role = [string]$entry.role
                directory = [string]$entry.directory
                error = $_.Exception.Message
                code = Get-DotbridgeExceptionCode -Exception $_.Exception
            }
        }
    }
    return $result
}

function Get-DotbridgeSessionMessages {
    param(
        [Parameter(Mandatory = $true)] $Config,
        [Parameter(Mandatory = $true)] [string] $SessionId,
        [Parameter(Mandatory = $false)] [int] $Limit = 0,
        [Parameter(Mandatory = $false)] $ReplyRoute = $null
    )
    $route = (Assert-DotbridgeSession -Config $Config -SessionId $SessionId -ReplyRoute $ReplyRoute).route
    if ($Limit -lt 1) { $Limit = [int]$Config.policy.maxReadMessages }
    if ($Limit -gt 200) { $Limit = 200 }
    $messages = @(Invoke-OpenCodeApi -Config $Config -Method 'GET' -Path "/session/$SessionId/message?limit=$Limit&order=desc" -Directory $route.directory)
    return @(ConvertFrom-OpenCodeMessages $messages)
}

function Get-DotbridgeMessageText {
    param([Parameter(Mandatory = $false)] $Message)
    $parts = @(Get-DotbridgeProperty -Object $Message -Name 'parts' -Default @())
    $text = @()
    foreach ($part in $parts) {
        if ([string](Get-DotbridgeProperty -Object $part -Name 'type' -Default '') -eq 'text') {
            $text += [string](Get-DotbridgeProperty -Object $part -Name 'text' -Default '')
        }
    }
    return ($text -join "`n")
}

function Get-DotbridgeBoundedText {
    param(
        [Parameter(Mandatory = $false)] [string] $Text,
        [Parameter(Mandatory = $true)] [int] $Maximum
    )
    if ($null -eq $Text) { return '' }
    $clean = $Text -replace '[\u0000-\u0008\u000B\u000C\u000E-\u001F]', ' '
    $clean = ($clean -replace '\s+', ' ').Trim()
    if ($clean.Length -gt $Maximum) { return $clean.Substring(0, $Maximum) + '...' }
    return $clean
}

function Get-DotbridgeLoopContext {
    param(
        [Parameter(Mandatory = $false)] [string] $Text,
        [Parameter(Mandatory = $false)] [string] $CorrelationId
    )
    $rootId = if ($CorrelationId) { $CorrelationId } else { 'root_' + [guid]::NewGuid().ToString('N') }
    $hop = 1
    $hasInbound = $false
    if ($Text) {
        $match = [regex]::Match($Text, '\[dotbridge-(in|out):(?<id>[A-Za-z0-9_-]{8,64})\s+root:(?<root>[A-Za-z0-9_-]{8,64})\s+hop:(?<hop>[0-9]{1,2})\]')
        if ($match.Success) {
            $hasInbound = $true
            $rootId = $match.Groups['root'].Value
            $hop = [int]$match.Groups['hop'].Value + 1
        }
    }
    return @{ rootId = $rootId; hop = $hop; hasInbound = $hasInbound }
}

function Assert-DotbridgeNoLoop {
    param(
        [Parameter(Mandatory = $true)] $Config,
        [Parameter(Mandatory = $true)] [string] $SessionId,
        [Parameter(Mandatory = $true)] [string] $Text,
        [Parameter(Mandatory = $false)] [string] $CorrelationId,
        [Parameter(Mandatory = $false)] $ReplyRoute = $null
    )
    if ($Text -match '\[dotbridge-out:') {
        Throw-DotbridgeError -Code 'loop_marker_injection' -Message 'Outbound bridge markers may not be supplied by callers.'
    }
    $context = Get-DotbridgeLoopContext -Text $Text -CorrelationId $CorrelationId
    if ($context.hop -gt [int]$Config.policy.maxHops) {
        Throw-DotbridgeError -Code 'hop_limit' -Message 'The message exceeds the configured bridge hop limit.' -Data @{ hop = $context.hop; maxHops = [int]$Config.policy.maxHops }
    }
    $messages = @(Get-DotbridgeSessionMessages -Config $Config -SessionId $SessionId -Limit 100 -ReplyRoute $ReplyRoute)
    foreach ($message in $messages) {
        $existingText = Get-DotbridgeMessageText -Message $message
        if ($existingText -and $existingText.Contains("root:$($context.rootId)")) {
            $match = [regex]::Match($existingText, 'hop:(?<hop>[0-9]{1,2})')
            if ($match.Success -and [int]$match.Groups['hop'].Value -ge [int]$Config.policy.maxHops) {
                Throw-DotbridgeError -Code 'loop_detected' -Message 'The correlation root already reached the hop limit.' -Data @{ rootId = $context.rootId }
            }
        }
    }
    return $context
}

function Get-DotbridgeDispatchPath {
    param($Config, [string] $RequestId)
    return (Join-Path (Get-DotbridgeStatePath -Config $Config -Child 'dispatch') "$RequestId.json")
}

function Find-DotbridgeMarker {
    param($Config, [string] $SessionId, [string] $Marker, $ReplyRoute = $null)
    try {
        $messages = @(Get-DotbridgeSessionMessages -Config $Config -SessionId $SessionId -Limit 100 -ReplyRoute $ReplyRoute)
        foreach ($message in $messages) {
            if ((Get-DotbridgeMessageText -Message $message).Contains($Marker)) { return $true }
        }
    } catch { }
    # Quiet and queued inputs can be admitted without entering message history.
    try {
        $route = (Assert-DotbridgeSession -Config $Config -SessionId $SessionId -ReplyRoute $ReplyRoute).route
        $inbox = @(Invoke-OpenCodeApi -Config $Config -Method GET -Path "/session/$SessionId/inbox" -Directory $route.directory)
        foreach ($item in $inbox) {
            $text = [string](Get-DotbridgeProperty (Get-DotbridgeProperty $item 'payload' @{}) 'text' '')
            if ($text.Contains($Marker)) { return $true }
        }
    } catch { }
    return $false
}

function New-DotbridgeSendResult {
    param($Record, [bool] $Deduplicated)
    return @{
        requestId = [string]$Record.requestId
        idempotencyKey = [string]$Record.idempotencyKey
        sessionId = [string]$Record.sessionId
        state = [string]$Record.state
        deduplicated = $Deduplicated
        accepted = @('accepted', 'accepted-reconciled') -contains [string]$Record.state
        marker = [string]$Record.marker
        receipt = [string]$Record.receipt
        detail = [string](Get-DotbridgeProperty -Object $Record -Name 'detail' -Default '')
        retryAllowed = $false
    }
}

function Send-DotbridgeMessage {
    param(
        [Parameter(Mandatory = $true)] $Config,
        [Parameter(Mandatory = $true)] [string] $SessionId,
        [Parameter(Mandatory = $true)] [string] $Text,
        [Parameter(Mandatory = $true)] [string] $IdempotencyKey,
        [Parameter(Mandatory = $false)] [bool] $Quiet = $false,
        [Parameter(Mandatory = $false)] [string] $CorrelationId,
        [Parameter(Mandatory = $false)] $ReplyRoute = $null
    )

    if ($IdempotencyKey -notmatch '^[A-Za-z0-9._:-]{8,128}$') {
        Throw-DotbridgeError -Code 'invalid_idempotency_key' -Message 'idempotencyKey must be 8-128 safe characters.'
    }
    if ($Text.Length -gt [int]$Config.policy.maxTextChars) {
        Throw-DotbridgeError -Code 'text_too_long' -Message 'Message text exceeds the configured bound.'
    }
    $asserted = Assert-DotbridgeSession -Config $Config -SessionId $SessionId -ReplyRoute $ReplyRoute

    $requestId = Get-DotbridgeShaId -Prefix 'req_' -Material "$SessionId|$IdempotencyKey"
    $dispatchPath = Get-DotbridgeDispatchPath -Config $Config -RequestId $requestId
    $existing = Read-DotbridgeJson -Path $dispatchPath -Default $null

    if ($null -ne $existing) {
        $textHash = [Convert]::ToHexString([System.Security.Cryptography.SHA256]::HashData([System.Text.Encoding]::UTF8.GetBytes($Text))).ToLowerInvariant()
        if ([string]$existing.textSha256 -cne $textHash -or [string]$existing.directory -cne [string]$asserted.route.directory -or
            ((Get-DotbridgeProperty $existing 'quiet' $null) -is [bool] -and [bool]$existing.quiet -ne $Quiet)) {
            Throw-DotbridgeError 'idempotency_conflict' 'This idempotency key already names a different message, delivery mode, or route.'
        }
        $state = [string]$existing.state
        if (@('accepted', 'accepted-reconciled', 'delivered') -contains $state) {
            return (New-DotbridgeSendResult -Record $existing -Deduplicated $true)
        }
        if ($state -eq 'rejected') {
            return (New-DotbridgeSendResult -Record $existing -Deduplicated $true)
        }
        if ($state -in @('prepared', 'attempted', 'unknown', 'not-observed')) {
            $existing['reconciledAt'] = (Get-Date).ToUniversalTime().ToString('o')
            if (Find-DotbridgeMarker -Config $Config -SessionId $SessionId -Marker ([string]$existing.marker) -ReplyRoute $ReplyRoute) {
                $existing['state'] = 'accepted-reconciled'
                $existing['detail'] = 'Marker found after a previous timeout; not resent.'
            } else {
                $existing['state'] = 'unknown'
                $existing['detail'] = 'Marker not observed. This is not proof of nondelivery; create a new request only after inspection.'
            }
            Write-DotbridgeJson -Path $dispatchPath -Value $existing
            return (New-DotbridgeSendResult -Record $existing -Deduplicated $true)
        }
        Throw-DotbridgeError 'dispatch_state_invalid' 'The saved dispatch state is not recognized; inspect the receipt before any new request.'
    }

    $context = Assert-DotbridgeNoLoop -Config $Config -SessionId $SessionId -Text $Text -CorrelationId $CorrelationId -ReplyRoute $ReplyRoute
    $marker = "[dotbridge-out:$requestId root:$($context.rootId) hop:$($context.hop)]"
    $record = @{
        schemaVersion = 1
        requestId = $requestId
        idempotencyKey = $IdempotencyKey
        sessionId = $SessionId
        directory = [string]$asserted.route.directory
        marker = $marker
        rootId = $context.rootId
        hop = $context.hop
        textSha256 = [Convert]::ToHexString([System.Security.Cryptography.SHA256]::HashData([System.Text.Encoding]::UTF8.GetBytes($Text))).ToLowerInvariant()
        quiet = $Quiet
        state = 'prepared'
        receipt = $dispatchPath
        preparedAt = (Get-Date).ToUniversalTime().ToString('o')
        detail = ''
    }
    Write-DotbridgeJson -Path $dispatchPath -Value $record
    $record['state'] = 'attempted'
    $record['attemptedAt'] = (Get-Date).ToUniversalTime().ToString('o')
    Write-DotbridgeJson -Path $dispatchPath -Value $record

    $body = @{ text = "$marker`n$Text"; resume = (-not $Quiet); delivery = 'queue' }

    try {
        $null = Invoke-OpenCodeApi -Config $Config -Method 'POST' -Path "/session/$SessionId/prompt" -Directory ([string]$record.directory) -Body $body
        $record['state'] = 'accepted'
        $record['acceptedAt'] = (Get-Date).ToUniversalTime().ToString('o')
        $record['detail'] = 'Enqueued only; processing and completion are not implied.'
    } catch {
        $status = [int](Get-DotbridgeProperty -Object (Get-DotbridgeExceptionData -Exception $_.Exception) -Name 'status' -Default 0)
        if ($status -ge 400 -and $status -lt 500 -and $status -ne 408 -and $status -ne 429) {
            $record['state'] = 'rejected'
            $record['detail'] = "Rejected by OpenCode with HTTP $status."
        } else {
            $record['state'] = 'unknown'
            if (Find-DotbridgeMarker -Config $Config -SessionId $SessionId -Marker $marker -ReplyRoute $ReplyRoute) {
                $record['state'] = 'accepted-reconciled'
                $record['detail'] = 'Marker found after timeout; accepted without retry.'
            } else {
                $record['detail'] = 'Transport outcome unknown. Marker not observed; no retry was attempted.'
            }
        }
    }
    $record['updatedAt'] = (Get-Date).ToUniversalTime().ToString('o')
    Write-DotbridgeJson -Path $dispatchPath -Value $record
    return (New-DotbridgeSendResult -Record $record -Deduplicated $false)
}

function Reconcile-DotbridgeMessage {
    param(
        [Parameter(Mandatory = $true)] $Config,
        [Parameter(Mandatory = $true)] [string] $SessionId,
        [Parameter(Mandatory = $true)] [string] $IdempotencyKey
    )
    $null = Assert-DotbridgeSession -Config $Config -SessionId $SessionId
    $requestId = Get-DotbridgeShaId -Prefix 'req_' -Material "$SessionId|$IdempotencyKey"
    $dispatchPath = Get-DotbridgeDispatchPath -Config $Config -RequestId $requestId
    $record = Read-DotbridgeJson -Path $dispatchPath -Default $null
    if ($null -eq $record) {
        Throw-DotbridgeError -Code 'dispatch_not_found' -Message 'No durable dispatch receipt exists for that idempotency key.'
    }
    if ([string]$record.state -in @('accepted', 'accepted-reconciled', 'delivered', 'rejected')) {
        # A bounded history window rolling over cannot revoke a durable receipt.
        return (New-DotbridgeSendResult -Record $record -Deduplicated $true)
    }
    if (Find-DotbridgeMarker -Config $Config -SessionId $SessionId -Marker ([string]$record.marker)) {
        $record['state'] = 'accepted-reconciled'
        $record['detail'] = 'Marker found during reconciliation.'
    } else {
        $record['state'] = 'not-observed'
        $record['detail'] = 'Marker not observed. Nondelivery is not proven; do not resend blindly.'
    }
    $record['reconciledAt'] = (Get-Date).ToUniversalTime().ToString('o')
    Write-DotbridgeJson -Path $dispatchPath -Value $record
    return (New-DotbridgeSendResult -Record $record -Deduplicated $true)
}

function Get-DotbridgeReadResult {
    param($Config, [string] $SessionId, [int] $Limit = 0)
    $maximum = [int]$Config.policy.maxReadMessages
    if ($Limit -lt 1 -or $Limit -gt $maximum) { $Limit = $maximum }
    $messages = @(Get-DotbridgeSessionMessages -Config $Config -SessionId $SessionId -Limit $Limit)
    $maxChars = [int]$Config.policy.maxReadChars
    $items = @()
    $skippedOutbound = 0
    foreach ($message in $messages) {
        $messageText = Get-DotbridgeMessageText -Message $message
        if ($messageText -match '\[dotbridge-out:') {
            $skippedOutbound++
            continue
        }
        $info = Get-DotbridgeProperty -Object $message -Name 'info' -Default @{}
        $infoAttributes = Get-DotbridgeProperty -Object $info -Name 'id' -Default ''
        $tools = @()
        foreach ($part in @(Get-DotbridgeProperty -Object $message -Name 'parts' -Default @())) {
            if ([string](Get-DotbridgeProperty -Object $part -Name 'type' -Default '') -eq 'tool') {
                $tools += @{
                    tool = [string](Get-DotbridgeProperty -Object $part -Name 'tool' -Default '')
                    status = [string](Get-DotbridgeProperty -Object (Get-DotbridgeProperty -Object $part -Name 'state' -Default @{}) -Name 'status' -Default '')
                }
            }
        }
        $errorValue = Get-DotbridgeProperty -Object $info -Name 'error' -Default $null
        $items += @{
            messageId = [string]$infoAttributes
            role = [string](Get-DotbridgeProperty -Object $info -Name 'role' -Default '')
            text = Get-DotbridgeBoundedText -Text $messageText -Maximum $maxChars
            finish = [string](Get-DotbridgeProperty -Object $info -Name 'finish' -Default '')
            errorCode = if ($errorValue) { [string](Get-DotbridgeProperty -Object $errorValue -Name 'name' -Default 'error') } else { '' }
            tools = $tools
        }
    }
    return @{ sessionId = $SessionId; count = $items.Count; skippedOutbound = $skippedOutbound; messages = $items }
}

function Get-DotbridgeLegacyEventDefinitions {
    param([Parameter(Mandatory = $true)] $Config)
    $sessionIds = @($Config.allowlist | ForEach-Object { [string]$_.sessionId })
    if ($sessionIds.Count -eq 0) { return @() }
    $inputSchema = @{
        type = 'object'
        properties = @{ sessionId = @{ type = 'string'; enum = $sessionIds; description = 'The explicitly allowlisted OpenCode session.' } }
        required = @('sessionId')
        additionalProperties = $false
    }
    $payloadSchema = @{
        type = 'object'
        properties = @{
            sessionId = @{ type = 'string' }
            messageId = @{ type = 'string' }
            kind = @{ type = 'string' }
            summary = @{ type = 'string' }
            readRef = @{ type = 'string' }
            correlationId = @{ type = 'string' }
            origin = @{ type = 'string' }
            hop = @{ type = 'integer' }
            finish = @{ type = 'string' }
            errorCode = @{ type = 'string' }
        }
        required = @('sessionId', 'messageId', 'kind', 'summary', 'readRef', 'correlationId', 'origin', 'hop')
        additionalProperties = $false
    }
    return @(
        @{ name = 'session.completion'; description = 'An allowlisted OpenCode assistant turn completed. The payload is a bounded summary and a read reference, not the transcript.'; delivery = @('webhook'); inputSchema = $inputSchema; payloadSchema = $payloadSchema }
        @{ name = 'session.question'; description = 'An allowlisted OpenCode assistant is waiting for user input. This event never grants permission or approves a request.'; delivery = @('webhook'); inputSchema = $inputSchema; payloadSchema = $payloadSchema }
        @{ name = 'session.error'; description = 'An allowlisted OpenCode assistant turn reported an error. The payload contains a bounded code and read reference, not credentials.'; delivery = @('webhook'); inputSchema = $inputSchema; payloadSchema = $payloadSchema }
    )
}

function New-DotbridgeEvent {
    param($Config, [string] $SessionId, [string] $MessageId, [string] $Kind, [string] $Summary, [string] $Finish, [string] $ErrorCode, $Context, [string] $Timestamp = '')
    $eventId = Get-DotbridgeShaId -Prefix 'evt_' -Material "$SessionId|$MessageId|$Kind"
    $correlationId = Get-DotbridgeShaId -Prefix 'corr_' -Material "$SessionId|$MessageId"
    $data = @{
        sessionId = $SessionId
        messageId = $MessageId
        kind = $Kind
        summary = Get-DotbridgeBoundedText -Text $Summary -Maximum ([int]$Config.events.summaryMaxChars)
        readRef = "session:$SessionId/message:$MessageId"
        correlationId = $correlationId
        origin = 'opencode'
        hop = [int]$Context.hop
    }
    if ($Finish) { $data['finish'] = $Finish }
    if ($ErrorCode) { $data['errorCode'] = $ErrorCode }
    if (-not $Timestamp) { $Timestamp = [DateTimeOffset]::UtcNow.ToString('o') }
    return @{
        eventId = $eventId
        name = "session.$Kind"
        timestamp = $Timestamp
        data = $data
        cursor = $null
    }
}

function Get-DotbridgeEventsForMessage {
    param($Config, [string] $SessionId, $Message)
    $info = Get-DotbridgeProperty -Object $Message -Name 'info' -Default $Message
    $role = [string](Get-DotbridgeProperty -Object $info -Name 'role' -Default '')
    if ($role -ne 'assistant') { return @() }
    $text = Get-DotbridgeMessageText -Message $Message
    if ($text -match '\[dotbridge-out:') { return @() }
    $messageId = [string](Get-DotbridgeProperty -Object $info -Name 'id' -Default '')
    if (-not $messageId) {
        $messageId = Get-DotbridgeShaId -Prefix 'msg_' -Material "$SessionId|$text|$([string](Get-DotbridgeProperty -Object $info -Name 'time' -Default @{}))"
    }
    $context = Get-DotbridgeLoopContext -Text $text -CorrelationId $null
    if ($context.hop -gt [int]$Config.policy.maxHops) { return @() }

    $time = Get-DotbridgeProperty -Object $info -Name 'time' -Default @{}
    $created = [long](Get-DotbridgeProperty -Object $time -Name 'created' -Default 0)
    $completed = [long](Get-DotbridgeProperty -Object $time -Name 'completed' -Default 0)
    $timestamp = if ($created -gt 0) { [DateTimeOffset]::FromUnixTimeMilliseconds($created).UtcDateTime.ToString('o') } else { '' }
    $completedTimestamp = if ($completed -gt 0) { [DateTimeOffset]::FromUnixTimeMilliseconds($completed).UtcDateTime.ToString('o') } else { $timestamp }
    $events = @()
    $errorValue = Get-DotbridgeProperty -Object $info -Name 'error' -Default $null
    if ($errorValue) {
        $errorCode = [string](Get-DotbridgeProperty -Object $errorValue -Name 'name' -Default 'error')
        $events += New-DotbridgeEvent -Config $Config -SessionId $SessionId -MessageId $messageId -Kind 'error' -Summary $(if ($text) { $text } else { 'Assistant reported an error.' }) -Finish '' -ErrorCode $errorCode -Context $context -Timestamp $timestamp
        return $events
    }

    $questionText = ''
    $unfinishedTool = $false
    foreach ($part in @(Get-DotbridgeProperty -Object $Message -Name 'parts' -Default @())) {
        if ([string](Get-DotbridgeProperty -Object $part -Name 'type' -Default '') -ne 'tool') { continue }
        $tool = [string](Get-DotbridgeProperty -Object $part -Name 'tool' -Default '')
        $state = Get-DotbridgeProperty -Object $part -Name 'state' -Default @{}
        $status = [string](Get-DotbridgeProperty -Object $state -Name 'status' -Default '')
        $isActive = $status -in @('pending', 'running', 'awaiting', 'input-required')
        if (-not $isActive) { continue }
        if ($tool -match '^(question|ask|askquestion|permission|elicitation)$') {
            $input = Get-DotbridgeProperty -Object $state -Name 'input' -Default @{}
            $questionText = [string](Get-DotbridgeProperty -Object $input -Name 'question' -Default (Get-DotbridgeProperty -Object $input -Name 'prompt' -Default (Get-DotbridgeProperty -Object $input -Name 'message' -Default '')))
            if (-not $questionText) { $questionText = 'Assistant is waiting for input.' }
            break
        }
        $unfinishedTool = $true
    }
    if ($questionText) {
        $events += New-DotbridgeEvent -Config $Config -SessionId $SessionId -MessageId $messageId -Kind 'question' -Summary $questionText -Finish '' -ErrorCode '' -Context $context -Timestamp $timestamp
        return $events
    }
    if ($unfinishedTool) { return @() }

    $finish = [string](Get-DotbridgeProperty -Object $info -Name 'finish' -Default '')
    if ($finish -eq 'tool-calls') { return @() }
    if ($completed -gt 0 -and $finish -in @('stop', 'length', 'content-filter')) {
        $events += New-DotbridgeEvent -Config $Config -SessionId $SessionId -MessageId $messageId -Kind 'completion' -Summary $(if ($text) { $text } else { 'Assistant turn completed.' }) -Finish $finish -ErrorCode '' -Context $context -Timestamp $completedTimestamp
    }
    return $events
}

function Read-DotbridgeSubscriptions {
    param($Config)
    $path = Get-DotbridgeStatePath -Config $Config -Child 'subscriptions.json'
    $store = Read-DotbridgeJson -Path $path -Default @{ schemaVersion = 1; subscriptions = @() }
    if (-not ($store -is [System.Collections.IDictionary])) { $store = @{ schemaVersion = 1; subscriptions = @() } }
    if (-not $store.Contains('subscriptions')) { $store['subscriptions'] = @() }
    return $store
}

function Save-DotbridgeSubscriptions {
    param($Config, $Store)
    $path = Get-DotbridgeStatePath -Config $Config -Child 'subscriptions.json'
    Write-DotbridgeJson -Path $path -Value $Store
}

function Protect-DotbridgeSecret {
    param([string] $Secret)
    $secure = ConvertTo-SecureString -String $Secret -AsPlainText -Force
    return (ConvertFrom-SecureString -SecureString $secure)
}

function Unprotect-DotbridgeSecret {
    param([string] $Protected)
    $secure = ConvertTo-SecureString -String $Protected
    $pointer = [System.Runtime.InteropServices.Marshal]::SecureStringToBSTR($secure)
    try { return [System.Runtime.InteropServices.Marshal]::PtrToStringBSTR($pointer) }
    finally { [System.Runtime.InteropServices.Marshal]::ZeroFreeBSTR($pointer) }
}

function ConvertTo-DotbridgeCanonicalJson {
    param($Value)
    if ($null -eq $Value) { return 'null' }
    if ($Value -is [string]) { return (ConvertTo-Json -InputObject $Value -Compress) }
    if ($Value -is [bool]) { if ($Value) { return 'true' } else { return 'false' } }
    if ($Value -is [int] -or $Value -is [long] -or $Value -is [double] -or $Value -is [decimal]) { return [string]$Value }
    if ($Value -is [System.Collections.IDictionary]) {
        $keys = @($Value.Keys | ForEach-Object { [string]$_ } | Sort-Object)
        $parts = @()
        foreach ($key in $keys) {
            $parts += (ConvertTo-Json -InputObject $key -Compress) + ':' + (ConvertTo-DotbridgeCanonicalJson -Value $Value[$key])
        }
        return '{' + ($parts -join ',') + '}'
    }
    if ($Value -is [System.Collections.IEnumerable]) {
        $parts = @()
        foreach ($item in $Value) { $parts += ConvertTo-DotbridgeCanonicalJson -Value $item }
        return '[' + ($parts -join ',') + ']'
    }
    return (ConvertTo-Json -InputObject $Value -Compress -Depth 20)
}

function Test-DotbridgeSecret {
    param([string] $Secret)
    if (-not $Secret -or -not $Secret.StartsWith('whsec_')) { return $false }
    try { $bytes = [Convert]::FromBase64String($Secret.Substring(6)) } catch { return $false }
    return ($bytes.Length -ge 24 -and $bytes.Length -le 64)
}

function New-DotbridgeWebhookSignature {
    param([string] $Secret, [string] $WebhookId, [long] $Timestamp, [string] $Body)
    $key = [Convert]::FromBase64String($Secret.Substring(6))
    $signed = "$WebhookId.$Timestamp.$Body"
    $hmac = [System.Security.Cryptography.HMACSHA256]::new($key)
    try {
        $hash = $hmac.ComputeHash([System.Text.Encoding]::UTF8.GetBytes($signed))
        return 'v1,' + [Convert]::ToBase64String($hash)
    } finally { $hmac.Dispose() }
}

function Test-DotbridgeConstantTimeEquals {
    param([string] $Left, [string] $Right)
    if ($null -eq $Left -or $null -eq $Right) { return $false }
    if ($Left.Length -ne $Right.Length) { return $false }
    $difference = 0
    for ($index = 0; $index -lt $Left.Length; $index++) {
        $difference = $difference -bor ([int]$Left[$index] -bxor [int]$Right[$index])
    }
    return ($difference -eq 0)
}

function Test-DotbridgePrivateAddress {
    param([System.Net.IPAddress] $Address)
    if ($Address.AddressFamily -eq [System.Net.Sockets.AddressFamily]::InterNetwork) {
        $bytes = $Address.GetAddressBytes()
        if ($bytes[0] -eq 10 -or $bytes[0] -eq 127 -or $bytes[0] -eq 0) { return $true }
        if ($bytes[0] -eq 169 -and $bytes[1] -eq 254) { return $true }
        if ($bytes[0] -eq 172 -and $bytes[1] -ge 16 -and $bytes[1] -le 31) { return $true }
        if ($bytes[0] -eq 192 -and $bytes[1] -eq 168) { return $true }
        if ($bytes[0] -eq 100 -and $bytes[1] -ge 64 -and $bytes[1] -le 127) { return $true }
        if ($bytes[0] -eq 192 -and $bytes[1] -eq 0 -and $bytes[2] -eq 0) { return $true }
        if ($bytes[0] -eq 198 -and $bytes[1] -ge 18 -and $bytes[1] -le 19) { return $true }
        if ($bytes[0] -ge 224) { return $true }
        return $false
    }
    if ($Address.AddressFamily -eq [System.Net.Sockets.AddressFamily]::InterNetworkV6) {
        if ($Address.IsIPv6LinkLocal -or $Address.IsIPv6SiteLocal -or $Address.IsIPv6Multicast -or $Address.IsIPv6Loopback) { return $true }
        $bytes = $Address.GetAddressBytes()
        if (($bytes[0] -band 0xFE) -eq 0xFC) { return $true }
        if ($Address.Equals([System.Net.IPAddress]::IPv6Any)) { return $true }
        if ($Address.IsIPv4MappedToIPv6) { return (Test-DotbridgePrivateAddress -Address $Address.MapToIPv4()) }
        return $false
    }
    return $true
}

function Test-DotbridgeCallbackUrl {
    param($Config, [string] $Url)
    $mode = [string]$Config.events.callbackMode
    if ($mode -eq 'disabled') {
        return @{ ok = $false; reason = 'callback_delivery_not_activated' }
    }
    try { $uri = [uri]$Url } catch { return @{ ok = $false; reason = 'invalid_url' } }
    if (-not $uri.IsAbsoluteUri -or $uri.UserInfo -or $uri.Fragment) { return @{ ok = $false; reason = 'invalid_url' } }
    if ($mode -eq 'mock') {
        if (-not [bool]$Config.events.allowLoopbackCallbacks) { return @{ ok = $false; reason = 'loopback_disallowed' } }
        if ($uri.Scheme -ne 'http' -and $uri.Scheme -ne 'https') { return @{ ok = $false; reason = 'invalid_scheme' } }
        $hostName = $uri.Host
        $isLoopback = $hostName -eq 'localhost' -or $hostName -eq '127.0.0.1' -or $hostName -eq '::1'
        if (-not $isLoopback) { return @{ ok = $false; reason = 'mock_requires_loopback' } }
        return @{ ok = $true; uri = $uri; mode = 'mock' }
    }
    if ($mode -eq 'https') {
        if ($uri.Scheme -ne 'https') { return @{ ok = $false; reason = 'invalid_scheme' } }
        return @{ ok = $true; uri = $uri; mode = 'https' }
    }
    return @{ ok = $false; reason = 'invalid_callback_mode' }
}

function Initialize-DotbridgeHttpsTransport {
    param()
    $type = 'OpenCodeDotbridge.CallbackV1.Transport' -as [type]
    if ($null -eq $type) {
        Add-Type -Path (Join-Path $PSScriptRoot 'PinnedHttps.cs') -ErrorAction Stop
        $type = 'OpenCodeDotbridge.CallbackV1.Transport' -as [type]
    }
    if ($null -eq $type) { throw 'HTTPS transport type is unavailable.' }
    return $type
}

function Invoke-DotbridgeHttpPost {
    param($Config, [string] $Url, [hashtable] $Headers, [byte[]] $BodyBytes)
    $mode = [string]$Config.events.callbackMode
    if ($mode -eq 'https') {
        try {
            $null = Initialize-DotbridgeHttpsTransport
            $result = [OpenCodeDotbridge.CallbackV1.Transport]::Post($Url, $Headers, $BodyBytes, [int]$Config.events.deliveryTimeoutSeconds)
            return @{ ok = [bool]$result.ok; status = [int]$result.status; content = [string]$result.content; reason = [string]$result.reason }
        } catch {
            return @{ ok = $false; status = 0; content = ''; reason = 'https_transport_unavailable' }
        }
    }
    if ($mode -ne 'mock') {
        return @{ ok = $false; status = 0; content = ''; reason = 'callback_delivery_not_activated' }
    }
    $parameters = @{
        Uri = $Url
        Method = 'POST'
        Headers = $Headers
        Body = $BodyBytes
        ContentType = 'application/json'
        TimeoutSec = [int]$Config.events.deliveryTimeoutSeconds
        MaximumRedirection = 0
        SkipHttpErrorCheck = $true
        NoProxy = $true
    }
    try {
        $response = Invoke-WebRequest @parameters
        return @{ ok = ([int]$response.StatusCode -ge 200 -and [int]$response.StatusCode -lt 300); status = [int]$response.StatusCode; content = [string]$response.Content; reason = '' }
    } catch {
        return @{ ok = $false; status = 0; content = ''; reason = 'timeout_or_network' }
    }
}

function Invoke-DotbridgeVerification {
    param($Config, $Subscription, [string] $Secret)
    $challenge = 'ch_' + [guid]::NewGuid().ToString('N')
    $body = @{ type = 'verification'; challenge = $challenge } | ConvertTo-Json -Depth 10 -Compress
    $bodyBytes = [System.Text.Encoding]::UTF8.GetBytes($body)
    $timestamp = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()
    $webhookId = 'msg_verification_' + [guid]::NewGuid().ToString('N')
    $headers = @{
        'webhook-id' = $webhookId
        'webhook-timestamp' = [string]$timestamp
        'webhook-signature' = New-DotbridgeWebhookSignature -Secret $Secret -WebhookId $webhookId -Timestamp $timestamp -Body $body
        'X-MCP-Subscription-Id' = [string]$Subscription.id
    }
    $result = Invoke-DotbridgeHttpPost -Config $Config -Url ([string]$Subscription.url) -Headers $headers -BodyBytes $bodyBytes
    if (-not $result.ok) {
        return @{ ok = $false; reason = if ($result.reason) { $result.reason } else { "status_$($result.status)" } }
    }
    try { $payload = $result.content | ConvertFrom-Json -AsHashtable -Depth 10 -DateKind String } catch { return @{ ok = $false; reason = 'challenge_invalid' } }
    $returned = [string](Get-DotbridgeProperty -Object $payload -Name 'challenge' -Default '')
    if (-not (Test-DotbridgeConstantTimeEquals -Left $challenge -Right $returned)) {
        return @{ ok = $false; reason = 'challenge_failed' }
    }
    return @{ ok = $true; reason = '' }
}

function Subscribe-DotbridgeEvent {
    param($Config, [string] $Principal, $Params)
    if (-not [bool]$Config.events.enabled) {
        Throw-DotbridgeError -Code 'events_disabled' -Message 'MCP Events are disabled in the local configuration.'
    }
    $name = [string](Get-DotbridgeProperty -Object $Params -Name 'name' -Default '')
    $arguments = Get-DotbridgeProperty -Object $Params -Name 'arguments' -Default @{}
    $delivery = Get-DotbridgeProperty -Object $Params -Name 'delivery' -Default @{}
    $mode = [string](Get-DotbridgeProperty -Object $delivery -Name 'mode' -Default '')
    $url = [string](Get-DotbridgeProperty -Object $delivery -Name 'url' -Default '')
    $secret = [string](Get-DotbridgeProperty -Object $delivery -Name 'secret' -Default '')

    $definition = @(Get-DotbridgeEventDefinitions -Config $Config | Where-Object { $_.name -eq $name })
    if ($definition.Count -ne 1) {
        Throw-DotbridgeError -Code 'invalid_params' -Message 'Unknown event name.'
    }
    $null = ($arguments | ConvertTo-Json -Depth 20 -Compress) | Test-Json -Schema ($definition[0].inputSchema | ConvertTo-Json -Depth 20 -Compress) -ErrorAction Stop
    if ($mode -ne 'webhook') {
        Throw-DotbridgeError -Code 'invalid_params' -Message 'Only webhook delivery is supported.'
    }
    if (-not (Test-DotbridgeSecret -Secret $secret)) {
        Throw-DotbridgeError -Code 'invalid_params' -Message 'The signing secret must be whsec_ plus a base64 value decoding to 24-64 bytes.'
    }
    $sessionId = [string](Get-DotbridgeProperty -Object $arguments -Name 'sessionId' -Default '')
    if ($name -ceq 'message.to_dot') {
        if ($sessionId) {
            $codex = @((Get-DotbridgeProperty $Config.messaging 'codexSources' @()) | Where-Object { [string]$_.sessionId -ceq $sessionId })
            $copilot = @((Get-DotbridgeProperty -Object (Get-DotbridgeProperty $Config 'messaging' @{}) -Name 'copilotSources' -Default @()) | Where-Object { [string]$_.sessionId -ceq $sessionId })
            if ($codex.Count -eq 1) {
                $null = Get-DotbridgeSourceRoute -Config $Config -SessionId $sessionId -Harness codex
            } elseif ($copilot.Count -eq 1) {
                $null = Get-DotbridgeSourceRoute -Config $Config -SessionId $sessionId -Harness copilot
            } elseif ([string](Get-DotbridgeProperty $Config.messaging 'sourcePolicy' 'pinned') -ne 'all-sessions') {
                $null = Get-DotbridgeSourceRoute -Config $Config -SessionId $sessionId
            }
        }
    } else {
        $null = Get-DotbridgeAllowedRoute -Config $Config -SessionId $sessionId
    }
    $urlCheck = Test-DotbridgeCallbackUrl -Config $Config -Url $url
    if (-not $urlCheck.ok) {
        Throw-DotbridgeError -Code 'callback_endpoint_error' -Message 'The callback URL is not permitted for this local mode.' -Data @{ reason = $urlCheck.reason }
    }

    $ttlMs = Get-DotbridgeProperty -Object $Params -Name 'ttlMs' -Default $null
    $ttlSeconds = [int]$Config.events.defaultTtlSeconds
    if ($null -ne $ttlMs) {
        $ttlSeconds = [int]([math]::Floor([double]$ttlMs / 1000))
        if ($ttlSeconds -lt 60) { $ttlSeconds = 60 }
    }
    if ($ttlSeconds -gt [int]$Config.events.maxTtlSeconds) { $ttlSeconds = [int]$Config.events.maxTtlSeconds }
    $canonicalArguments = ConvertTo-DotbridgeCanonicalJson -Value $arguments
    $subscriptionId = Get-DotbridgeShaId -Prefix 'sub_' -Material "$Principal|$url|$name|$canonicalArguments"
    $store = Read-DotbridgeSubscriptions -Config $Config
    $subscriptions = @($store['subscriptions'])
    $existing = $subscriptions | Where-Object { [string]$_.id -eq $subscriptionId } | Select-Object -First 1
    $now = [DateTimeOffset]::UtcNow
    $refreshBefore = $now.AddSeconds($ttlSeconds).ToString('o')

    $subscription = @{
        id = $subscriptionId
        principal = $Principal
        name = $name
        arguments = $arguments
        url = $url
        secretProtected = Protect-DotbridgeSecret -Secret $secret
        active = $true
        createdAt = $now.ToString('o')
        updatedAt = $now.ToString('o')
        refreshBefore = $refreshBefore
        verifiedAt = ''
        verificationUrl = ''
    }

    $needsVerification = $true
    if ($null -ne $existing) {
        $subscription['createdAt'] = [string]$existing.createdAt
        $sameUrl = [string]$existing.url -eq $url
        $sameSecret = $false
        try { $sameSecret = Test-DotbridgeConstantTimeEquals -Left (Unprotect-DotbridgeSecret -Protected ([string]$existing.secretProtected)) -Right $secret } catch { }
        if ($sameUrl -and $sameSecret -and [string]$existing.verifiedAt) {
            try {
                $verifiedAt = [DateTimeOffset]::Parse([string]$existing.verifiedAt)
                if (($now - $verifiedAt).TotalSeconds -lt [int]$Config.events.verificationCacheSeconds) { $needsVerification = $false }
            } catch { }
        }
        if (-not $needsVerification) {
            $subscription['verifiedAt'] = [string]$existing.verifiedAt
            $subscription['verificationUrl'] = [string]$existing.verificationUrl
        }
    }

    if ($needsVerification) {
        $verification = Invoke-DotbridgeVerification -Config $Config -Subscription $subscription -Secret $secret
        if (-not $verification.ok) {
            Throw-DotbridgeError -Code 'callback_endpoint_error' -Message 'The callback endpoint did not verify.' -Data @{ reason = $verification.reason }
        }
        $subscription['verifiedAt'] = $now.ToString('o')
        $subscription['verificationUrl'] = $url
    }

    if ($null -ne $existing) {
        $subscriptions = @($subscriptions | Where-Object { [string]$_.id -ne $subscriptionId })
    }
    $subscriptions += $subscription
    $store['subscriptions'] = @($subscriptions)
    Save-DotbridgeSubscriptions -Config $Config -Store $store

    return @{ id = $subscriptionId; refreshBefore = $refreshBefore; cursor = $null; truncated = $false }
}

function Unsubscribe-DotbridgeEvent {
    param($Config, [string] $Principal, $Params)
    $name = [string](Get-DotbridgeProperty -Object $Params -Name 'name' -Default '')
    $arguments = Get-DotbridgeProperty -Object $Params -Name 'arguments' -Default @{}
    $delivery = Get-DotbridgeProperty -Object $Params -Name 'delivery' -Default @{}
    $url = [string](Get-DotbridgeProperty -Object $delivery -Name 'url' -Default '')
    $canonicalArguments = ConvertTo-DotbridgeCanonicalJson -Value $arguments
    $subscriptionId = Get-DotbridgeShaId -Prefix 'sub_' -Material "$Principal|$url|$name|$canonicalArguments"
    $store = Read-DotbridgeSubscriptions -Config $Config
    $found = $false
    $updated = @()
    foreach ($subscription in @($store['subscriptions'])) {
        if ([string]$subscription.id -eq $subscriptionId) {
            $subscription['active'] = $false
            $subscription['updatedAt'] = (Get-Date).ToUniversalTime().ToString('o')
            $found = $true
        }
        $updated += $subscription
    }
    if ($found) {
        $store['subscriptions'] = @($updated)
        Save-DotbridgeSubscriptions -Config $Config -Store $store
    }
    return @{}
}

function Get-DotbridgeActiveSubscriptions {
    param($Config)
    $store = Read-DotbridgeSubscriptions -Config $Config
    $now = [DateTimeOffset]::UtcNow
    return @($store['subscriptions'] | Where-Object {
        [bool]$_.active -and
        (-not $_.refreshBefore -or [DateTimeOffset]::Parse([string]$_.refreshBefore) -gt $now)
    })
}

function Invoke-DotbridgeLegacyPoll {
    param($Config)
    $mutex = Enter-DotbridgeMutex -Config $Config -Name 'events'
    try {
        $outbox = Get-DotbridgeStatePath -Config $Config -Child 'outbox'
        Ensure-DotbridgeDirectory -Path $outbox
        $seenPath = Get-DotbridgeStatePath -Config $Config -Child 'seen-events.json'
        $seen = Read-DotbridgeJson -Path $seenPath -Default @{}
        if (-not ($seen -is [System.Collections.IDictionary])) { $seen = @{} }
        $subscriptions = @(Get-DotbridgeActiveSubscriptions -Config $Config)
        $created = 0
        $skipped = 0
        $now = [DateTimeOffset]::UtcNow

        foreach ($entry in @($Config.allowlist)) {
            $sessionId = [string]$entry.sessionId
            try { $messages = @(Get-DotbridgeSessionMessages -Config $Config -SessionId $sessionId -Limit ([int]$Config.events.pollLimit)) }
            catch { continue }
            foreach ($message in $messages) {
                foreach ($event in @(Get-DotbridgeEventsForMessage -Config $Config -SessionId $sessionId -Message $message)) {
                    if ($seen.Contains($event.eventId)) { $skipped++; continue }
                    $seen[$event.eventId] = @{ firstSeen = $now.ToString('o'); name = $event.name; messageId = $event.data.messageId }
                    foreach ($subscription in $subscriptions) {
                        if ([string]$subscription.name -ne [string]$event.name) { continue }
                        $argumentSession = [string](Get-DotbridgeProperty -Object $subscription.arguments -Name 'sessionId' -Default '')
                        if ($argumentSession -ne $sessionId) { continue }
                        $path = Join-Path $outbox "$($event.eventId)__$([string]$subscription.id).json"
                        if (Test-Path -LiteralPath $path) { continue }
                        $record = @{
                            schemaVersion = 1
                            eventId = $event.eventId
                            subscriptionId = [string]$subscription.id
                            event = $event
                            state = 'pending'
                            attempts = 0
                            nextAttemptAt = $now.ToString('o')
                            createdAt = $now.ToString('o')
                            updatedAt = $now.ToString('o')
                        }
                        Write-DotbridgeJson -Path $path -Value $record
                        $created++
                    }
                }
            }
        }

        $retentionCutoff = $now.AddDays(-[int]$Config.events.retentionDays)
        $pruned = @{}
        foreach ($key in @($seen.Keys)) {
            try {
                if ([DateTimeOffset]::Parse([string]$seen[$key].firstSeen) -ge $retentionCutoff) { $pruned[$key] = $seen[$key] }
            } catch { }
        }
        Write-DotbridgeJson -Path $seenPath -Value $pruned
        return @{ created = $created; skipped = $skipped; subscriptions = $subscriptions.Count }
    } finally { Exit-DotbridgeMutex -Mutex $mutex }
}

function Send-DotbridgeWebhook {
    param($Config, $Subscription, $Event)
    $urlCheck = Test-DotbridgeCallbackUrl -Config $Config -Url ([string]$Subscription.url)
    if (-not $urlCheck.ok) { return @{ ok = $false; status = 0; reason = $urlCheck.reason; permanent = $true } }
    $body = $Event | ConvertTo-Json -Depth 30 -Compress
    $bodyBytes = [System.Text.Encoding]::UTF8.GetBytes($body)
    if ($bodyBytes.Length -gt 256 * 1024) { return @{ ok = $false; status = 0; reason = 'payload_too_large'; permanent = $true } }
    $secret = Unprotect-DotbridgeSecret -Protected ([string]$Subscription.secretProtected)
    $timestamp = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()
    $headers = @{
        'webhook-id' = [string]$Event.eventId
        'webhook-timestamp' = [string]$timestamp
        'webhook-signature' = New-DotbridgeWebhookSignature -Secret $secret -WebhookId ([string]$Event.eventId) -Timestamp $timestamp -Body $body
        'X-MCP-Subscription-Id' = [string]$Subscription.id
    }
    $result = Invoke-DotbridgeHttpPost -Config $Config -Url ([string]$Subscription.url) -Headers $headers -BodyBytes $bodyBytes
    $permanent = ($result.status -ge 400 -and $result.status -lt 500 -and $result.status -ne 408 -and $result.status -ne 429)
    return @{ ok = $result.ok; status = $result.status; reason = $result.reason; permanent = $permanent }
}

function Invoke-DotbridgeDelivery {
    param($Config, [switch] $IgnoreSchedule)
    $mutex = Enter-DotbridgeMutex -Config $Config -Name 'events'
    try {
        $outbox = Get-DotbridgeStatePath -Config $Config -Child 'outbox'
        Ensure-DotbridgeDirectory -Path $outbox
        $store = Read-DotbridgeSubscriptions -Config $Config
        $subscriptions = @($store['subscriptions'])
        $now = [DateTimeOffset]::UtcNow
        $delivered = 0
        $failed = 0
        $retried = 0
        $cancelled = 0
        foreach ($file in @(Get-ChildItem -LiteralPath $outbox -Filter '*.json' -File -ErrorAction SilentlyContinue)) {
            $record = Read-DotbridgeJson -Path $file.FullName -Default $null
            if ($null -eq $record) { continue }
            if (@('delivered', 'failed', 'cancelled') -contains [string]$record.state) { continue }
            if (-not $IgnoreSchedule -and $record.nextAttemptAt -and [DateTimeOffset]::Parse([string]$record.nextAttemptAt) -gt $now) { continue }
            $subscription = $subscriptions | Where-Object { [string]$_.id -eq [string]$record.subscriptionId } | Select-Object -First 1
            $expired = $false
            if ($null -ne $subscription -and $subscription.refreshBefore) {
                try { $expired = [DateTimeOffset]::Parse([string]$subscription.refreshBefore) -le $now } catch { }
            }
            if ($null -eq $subscription -or -not [bool]$subscription.active -or $expired) {
                $record['state'] = 'cancelled'
                $record['detail'] = 'Subscription is inactive or expired.'
                $record['updatedAt'] = $now.ToString('o')
                Write-DotbridgeJson -Path $file.FullName -Value $record
                $cancelled++
                continue
            }
            $result = Send-DotbridgeWebhook -Config $Config -Subscription $subscription -Event $record.event
            $record['attempts'] = [int]$record.attempts + 1
            $record['lastStatus'] = $result.status
            $record['lastReason'] = $result.reason
            if ($result.ok) {
                $record['state'] = 'delivered'
                $record['deliveredAt'] = $now.ToString('o')
                $delivered++
            } elseif ($result.permanent -or [int]$record.attempts -ge [int]$Config.events.maxAttempts) {
                $record['state'] = 'failed'
                $record['detail'] = 'Callback delivery failed.'
                $failed++
            } else {
                $backoff = [math]::Min(300, [math]::Pow(2, [int]$record.attempts) * 5)
                $record['state'] = 'pending'
                $record['nextAttemptAt'] = $now.AddSeconds($backoff).ToString('o')
                $record['detail'] = 'Callback delivery will be retried with the same eventId.'
                $retried++
            }
            $record['updatedAt'] = $now.ToString('o')
            Write-DotbridgeJson -Path $file.FullName -Value $record
        }
        return @{ delivered = $delivered; failed = $failed; retried = $retried; cancelled = $cancelled }
    } finally { Exit-DotbridgeMutex -Mutex $mutex }
}

function Invoke-DotbridgeTick {
    param($Config)
    $poll = Invoke-DotbridgePoll -Config $Config
    $delivery = Invoke-DotbridgeDelivery -Config $Config
    return @{ poll = $poll; delivery = $delivery }
}

function New-DotbridgeToolError {
    param([string] $Message, [hashtable] $Data = @{})
    return @{
        content = @(@{ type = 'text'; text = $Message })
        structuredContent = @{ error = $Message; data = $Data }
        isError = $true
    }
}

function Invoke-DotbridgeTool {
    param($Config, [string] $Name, $Arguments)
    if ($Name -in @('message_read','message_reply')) {
        return Invoke-DotbridgeExplicitTool -Config $Config -Role dot -Name $Name -Arguments $Arguments
    }
    try {
        switch ($Name) {
            'sessions_list' {
                $sessions = @(Get-DotbridgeAllowedSessions -Config $Config)
                $result = @{ sessions = $sessions; allowlistOnly = $true }
            }
            'session_read' {
                $sessionId = [string](Get-DotbridgeProperty -Object $Arguments -Name 'sessionId' -Default '')
                $limit = [int](Get-DotbridgeProperty -Object $Arguments -Name 'limit' -Default 0)
                $result = Get-DotbridgeReadResult -Config $Config -SessionId $sessionId -Limit $limit
            }
            'session_send' {
                $sessionId = [string](Get-DotbridgeProperty -Object $Arguments -Name 'sessionId' -Default '')
                $text = [string](Get-DotbridgeProperty -Object $Arguments -Name 'text' -Default '')
                $idempotencyKey = [string](Get-DotbridgeProperty -Object $Arguments -Name 'idempotencyKey' -Default '')
                $quiet = [bool](Get-DotbridgeProperty -Object $Arguments -Name 'quiet' -Default $false)
                $correlationId = [string](Get-DotbridgeProperty -Object $Arguments -Name 'correlationId' -Default '')
                if ([string]::IsNullOrWhiteSpace($text)) { return (New-DotbridgeToolError -Message 'text is required.') }
                $result = Send-DotbridgeMessage -Config $Config -SessionId $sessionId -Text $text -IdempotencyKey $idempotencyKey -Quiet $quiet -CorrelationId $correlationId
                if ($result.state -eq 'rejected') { return (New-DotbridgeToolError -Message 'OpenCode rejected the message.' -Data $result) }
            }
            'session_reconcile' {
                $sessionId = [string](Get-DotbridgeProperty -Object $Arguments -Name 'sessionId' -Default '')
                $idempotencyKey = [string](Get-DotbridgeProperty -Object $Arguments -Name 'idempotencyKey' -Default '')
                $result = Reconcile-DotbridgeMessage -Config $Config -SessionId $sessionId -IdempotencyKey $idempotencyKey
            }
            default {
                Throw-DotbridgeError -Code 'unknown_tool' -Message "Unknown tool: $Name"
            }
        }
        return @{
            content = @(@{ type = 'text'; text = ($result | ConvertTo-Json -Depth 30 -Compress) })
            structuredContent = $result
            isError = $false
        }
    } catch {
        return (New-DotbridgeToolError -Message $_.Exception.Message -Data @{ code = (Get-DotbridgeExceptionCode -Exception $_.Exception); detail = (Get-DotbridgeExceptionData -Exception $_.Exception) })
    }
}

function Get-DotbridgeLegacyToolDefinitions {
    param($Config)
    $sessionIds = @($Config.allowlist | ForEach-Object { [string]$_.sessionId })
    if ($sessionIds.Count -eq 0) { return @() }
    $sessionSchema = @{ type = 'string'; enum = $sessionIds }
    return @(
        @{
            name = 'sessions_list'
            annotations = @{readOnlyHint=$true;destructiveHint=$false;idempotentHint=$true;openWorldHint=$true}
            description = 'List only the explicitly allowlisted OpenCode sessions. Never discovers or returns other sessions.'
            inputSchema = @{ type = 'object'; properties = @{}; additionalProperties = $false }
        }
        @{
            name = 'session_read'
            annotations = @{readOnlyHint=$true;destructiveHint=$false;idempotentHint=$true;openWorldHint=$true}
            description = 'Read a bounded recent window from one explicitly allowlisted session.'
            inputSchema = @{
                type = 'object'
                properties = @{ sessionId = $sessionSchema; limit = @{ type = 'integer'; minimum = 1; maximum = [int]$Config.policy.maxReadMessages } }
                required = @('sessionId')
                additionalProperties = $false
            }
        }
        @{
            name = 'session_send'
            annotations = @{readOnlyHint=$false;destructiveHint=$true;idempotentHint=$true;openWorldHint=$true}
            description = 'Send one bounded message to one explicitly allowlisted session. Requires an idempotency key; retries are never automatic.'
            inputSchema = @{
                type = 'object'
                properties = @{
                    sessionId = $sessionSchema
                    text = @{ type = 'string'; minLength = 1; maxLength = [int]$Config.policy.maxTextChars }
                    idempotencyKey = @{ type = 'string'; minLength = 8; maxLength = 128 }
                    quiet = @{ type = 'boolean' }
                    correlationId = @{ type = 'string'; maxLength = 96 }
                }
                required = @('sessionId', 'text', 'idempotencyKey')
                additionalProperties = $false
            }
        }
        @{
            name = 'session_reconcile'
            annotations = @{readOnlyHint=$false;destructiveHint=$false;idempotentHint=$true;openWorldHint=$true}
            description = 'Check a durable dispatch marker after a timeout or restart. Does not resend.'
            inputSchema = @{
                type = 'object'
                properties = @{ sessionId = $sessionSchema; idempotencyKey = @{ type = 'string'; minLength = 8; maxLength = 128 } }
                required = @('sessionId', 'idempotencyKey')
                additionalProperties = $false
            }
        }
    )
}

function Invoke-DotbridgeMcpRequest {
    param($Config, $Request, [string] $Principal = 'local', [ValidateSet('2026-07-28','2025-11-25')][string]$ProtocolVersion='2026-07-28')
    $id = Get-DotbridgeProperty -Object $Request -Name 'id' -Default $null
    $method = [string](Get-DotbridgeProperty -Object $Request -Name 'method' -Default '')
    $params = Get-DotbridgeProperty -Object $Request -Name 'params' -Default @{}
    try {
        if ($ProtocolVersion -ceq '2025-11-25' -and ($method -eq 'server/discover' -or $method.StartsWith('events/',[StringComparison]::Ordinal))) {
            Throw-DotbridgeError -Code 'method_not_found' -Message 'The standard tool-calling dialect does not expose custom event methods.'
        }
        switch ($method) {
            'initialize' {
                $capabilities = @{tools=@{}}
                if ($ProtocolVersion -ceq $script:ProtocolVersion) { $capabilities.events=@{} }
                $result = @{
                    protocolVersion = $ProtocolVersion
                    capabilities = $capabilities
                    serverInfo = @{ name = 'dotbridge'; version = $script:ServerVersion }
                    instructions = 'Management tools use explicit pins; explicit source messages are separately enrolled and origin-isolated. Reply delivery modes depend on the harness. Questions and permission events never grant permission; event payloads are bounded summaries.'
                }
            }
            'server/discover' {
                $result = @{
                    resultType = 'complete'
                    supportedVersions = @(Get-DotbridgeProtocolVersions)
                    capabilities = @{ tools = @{}; events = @{} }
                    serverInfo = @{ name = 'dotbridge'; version = $script:ServerVersion }
                }
            }
            'tools/list' {
                $tools = if ($ProtocolVersion -ceq '2025-11-25') {
                    @(Get-DotbridgeLegacyToolDefinitions -Config $Config)
                } else { @(Get-DotbridgeToolDefinitions -Config $Config) }
                $result = @{ tools = @($tools) }
            }
            'tools/call' {
                $name = [string](Get-DotbridgeProperty -Object $params -Name 'name' -Default '')
                if ($ProtocolVersion -ceq '2025-11-25' -and $name -cnotin @('sessions_list','session_read','session_send','session_reconcile')) {
                    Throw-DotbridgeError -Code 'unknown_tool' -Message 'The standard dialect exposes only explicitly pinned management tools, not native recipient/source tools.'
                }
                $arguments = Get-DotbridgeProperty -Object $params -Name 'arguments' -Default @{}
                $result = Invoke-DotbridgeTool -Config $Config -Name $name -Arguments $arguments
            }
            'events/list' {
                $result = @{ events = @(Get-DotbridgeEventDefinitions -Config $Config) }
            }
            'events/subscribe' {
                $result = Subscribe-DotbridgeEvent -Config $Config -Principal $Principal -Params $params
            }
            'events/unsubscribe' {
                $result = Unsubscribe-DotbridgeEvent -Config $Config -Principal $Principal -Params $params
            }
            'ping' { $result = @{} }
            'resources/list' { $result = @{ resources = @() } }
            'prompts/list' { $result = @{ prompts = @() } }
            'notifications/initialized' { return $null }
            default {
                Throw-DotbridgeError -Code 'method_not_found' -Message "Unsupported MCP method: $method"
            }
        }
        if ($null -eq $id) { return $null }
        return @{ jsonrpc = '2.0'; id = $id; result = $result }
    } catch {
        $code = Get-DotbridgeExceptionCode -Exception $_.Exception
        $jsonRpcCode = switch ($code) {
            'method_not_found' { -32601 }
            'invalid_params' { -32602 }
            'unknown_tool' { -32602 }
            'callback_endpoint_error' { -32015 }
            default { -32603 }
        }
        return @{
            jsonrpc = '2.0'
            id = $id
            error = @{
                code = $jsonRpcCode
                message = $_.Exception.Message
                data = @{ code = $code; detail = (Get-DotbridgeExceptionData -Exception $_.Exception) }
            }
        }
    }
}

function Invoke-DotbridgeMcpMessage {
    param($Config, $Message, [string] $Principal = 'local', [ValidateSet('2026-07-28','2025-11-25')][string]$ProtocolVersion='2026-07-28')
    if ($Message -is [System.Collections.IList]) {
        $responses = @()
        foreach ($item in $Message) {
            $response = Invoke-DotbridgeMcpRequest -Config $Config -Request $item -Principal $Principal -ProtocolVersion $ProtocolVersion
            if ($null -ne $response) { $responses += $response }
        }
        return $responses
    }
    return (Invoke-DotbridgeMcpRequest -Config $Config -Request $Message -Principal $Principal -ProtocolVersion $ProtocolVersion)
}

. (Join-Path $PSScriptRoot 'CopilotSource.ps1')
. (Join-Path $PSScriptRoot 'ExplicitMessaging.ps1')
. (Join-Path $PSScriptRoot 'McpProtocol.ps1')
Export-ModuleMember -Function *


