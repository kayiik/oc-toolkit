[CmdletBinding()]
param(
    [Parameter(Position = 0)]
    [ValidateSet('help', 'init', 'init-new', 'succeed', 'discover', 'adopt', 'new', 'send', 'send-session', 'reconcile', 'status', 'read', 'monitor', 'attach', 'abort', 'lane-status', 'run-detached', 'receipt', 'cleanup', 'verify-route', 'activity', 'assign', 'report', 'report-retry', 'report-reconcile', 'assignment-status', 'assignment-reconcile', 'assignment-stop', 'assignment-close', 'assignment-handoff', 'evidence-release', 'lane-control', 'lane-pause', 'lane-takeover', 'lane-return', 'lane-resume', 'lane-close', 'task-ack', 'task-ask', 'task-answer', 'task-waive', 'task-pause', 'task-resume', 'task-accept', 'handoff-accept')]
    [string]$Action = 'help',
    [string]$Root = (Get-Location).Path,
    [string]$Lane,
    [string]$Role,
    [string]$Directory,
    [string]$Session,
    [string]$Title,
    [string]$Text,
    [string]$TextFile,
    [string]$From = 'coordinator',
    [string]$Server,
    [string]$ServerUsername,
    [string]$PasswordEnv = 'OPENCODE_SERVER_PASSWORD',
    [string]$CoordinatorSession,
    [string]$CoordinatorDirectory,
    [string]$ReceiptPath,
    [string]$CommandPath,
    [string[]]$CommandArgument = @(),
    [string]$Item,
    [string]$Next,
    [string]$Blocker,
    [string]$Jobs,
    [string]$Eta,
    [string]$TaskId,
    [string]$Ownership,
    [string]$Outcome,
    [string]$Acceptance,
    [string]$Constraints = 'none',
    [string]$Summary,
    [string]$DetailPath,
    [ValidateSet('active', 'done', 'blocked', 'clarification', 'stopped')]
    [string]$Status,
    [string]$Note,
    [string]$ToLane,
    [string]$QuestionId,
    [string]$DueAt,
    [string]$PredecessorTaskId,
    [string]$Step,
    [string]$PlanRef,
    [string[]]$FileRef=@(),
    [string[]]$OwnedFile=@(),
    [string[]]$DependsOn=@(),
    [int]$SourceRevision=-1,
    [int]$TargetRevision=-1,
    [switch]$ExecutionReleased,
    [switch]$ParentHoldsLifecycleLock,
    [string]$Marker,
    [string]$SupervisionExpiresAt,
    [ValidateRange(0, 10000)]
    [int]$SupervisionMaxWakes = 0,
    [switch]$NoSupervision,
    [switch]$Quiet,
    [switch]$AllowExcluded,
    [switch]$Yes,
    [switch]$Json
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [Text.Encoding]::UTF8
$script:Root = [IO.Path]::GetFullPath($Root)
$script:StateDir = Join-Path $script:Root '.coordination'
$script:ConfigPath = Join-Path $script:StateDir 'config.json'
$script:CoordEntry = $PSCommandPath
. (Join-Path $PSScriptRoot 'lifecycle.ps1')
. (Join-Path $PSScriptRoot 'task-actions.ps1')
. (Join-Path $PSScriptRoot 'opencode-session.ps1')

function Write-JsonAtomic {
    param([string]$Path, [object]$Value)
    $parent = Split-Path -Parent $Path
    if (-not (Test-Path -LiteralPath $parent)) { [IO.Directory]::CreateDirectory($parent) | Out-Null }
    $temp = "$Path.$([guid]::NewGuid().ToString('N')).tmp"
    [IO.File]::WriteAllText($temp, ($Value | ConvertTo-Json -Depth 30), [Text.UTF8Encoding]::new($false))
    [IO.File]::Move($temp, $Path, $true)
}

function Read-Config {
    if (-not (Test-Path -LiteralPath $script:ConfigPath)) {
        throw "Coordination is not initialized at '$script:Root'. Run: coord.ps1 init ..."
    }
    $raw = Get-Content -Raw -Encoding UTF8 -LiteralPath $script:ConfigPath
    $schemaPath = Join-Path $PSScriptRoot 'config.schema.json'
    if (-not (Test-Path -LiteralPath $schemaPath)) { $schemaPath = Join-Path (Split-Path -Parent $PSScriptRoot) 'schemas\config.schema.json' }
    if (-not (Test-Path -LiteralPath $schemaPath)) { throw 'The coordination config schema is missing.' }
    if (-not ($raw | Test-Json -SchemaFile $schemaPath -ErrorAction Stop)) { throw "Invalid coordination config '$script:ConfigPath'." }
    $config = $raw | ConvertFrom-Json -Depth 30
    foreach ($field in @('schemaVersion', 'server', 'coordinator', 'policy', 'lanes')) {
        if (-not $config.PSObject.Properties[$field]) { throw "Invalid coordination config: missing '$field'." }
    }
    if ($config.schemaVersion -ne 1) { throw "Unsupported coordination schema version '$($config.schemaVersion)'." }
    foreach ($field in @('url', 'username', 'passwordEnv')) {
        if (-not $config.server.PSObject.Properties[$field] -or -not [string]$config.server.$field) { throw "Invalid coordination server field '$field'." }
    }
    foreach ($field in @('sessionId', 'directory', 'role')) {
        if (-not $config.coordinator.PSObject.Properties[$field] -or -not [string]$config.coordinator.$field) { throw "Invalid coordinator field '$field'." }
    }
    if ([int]$config.policy.requestTimeoutSeconds -lt 1 -or [int]$config.policy.stuckMinutes -lt 1) { throw 'Coordination timeout policy values must be positive.' }
    if ($config.policy.PSObject.Properties['model'] -and $config.policy.model) {
        if (-not $config.policy.model.PSObject.Properties['providerID'] -or -not $config.policy.model.PSObject.Properties['modelID']) { throw 'Configured model requires providerID and modelID.' }
    }
    foreach ($laneConfig in @($config.lanes)) {
        foreach ($field in @('name', 'sessionId', 'directory', 'role', 'excludedSessionIds')) {
            if (-not $laneConfig.PSObject.Properties[$field]) { throw "Invalid lane config: missing '$field'." }
        }
        Assert-LaneName ([string]$laneConfig.name)
    }
    $uri = [uri]$config.server.url
    if ($uri.Scheme -notin @('http', 'https')) { throw 'The OpenCode server URL must use HTTP or HTTPS.' }
    if ($uri.UserInfo) { throw 'The OpenCode server URL must not embed credentials.' }
    if (-not $uri.IsLoopback) { throw 'The OpenCode server URL must be a loopback origin.' }
    $duplicates = @($config.lanes | Group-Object name | Where-Object Count -gt 1)
    if ($duplicates.Count) { throw "Duplicate lane name '$($duplicates[0].Name)' in coordination config." }
    $duplicateRoutes = @($config.lanes | Group-Object { ([string]$_.directory).ToLowerInvariant() + '|' + [string]$_.sessionId } | Where-Object Count -gt 1)
    if ($duplicateRoutes.Count) { throw 'A session route is assigned to more than one lane.' }
    $config
}

function Quote-PowerShellLiteral {
    param([string]$Value)
    "'" + $Value.Replace("'", "''") + "'"
}

function Assert-LaneName {
    param([string]$Name)
    if ($Name -notmatch '^[A-Za-z0-9][A-Za-z0-9._-]*$') { throw "Lane '$Name' must use letters, digits, dot, underscore, or hyphen." }
    if ($Name -ieq 'coordinator' -or $Name -ieq 'supervisor') { throw "Lane name '$Name' is reserved for coordination." }
}

function Assert-TaskId {
    param([string]$Value)
    if ($Value -notmatch '^[A-Za-z0-9][A-Za-z0-9._-]{0,63}$') { throw "TaskId '$Value' must use 1-64 letters, digits, dot, underscore, or hyphen." }
}

function Resolve-DetailPath {
    param([string]$Value)
    if (-not $Value) { throw '-DetailPath is required.' }
    if (-not [IO.Path]::IsPathRooted($Value)) { throw 'DetailPath must be an absolute path.' }
    $resolved = (Resolve-Path -LiteralPath $Value -ErrorAction Stop).Path
    if (-not (Test-Path -LiteralPath $resolved -PathType Leaf)) { throw "DetailPath '$resolved' is not a file." }
    $resolved
}

function Assert-ShortSummary {
    param([string]$Value)
    if (-not $Value) { throw '-Summary is required for pointer delivery.' }
    if ($Value.Length -gt 1200) { throw 'Summary must be 1200 characters or fewer; put details in DetailPath.' }
}

function Get-AssignmentPath {
    param([string]$Id)
    Assert-TaskId $Id
    $path=Join-Path $script:StateDir "assignments\$Id.json"
    Assert-CoordUnlinkedPath $path
    $path
}

function Read-Assignment {
    param([string]$Id)
    $path = Get-AssignmentPath $Id
    if (-not (Test-Path -LiteralPath $path)) { throw "Assignment '$Id' does not exist." }
    Get-Content -Raw -Encoding UTF8 -LiteralPath $path | ConvertFrom-Json -Depth 20 -DateKind String
}

function Set-ObjectProperty {
    param([object]$Object, [string]$Name, [object]$Value)
    if ($Object.PSObject.Properties[$Name]) { $Object.$Name = $Value }
    else { $Object | Add-Member -NotePropertyName $Name -NotePropertyValue $Value }
}

function Invoke-Supervisor {
    param([string[]]$Arguments)
    $path = Join-Path $PSScriptRoot 'supervise.ps1'
    $output = & pwsh -NoProfile -File $path @Arguments 2>&1
    if ($LASTEXITCODE -ne 0) { throw (($output | Out-String).Trim()) }
    $text = ($output | Out-String).Trim()
    if (-not $text) { return $null }
    $text | ConvertFrom-Json -Depth 30
}

function Stop-AssignmentSupervision {
    param([string]$Id)
    Stop-CoordSupervision $script:StateDir $Id
}

function Send-ReportNotification {
    param([object]$Config, [object]$Assignment)
    $stamp = Get-Date -Format 'yyyyMMdd-HHmmssfff'
    $receipt = Join-Path $script:StateDir "dispatch\report-$($Assignment.taskId)-$stamp-$([guid]::NewGuid().ToString('N')).json"
    $message = "[from $($Assignment.lane)] $($Assignment.report.status): $($Assignment.report.summary)`nreport: $($Assignment.report.detailPath)`ntask: $($Assignment.taskId)"
    $configuredAgent = if ($Config.policy.PSObject.Properties['agent']) { [string]$Config.policy.agent } else { '' }
    $configuredVariant = if ($Config.policy.PSObject.Properties['variant']) { [string]$Config.policy.variant } else { '' }
    $configuredModel = if ($Config.policy.PSObject.Properties['model']) { $Config.policy.model } else { $null }
    $Assignment.report.receipt=$receipt
    $Assignment.report.dispatchState='pending'
    $Assignment.report.validationState='validated'
    Write-JsonAtomic (Get-AssignmentPath $Assignment.taskId) $Assignment
    $result = Send-Message $Config $Assignment.coordinator.sessionId $Assignment.coordinator.directory $message $false $receipt $configuredAgent $configuredVariant $configuredModel -SourceRole ([string]$Assignment.lane)
    $Assignment.report.receipt = $receipt
    $Assignment.report.dispatchState = [string]$result.state
    $Assignment.report.validationState = 'validated'
    $result
}

function Get-Activity {
    param([object]$Config, [string]$Id, [string]$Directory, [string]$WakeMarker)
    $route = Assert-Session $Config $Id $Directory
    $session = Invoke-Api $Config GET "/session/$Id" $Directory $null
    $state = 'idle'
    if ($session.PSObject.Properties['state'] -and $session.state) { $state = [string]$session.state }
    elseif ($session.PSObject.Properties['time'] -and $session.time) {
        $busy = if ($session.time.PSObject.Properties['busy']) { [long]$session.time.busy } else { 0 }
        $idleAt = if ($session.time.PSObject.Properties['idle']) { [long]$session.time.idle } else { 0 }
        if ($busy -gt $idleAt) { $state = 'busy' }
    }
    $messages = @(Invoke-Api $Config GET "/session/$Id/message?limit=50" $Directory $null)
    $lastAssistant = $messages | Where-Object { $_ -and $_.PSObject.Properties['info'] -and $_.info.role -eq 'assistant' } | Select-Object -Last 1
    $pending = @()
    foreach ($message in $messages) {
        if (-not $message -or -not $message.PSObject.Properties['parts']) { continue }
        foreach ($part in @($message.parts)) {
            if ($part.type -ne 'tool' -or -not $part.PSObject.Properties['state']) { continue }
            $toolState = [string]$part.state.status
            if ($toolState -in @('pending', 'running', 'waiting', 'permission', 'ask')) { $pending += [string]$part.tool }
        }
    }
    $pending = @($pending | Select-Object -Unique)
    $lastAt = $null
    if ($lastAssistant -and $lastAssistant.info.PSObject.Properties['time'] -and $lastAssistant.info.time.PSObject.Properties['created']) {
        $lastAt = [DateTimeOffset]::FromUnixTimeMilliseconds([long]$lastAssistant.info.time.created).ToString('o')
    }
    $answeredAfterWake = $null
    if ($WakeMarker) {
        $markerAt = $null
        foreach ($message in $messages) {
            if (-not $message -or -not $message.PSObject.Properties['parts']) { continue }
            foreach ($part in @($message.parts)) {
                if ($part.type -eq 'text' -and ([string]$part.text).Contains($WakeMarker) -and $message.info.PSObject.Properties['time']) {
                    $markerAt = [long]$message.info.time.created
                }
            }
        }
        if ($null -ne $markerAt) {
            $answeredAfterWake = $false
            $candidate = $messages | Where-Object {
                $_ -and $_.PSObject.Properties['info'] -and $_.info.role -eq 'assistant' -and
                $_.info.PSObject.Properties['time'] -and $_.info.time.PSObject.Properties['created'] -and
                [long]$_.info.time.created -gt $markerAt
            } | Select-Object -Last 1
            if ($candidate) {
                $finish = if ($candidate.info.PSObject.Properties['finish']) { [string]$candidate.info.finish } else { '' }
                $toolParts = @($candidate.parts | Where-Object { $_.type -eq 'tool' })
                $unfinished = @($toolParts | Where-Object {
                    $_.PSObject.Properties['state'] -and [string]$_.state.status -in @('pending', 'running', 'waiting', 'permission', 'ask')
                })
                $terminal = $finish -in @('stop', 'length', 'content-filter')
                $answeredAfterWake = ($terminal -and $unfinished.Count -eq 0)
            }
        }
    }
    [ordered]@{
        sessionId = $Id
        directory = [IO.Path]::GetFullPath($Directory)
        title = [string]$route.title
        state = $state
        idle = ($state -eq 'idle')
        pendingTools = @($pending)
        lastAssistantAt = $lastAt
        answeredAfterWake = $answeredAfterWake
        safeToWake = ($state -eq 'idle' -and $pending.Count -eq 0)
    }
}

function Get-Password {
    param([object]$Config)
    Get-OpenCodePassword $Config.server
}

function Get-Headers {
    param([object]$Config)
    $raw = "{0}:{1}" -f $Config.server.username, (Get-Password $Config)
    @{ Authorization = 'Basic ' + [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($raw)) }
}

function Get-Query {
    param([string]$Path)
    'directory=' + [uri]::EscapeDataString([IO.Path]::GetFullPath($Path))
}

function Invoke-Api {
    param(
        [object]$Config,
        [ValidateSet('GET', 'POST')] [string]$Method,
        [string]$Path,
        [string]$Directory,
        [object]$Body,
        [int]$TimeoutSeconds = 30
    )
    $value = Invoke-OpenCodeApi $Config.server $Method $Path $Directory $Body $TimeoutSeconds
    if ($Method -eq 'GET' -and $Path -match '^/session/[^/]+/message(?:\?|$)') {
        return ConvertFrom-OpenCodeMessages @($value)
    }
    $value
}

function Get-SessionDirectory {
    param([object]$Session)
    if ($Session.PSObject.Properties['directory'] -and $Session.directory) { return [string]$Session.directory }
    if ($Session.PSObject.Properties['location'] -and $Session.location -and $Session.location.PSObject.Properties['directory']) { return [string]$Session.location.directory }
    $null
}

function Get-SessionState {
    param([object]$Session)
    # The v2 API exposes busy/idle timestamps on the session rather than the
    # removed v1 /session/status map. Keep a fixture state override for tests.
    if ($Session.PSObject.Properties['state'] -and $Session.state) { return [string]$Session.state }
    if ($Session.PSObject.Properties['time'] -and $Session.time) {
        $busy = if ($Session.time.PSObject.Properties['busy']) { [long]$Session.time.busy } else { 0 }
        $idle = if ($Session.time.PSObject.Properties['idle']) { [long]$Session.time.idle } else { 0 }
        if ($busy -gt $idle) { return 'busy' }
    }
    'idle'
}

function Get-Lane {
    param([object]$Config, [string]$Name)
    $match = @($Config.lanes | Where-Object { $_.name -eq $Name })
    if ($match.Count -ne 1) { throw "Unknown or ambiguous lane '$Name'." }
    $match[0]
}

function Assert-Session {
    param([object]$Config, [string]$Id, [string]$ExpectedDirectory, [string[]]$Excluded = @())
    if ($Excluded -contains $Id) { throw "Session '$Id' is explicitly excluded." }
    $actualDir = [IO.Path]::GetFullPath($ExpectedDirectory)
    $sessions = @(Invoke-Api $Config GET '/session' $actualDir $null)
    $match = @($sessions | Where-Object { $_.id -eq $Id })
    if ($match.Count -ne 1) { throw "Session '$Id' was not found in exact directory '$actualDir'." }
    if ($match[0].PSObject.Properties['parentID'] -and $match[0].parentID) { throw "Session '$Id' is a child session and cannot be adopted as a lane." }
    $reportedDirectory = Get-SessionDirectory $match[0]
    if ($reportedDirectory -and [IO.Path]::GetFullPath($reportedDirectory) -ne $actualDir) {
        throw "Session '$Id' reports directory '$reportedDirectory', expected '$actualDir'."
    }
    $match[0]
}

function Save-Lane {
    param([object]$Config, [object]$Value)
    Assert-LaneName ([string]$Value.name)
    $others = @($Config.lanes | Where-Object { $_.name -ne $Value.name })
    $Config.lanes = @($others) + @($Value)
    $duplicateRoutes = @($Config.lanes | Group-Object { ([string]$_.directory).ToLowerInvariant() + '|' + [string]$_.sessionId } | Where-Object Count -gt 1)
    if ($duplicateRoutes.Count) { throw 'A session route cannot be assigned to more than one lane.' }
    Assert-ConfigObject $Config
    Write-JsonAtomic $script:ConfigPath $Config
}

function Assert-ConfigObject {
    param([object]$Config)
    $schemaPath = Join-Path $PSScriptRoot 'config.schema.json'
    if (-not (Test-Path -LiteralPath $schemaPath)) { $schemaPath = Join-Path (Split-Path -Parent $PSScriptRoot) 'schemas\config.schema.json' }
    if (-not (Test-Path -LiteralPath $schemaPath)) { throw 'The coordination config schema is missing.' }
    $json = $Config | ConvertTo-Json -Depth 30
    if (-not ($json | Test-Json -SchemaFile $schemaPath -ErrorAction Stop)) { throw 'Refusing to write invalid coordination config.' }
}

function Find-Marker {
    param([object]$Config, [string]$Id, [string]$Directory, [string]$Marker)
    if ($env:OC_TOOLKIT_RUST_CORE) {
        $target=@{tool='opencode';session=$Id;route=@{server=$Config.server.url;directory=$Directory;username=$Config.server.username;passwordEnv=$Config.server.passwordEnv}}
        $seen=Invoke-SelectedRustCore observe @{target=$target;marker=$Marker}
        return [bool]$seen.observedIn
    }
    $messages = @(Invoke-Api $Config GET "/session/$Id/message?limit=100" $Directory $null)
    foreach ($message in $messages) {
        if (-not $message -or -not $message.PSObject.Properties['parts']) { continue }
        foreach ($part in @($message.parts)) {
            if ($part.type -eq 'text' -and ([string]$part.text).Contains($Marker)) { return $true }
        }
    }
    $false
}

function Send-Message {
    param(
        [object]$Config,
        [string]$Id,
        [string]$TargetDirectory,
        [string]$Message,
        [bool]$NoReply,
        [string]$Receipt,
        [string]$Agent,
        [string]$Variant,
        [object]$Model,
        [string]$SourceRole='coordinator',
        [int]$ExpectedSourceRevision=$SourceRevision,
        [int]$ExpectedTargetRevision=$TargetRevision
    )
    if ($Agent -or $Variant -or $null -ne $Model) {
        throw 'OpenCode v2 selects agent/model on the native session, not the prompt endpoint. Remove legacy per-send policy overrides deliberately; no session setting was changed.'
    }
    $null=Assert-CoordControl $script:StateDir $Config $SourceRole $ExpectedSourceRevision
    Assert-CoordRouteControl $script:StateDir $Config $Id $TargetDirectory $ExpectedTargetRevision
    Assert-Session $Config $Id $TargetDirectory | Out-Null
    $marker = '[coord-msg:' + [guid]::NewGuid().ToString('N') + ']'
    $record = [ordered]@{
        schemaVersion = 1
        marker = $marker
        sessionId = $Id
        directory = [IO.Path]::GetFullPath($TargetDirectory)
        quiet = $NoReply
        state = 'prepared'
        attemptedAt = $null
        acceptedAt = $null
        detail = $null
    }
    Write-JsonAtomic $Receipt $record
    $body = [ordered]@{ text = "$marker`n$Message" }
    $body.resume = -not $NoReply
    $record.state = 'attempted'
    $record.attemptedAt = [DateTimeOffset]::UtcNow.ToString('o')
    Write-JsonAtomic $Receipt $record
    try {
        # Synthetic input also resumes execution by default in v2. Quiet
        # delivery requires resume:false, not just a different endpoint.
        $endpoint = if ($NoReply) { "/session/$Id/synthetic" } else { "/session/$Id/prompt" }
        if ($NoReply) { $body.description = 'coordination context' }
        if ($env:OC_TOOLKIT_RUST_CORE) {
            $target=@{tool='opencode';session=$Id;route=@{server=$Config.server.url;directory=$TargetDirectory;username=$Config.server.username;passwordEnv=$Config.server.passwordEnv}}
            $record.transport='rust-opencode'
            $native=Invoke-SelectedRustCore submit @{target=$target;text=$body.text;quiet=$NoReply;queue=$false;directoryQuery=$true;timeoutSeconds=[int]$Config.policy.requestTimeoutSeconds}
            $record.nativeReference=$native.nativeReference
            if ($native.state -eq 'refused') {
                $record.state='refused';$record.detail=$native.detail
                Write-JsonAtomic $Receipt $record; return $record
            }
            if ($native.state -ne 'accepted') { throw $native.detail }
        } else {
            Invoke-Api $Config POST $endpoint $TargetDirectory $body ([int]$Config.policy.requestTimeoutSeconds) | Out-Null
        }
        $record.state = 'accepted'
        $record.acceptedAt = [DateTimeOffset]::UtcNow.ToString('o')
        $record.detail = 'Server returned success. Accepted means enqueued, not processed or completed.'
    } catch {
        $record.state = 'unknown'
        $record.detail = $_.Exception.Message
        try {
            if (Find-Marker $Config $Id $TargetDirectory $marker) {
                $record.state = 'accepted-reconciled'
                $record.acceptedAt = [DateTimeOffset]::UtcNow.ToString('o')
                $record.detail = 'The request errored or timed out, but its unique marker is present. Do not resend.'
            }
        } catch {
            $record.detail += ' Reconciliation also failed: ' + $_.Exception.Message
        }
    }
    Write-JsonAtomic $Receipt $record
    $record
}

function Get-Snapshot {
    param([string]$WorkingDirectory)
    $snapshot = [ordered]@{ directory = [IO.Path]::GetFullPath($WorkingDirectory); capturedAt = [DateTimeOffset]::UtcNow.ToString('o'); git = $null }
    try {
        & git -C $WorkingDirectory rev-parse --is-inside-work-tree 2>$null | Out-Null
        if ($LASTEXITCODE -ne 0) { return $snapshot }
        $head = (& git -C $WorkingDirectory rev-parse HEAD).Trim()
        $status = @(& git -C $WorkingDirectory status --porcelain=v1 -z --untracked-files=all)
        $files = @(& git -C $WorkingDirectory ls-files --modified --others --exclude-standard)
        $hashes = @()
        foreach ($relative in $files) {
            $path = Join-Path $WorkingDirectory $relative
            if (Test-Path -LiteralPath $path -PathType Leaf) {
                $hashes += [ordered]@{ path = $relative; sha256 = (Get-FileHash -Algorithm SHA256 -LiteralPath $path).Hash.ToLowerInvariant() }
            }
        }
        $statusText = $status -join "`0"
        $statusHash = [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData([Text.Encoding]::UTF8.GetBytes($statusText))).ToLowerInvariant()
        $indexText = @(& git -C $WorkingDirectory ls-files --stage -z) -join "`0"
        $indexHash = [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData([Text.Encoding]::UTF8.GetBytes($indexText))).ToLowerInvariant()
        $snapshot.git = [ordered]@{ head = $head; indexSha256 = $indexHash; statusSha256 = $statusHash; changedFiles = $hashes }
    } catch {
        $snapshot.git = [ordered]@{ error = $_.Exception.Message }
    }
    $snapshot
}

$lifecycleGuard=$null
if ($Action -in @('init','init-new')) {
    Assert-CoordUnlinkedPath $script:StateDir
    [IO.Directory]::CreateDirectory($script:StateDir) | Out-Null
}
$mutatingLifecycle=$Action -in @('init','init-new','succeed','adopt','new','assign','report','report-retry','report-reconcile','assignment-reconcile','assignment-stop','assignment-close','assignment-handoff','cleanup','evidence-release','lane-pause','lane-takeover','lane-return','lane-resume','lane-close','task-ack','task-ask','task-answer','task-waive','task-pause','task-resume','task-accept','handoff-accept') -or ($Action -eq 'assignment-status' -and $PSBoundParameters.ContainsKey('Status')) -or ($Action -in @('send','send-session') -and -not $ParentHoldsLifecycleLock)
if($mutatingLifecycle){$lifecycleGuard=Enter-CoordLifecycleLock $script:Root}
try {
switch ($Action) {
    'help' {
        @'
coord.ps1 actions:
  init, init-new, succeed, discover, adopt, new, verify-route, activity
  assign, assignment-status, assignment-reconcile, send, send-session, reconcile
  assignment-stop, assignment-close, assignment-handoff, report-reconcile, evidence-release
  lane-control, lane-pause, lane-takeover, lane-return, lane-resume, lane-close
  task-ack, task-ask, task-answer, task-waive, task-pause, task-resume, task-accept, handoff-accept
  status, read, monitor, attach, abort, lane-status
  run-detached, receipt, cleanup
See docs/CLI.md, docs/LIFECYCLE.md and docs/HARNESS-CONTRACT.md for examples and semantics.
'@
    }
    { $_ -in 'init', 'init-new' } {
        if ($Action -eq 'init' -and -not $CoordinatorSession) { throw '-CoordinatorSession is required.' }
        if ($Action -eq 'init-new' -and $CoordinatorSession) { throw 'init-new creates a session; use init to adopt an existing one.' }
        if (-not $CoordinatorDirectory) { $CoordinatorDirectory = $script:Root }
        if (-not $Server) { throw '-Server is required.' }
        if (Test-Path -LiteralPath $script:ConfigPath) { throw "'$script:ConfigPath' already exists; init will not overwrite it." }
        $serverUri = [uri]$Server
        if ($serverUri.Scheme -notin @('http', 'https')) { throw 'The OpenCode server URL must use HTTP or HTTPS.' }
        if ($serverUri.UserInfo) { throw 'The OpenCode server URL must not embed credentials.' }
        if (-not $serverUri.IsLoopback) { throw 'The OpenCode server URL must be a loopback origin.' }
        if (-not $ServerUsername) {
            $ServerUsername = [Environment]::GetEnvironmentVariable('OPENCODE_SERVER_USERNAME')
            if (-not $ServerUsername) { $ServerUsername = [Environment]::GetEnvironmentVariable('OPENCODE_SERVER_USERNAME', 'User') }
            if (-not $ServerUsername) { $ServerUsername = 'opencode' }
        }
        $intentPath = Join-Path $script:StateDir 'coordinator-creation.json'
        Assert-CoordUnlinkedPath $intentPath
        if ($Action -eq 'init' -and (Test-Path -LiteralPath $intentPath)) {
            $prior = Get-Content -Raw -LiteralPath $intentPath | ConvertFrom-Json
            if ($prior.server -cne $Server -or [IO.Path]::GetFullPath([string]$prior.directory) -ne [IO.Path]::GetFullPath($CoordinatorDirectory) -or ($prior.sessionId -and $prior.sessionId -cne $CoordinatorSession)) { throw 'Recovery must use the server, directory, and any known session ID from the creation record.' }
        }
        if ($Action -eq 'init') {
            $existing = @(Get-ChildItem -Force -LiteralPath $script:StateDir | Where-Object Name -ne 'lifecycle.lock')
            foreach ($entry in $existing) {
                Assert-CoordUnlinkedPath $entry.FullName
                if ($entry.Name -eq 'coordinator-creation.json' -and (Test-Path -LiteralPath $intentPath -PathType Leaf)) { continue }
                if ($entry.PSIsContainer -and $entry.Name -in @('dispatch','reports','receipts','status') -and @(Get-ChildItem -Force -LiteralPath $entry.FullName).Count -eq 0 -and (Test-Path -LiteralPath $intentPath -PathType Leaf)) { continue }
                throw "Coordination state is not empty at '$script:StateDir'; initialization refused."
            }
        }
        $config = [ordered]@{
            schemaVersion = 1
            server = [ordered]@{ url = $Server; username = $ServerUsername; passwordEnv = $PasswordEnv }
            coordinator = [ordered]@{ sessionId = $CoordinatorSession; directory = [IO.Path]::GetFullPath($CoordinatorDirectory); role = 'coordinator' }
            policy = [ordered]@{ requestTimeoutSeconds = 30; stuckMinutes = 10 }
            lanes = @()
        }
        if ($Action -eq 'init-new') {
            if (Test-Path -LiteralPath $intentPath) { throw "Coordinator creation was already attempted. Inspect '$intentPath' and the server; use init with the exact session ID to reconcile. No creation was retried." }
            $existing = @(Get-ChildItem -Force -LiteralPath $script:StateDir | Where-Object Name -ne 'lifecycle.lock')
            if ($existing.Count) { throw "Coordination state is not empty at '$script:StateDir'; no coordinator was created." }
            $config.coordinator.sessionId = 'ses_pending'
            Assert-ConfigObject $config
            $null = Get-Password $config
            $intent = [ordered]@{ state = 'attempted'; server = $Server; directory = [IO.Path]::GetFullPath($CoordinatorDirectory); title = $(if ($Title) { $Title } else { 'Coordinator' }); sessionId = $null; createdAt = [DateTimeOffset]::UtcNow.ToString('o') }
            Write-JsonAtomic $intentPath $intent
            try {
                $created = Invoke-Api $config POST '/session' $CoordinatorDirectory @{ title = $intent.title; location = @{ directory = [IO.Path]::GetFullPath($CoordinatorDirectory) } } 60
                if (-not $created.id) { throw 'Server returned no session ID.' }
                $CoordinatorSession = [string]$created.id
                $intent.sessionId = $CoordinatorSession
                $intent.state = 'created'
                Write-JsonAtomic $intentPath $intent
                $config.coordinator.sessionId = $CoordinatorSession
            } catch {
                throw "Coordinator creation outcome may be unknown. Inspect '$intentPath' and the server; use init with the exact session ID to reconcile. No automatic retry was made. $($_.Exception.Message)"
            }
        }
        try {
            Assert-Session $config $CoordinatorSession $CoordinatorDirectory | Out-Null
            Assert-ConfigObject $config
            foreach ($name in @('dispatch', 'reports', 'receipts', 'status')) { [IO.Directory]::CreateDirectory((Join-Path $script:StateDir $name)) | Out-Null }
            Write-JsonAtomic $script:ConfigPath $config
        } catch {
            if ($Action -eq 'init-new') { throw "Coordinator session '$CoordinatorSession' was created but initialization failed. Inspect '$intentPath' and the server; use init with this exact session ID to reconcile. $($_.Exception.Message)" }
            throw
        }
        $handover = Join-Path $script:StateDir 'HANDOVER.md'
        if (-not (Test-Path -LiteralPath $handover)) {
            try { [IO.File]::WriteAllText($handover, "# Coordination handover`n`nObjective: TBD`n`n## Lane registry`n`nNo lanes registered.`n`n## Decisions and evidence`n`nNone yet.`n", [Text.UTF8Encoding]::new($false)) }
            catch { throw "Configuration was saved at '$script:ConfigPath' for session '$CoordinatorSession', but the handover file could not be written. Inspect the saved configuration; do not initialize again. $($_.Exception.Message)" }
        }
        if ($Action -eq 'init-new') {
            [ordered]@{ config = $script:ConfigPath; sessionId = $CoordinatorSession; attach = (Format-OpenCodeAttach $Server $CoordinatorSession ([IO.Path]::GetFullPath($CoordinatorDirectory))) } | ConvertTo-Json
        } else { "initialized $script:ConfigPath" }
    }
    'succeed' {
        if (-not $Session -or -not $Directory) { throw '-Session and -Directory are required.' }
        $config = Read-Config
        Assert-Session $config $Session $Directory | Out-Null
        $config.coordinator.sessionId = $Session
        $config.coordinator.directory = [IO.Path]::GetFullPath($Directory)
        $config.coordinator.role = $(if ($Role) { $Role } else { 'coordinator' })
        Assert-ConfigObject $config
        Write-JsonAtomic $script:ConfigPath $config
        "coordinator route updated -> $Session"
    }
    'discover' {
        if (-not $Directory) { throw '-Directory is required.' }
        $config = Read-Config
        $excluded = @()
        if ($Lane) {
            $existing = @($config.lanes | Where-Object { $_.name -eq $Lane })
            if ($existing.Count) { $excluded = @($existing[0].excludedSessionIds) }
        }
        $items = @(Invoke-Api $config GET '/session' $Directory $null) | Where-Object { -not $_.PSObject.Properties['parentID'] -or -not $_.parentID } | ForEach-Object {
            [ordered]@{ id = $_.id; title = $_.title; directory = $_.directory; created = $_.time.created; updated = $_.time.updated; excluded = ($excluded -contains $_.id) }
        } | Sort-Object updated -Descending
        if ($Json) { $items | ConvertTo-Json -Depth 10 } else { $items | Format-Table -AutoSize }
    }
    'adopt' {
        if (-not $Lane -or -not $Role -or -not $Directory -or -not $Session) { throw '-Lane, -Role, -Directory and -Session are required.' }
        Assert-LaneName $Lane
        $config = Read-Config
        $intentPath = Join-Path $script:StateDir "lane-creation/$Lane.json"
        Assert-CoordUnlinkedPath $intentPath
        $intent = $null
        if (Test-Path -LiteralPath $intentPath -PathType Leaf) {
            $intent = Get-Content -Raw -LiteralPath $intentPath | ConvertFrom-Json
            if ($intent.state -ne 'resolved' -and ($intent.server -cne $config.server.url -or [IO.Path]::GetFullPath([string]$intent.directory) -ne [IO.Path]::GetFullPath($Directory) -or $intent.role -cne $Role -or ($intent.sessionId -and $intent.sessionId -cne $Session))) { throw "Recovery must use the server, directory, role, and any known session ID in '$intentPath'." }
        }
        $old = @($config.lanes | Where-Object { $_.name -eq $Lane })
        $excluded = if ($old.Count) { @($old[0].excludedSessionIds) } else { @() }
        if ($old.Count -and $old[0].sessionId -ne $Session) { $excluded = @($excluded) + @([string]$old[0].sessionId) | Select-Object -Unique }
        if ($AllowExcluded) { $excluded = @($excluded | Where-Object { $_ -ne $Session }) }
        $found = Assert-Session $config $Session $Directory $excluded
        $value = [ordered]@{ name = $Lane; role = $Role; directory = [IO.Path]::GetFullPath($Directory); sessionId = $Session; title = [string]$found.title; adoptedAt = [DateTimeOffset]::UtcNow.ToString('o'); excludedSessionIds = @($excluded) }
        Save-Lane $config $value
        if ($intent -and $intent.state -ne 'resolved') { $intent.state = 'resolved'; $intent.sessionId = $Session; Write-JsonAtomic $intentPath $intent }
        "adopted $Lane -> $Session"
    }
    'new' {
        if (-not $Lane -or -not $Role -or -not $Directory) { throw '-Lane, -Role and -Directory are required.' }
        Assert-LaneName $Lane
        $config = Read-Config
        if (@($config.lanes | Where-Object name -eq $Lane).Count) { throw "Lane '$Lane' already exists; choose a new name or deliberately adopt a replacement." }
        if (-not $Title) { $Title = "$Lane - $Role" }
        $intentPath = Join-Path $script:StateDir "lane-creation/$Lane.json"
        Assert-CoordUnlinkedPath $intentPath
        if (Test-Path -LiteralPath $intentPath) { throw "Lane creation was already attempted. Inspect '$intentPath' and the server, then adopt the exact session. No creation was retried." }
        $null = Get-Password $config
        $intent = [ordered]@{ state = 'attempted'; server = [string]$config.server.url; lane = $Lane; role = $Role; directory = [IO.Path]::GetFullPath($Directory); title = $Title; sessionId = $null; createdAt = [DateTimeOffset]::UtcNow.ToString('o') }
        Write-JsonAtomic $intentPath $intent
        try {
                $created = Invoke-Api $config POST '/session' $Directory @{ title = $Title; location = @{ directory = [IO.Path]::GetFullPath($Directory) } } 60
            if (-not $created.id) { throw 'Server returned no session ID.' }
            $intent.sessionId = [string]$created.id; $intent.state = 'created'; Write-JsonAtomic $intentPath $intent
            Assert-Session $config $created.id $Directory | Out-Null
            $value = [ordered]@{ name = $Lane; role = $Role; directory = [IO.Path]::GetFullPath($Directory); sessionId = $created.id; title = [string]$created.title; adoptedAt = [DateTimeOffset]::UtcNow.ToString('o'); excludedSessionIds = @() }
            Save-Lane $config $value
            $intent.state = 'resolved'; Write-JsonAtomic $intentPath $intent
        } catch {
            throw "Lane creation may have succeeded. Inspect '$intentPath' and the server, then adopt the exact session using the recorded directory and role; no automatic retry was made. $($_.Exception.Message)"
        }
        [ordered]@{ lane = $Lane; sessionId = $created.id; attach = (Format-OpenCodeAttach $config.server.url $created.id ([IO.Path]::GetFullPath($Directory))) } | ConvertTo-Json
    }
    'verify-route' {
        if (-not $Session -or -not $Directory) { throw '-Session and -Directory are required.' }
        $config = Read-Config
        $found = Assert-Session $config $Session $Directory
        [ordered]@{ valid = $true; sessionId = $Session; directory = [IO.Path]::GetFullPath($Directory); title = [string]$found.title } | ConvertTo-Json
    }
    'activity' {
        if (-not $Session -or -not $Directory) { throw '-Session and -Directory are required.' }
        $config = Read-Config
        Get-Activity $config $Session $Directory $Marker | ConvertTo-Json -Depth 10
    }
    { $_ -in @('lane-control','lane-pause','lane-takeover','lane-return','lane-resume','lane-close') } {
        Invoke-CoordLaneControl $Action $Lane $Note $DetailPath $SourceRevision $ToLane | ConvertTo-Json -Depth 20
    }
    { $_ -in @('task-ack','task-ask','task-answer','task-waive','task-pause','task-resume','task-accept','handoff-accept') } {
        Invoke-CoordTaskAction $Action $TaskId $From $ToLane $QuestionId $Text $Note $DetailPath $DueAt $SourceRevision $TargetRevision -ExecutionReleased:$ExecutionReleased | ConvertTo-Json -Depth 20
    }
    'assign' {
        foreach ($required in @('Lane', 'TaskId', 'Role', 'Ownership', 'Outcome', 'Acceptance', 'Summary', 'DetailPath')) {
            if (-not (Get-Variable -Name $required -ValueOnly)) { throw "-$required is required." }
        }
        Assert-TaskId $TaskId
        Assert-ShortSummary $Summary
        $detail = Resolve-DetailPath $DetailPath
        $config = Read-Config
        $target = Get-Lane $config $Lane
        $sourceControl=Assert-CoordControl $script:StateDir $config 'coordinator' $SourceRevision
        $targetControl=Assert-CoordControl $script:StateDir $config $Lane $TargetRevision
        $predecessor=$null
        if($PredecessorTaskId){
            $predecessor=Read-Assignment $PredecessorTaskId
            if($predecessor.status -ne 'handoff-ready' -or -not (Get-CoordProperty $predecessor.handoff 'acceptance' $null)){throw 'A successor requires a staged handoff and evidence-backed recipient acceptance/operator release.'}
            if([string]$predecessor.handoff.recipient.lane -cne $Lane -or [string]$predecessor.handoff.recipient.sessionId -cne [string]$target.sessionId -or [string]$predecessor.handoff.recipient.directory -cne [IO.Path]::GetFullPath([string]$target.directory)){throw 'Successor differs from the exact accepted handoff recipient.'}
            if([int]$predecessor.handoff.acceptance.ownershipRevision -ne [int]$targetControl.revision){throw 'Handoff recipient control revision changed; inspect the targeted handoff before transfer.'}
            $claimed=Get-CoordProperty $predecessor.handoff 'successorTaskId' ''
            if($claimed){throw 'This handoff already has a successor claim. Inspect that exact task/receipt; if its intent is missing, restore reviewed evidence rather than resubmitting.'}
        }
        $assignmentPath = Get-AssignmentPath $TaskId
        if (Test-Path -LiteralPath $assignmentPath) { throw "Assignment '$TaskId' already exists; use a new TaskId." }
        $ownedFiles=@(Resolve-CoordOwnedFiles ([string]$target.directory) $OwnedFile)
        if($predecessor -and -not $OwnedFile){$ownedFiles=@(Resolve-CoordOwnedFiles ([string]$target.directory) @(Get-CoordProperty (Get-CoordProperty $predecessor 'context' $null) 'ownedFiles' @()))}
        Assert-CoordFileClaims $script:StateDir $ownedFiles $PredecessorTaskId
        $hintPrefix='pwsh -NoProfile -File '+(Quote-PowerShellLiteral $script:CoordEntry)
        $taskHint=' -Root '+(Quote-PowerShellLiteral $script:Root)+' -TaskId '+(Quote-PowerShellLiteral $TaskId)
        $workerRevisions=' -SourceRevision '+[string]$targetControl.revision+' -TargetRevision '+[string]$sourceControl.revision
        $returnCommand=$hintPrefix+' report'+$taskHint+$workerRevisions+" -Status '<done|blocked|clarification>' -Summary '<1-3 lines>' -DetailPath '<unique absolute path>'"
        $ackCommand=$hintPrefix+' task-ack'+$taskHint+' -From '+(Quote-PowerShellLiteral ([string]$target.name))+$workerRevisions+" -Text '<understanding>'"
        $askCommand=$hintPrefix+' task-ask'+$taskHint+' -From '+(Quote-PowerShellLiteral ([string]$target.name))+' -ToLane coordinator'+$workerRevisions+" -QuestionId '<unique-question-id>' -Text '<blocking question>' -Note '<dependency reason>' -DueAt '<ISO deadline>'"
        $message = @"
[from coordinator] assignment $TaskId
lane: $($target.name) | role: $Role
startup: load the coordinate-lane skill, then work only this assignment
summary: $Summary
ownership: $Ownership
outcome: $Outcome
acceptance: $Acceptance
constraints: $Constraints
detail: $detail
return: coordinator session $($config.coordinator.sessionId) in $($config.coordinator.directory)
report: write details under $script:StateDir\reports with a unique filename, then send 1-3 lines and the absolute path:
$returnCommand
acknowledge: $ackCommand
question: $askCommand
These hints retain the assignment's captured ownership revisions. If control changes, inspect the current handback; do not silently refresh a stale hint. Other peer asks require their exact permitted role and its reviewed target revision.
Accepted/enqueued is not acknowledgment or completion. Do not report to another session.
"@
        $stamp = Get-Date -Format 'yyyyMMdd-HHmmssfff'
        $receipt = Join-Path $script:StateDir "dispatch\$stamp-$([guid]::NewGuid().ToString('N')).json"
        $configuredAgent = if ($config.policy.PSObject.Properties['agent']) { [string]$config.policy.agent } else { '' }
        $configuredVariant = if ($config.policy.PSObject.Properties['variant']) { [string]$config.policy.variant } else { '' }
        $configuredModel = if ($config.policy.PSObject.Properties['model']) { $config.policy.model } else { $null }
        $now=[DateTimeOffset]::UtcNow.ToString('o')
        $assignment = [ordered]@{
            schemaVersion=1;taskId=$TaskId;lane=$target.name;role=$Role;ownership=$Ownership
            outcome=$Outcome;acceptance=$Acceptance;constraints=$Constraints;summary=$Summary;detailPath=$detail
            briefEvidence=(Get-CoordEvidence $detail)
            context=@{step=if($Step){$Step}else{$Summary};planRef=if($PlanRef){$PlanRef}else{$detail};files=@($FileRef);ownedFiles=$ownedFiles;ownershipMode=if($ownedFiles.Count){'exact declared file claims'}else{'manual scope review; no automated path overlap claim'};dependsOn=@($DependsOn)}
            controls=@{coordinatorRevision=[int]$sourceControl.revision;laneRevision=[int]$targetControl.revision}
            status='prepared';createdAt=$now;updatedAt=$now;terminalAt=$null;note='Durable assignment intent; dispatch has not begun.'
            coordinator=[ordered]@{sessionId=[string]$config.coordinator.sessionId;directory=[IO.Path]::GetFullPath([string]$config.coordinator.directory)}
            laneRoute=[ordered]@{sessionId=[string]$target.sessionId;directory=[IO.Path]::GetFullPath([string]$target.directory)}
            dispatchReceipt=$receipt;dispatchState='not-attempted'
        }
        if($predecessor){
            Set-ObjectProperty $predecessor.handoff 'successorTaskId' $TaskId
            Write-JsonAtomic (Get-AssignmentPath $PredecessorTaskId) $predecessor
            $assignment['predecessor']=@{taskId=$PredecessorTaskId;handoff=$predecessor.handoff;sourceContext=(Get-CoordProperty $predecessor 'context' $null);unresolvedQuestions=@(Get-CoordOpenObligations $predecessor);nativeQuiescence='manual operator confirmation only'}
            $message+="`nTargeted handoff: $PredecessorTaskId. Inspect its preserved exact step, files, evidence and unresolved questions before dependent work."
        }
        Write-JsonAtomic $assignmentPath $assignment
        try {
            Assert-Session $config $target.sessionId $target.directory @($target.excludedSessionIds) | Out-Null
            Assert-Session $config $config.coordinator.sessionId $config.coordinator.directory | Out-Null
        } catch {
            $assignment.status='blocked';$assignment.dispatchState='validation-failed';$assignment.updatedAt=[DateTimeOffset]::UtcNow.ToString('o');$assignment.terminalAt=$assignment.updatedAt
            $assignment.note='Intent is durable; route validation failed before transport. No assignment was submitted.'
            Write-JsonAtomic $assignmentPath $assignment
            throw
        }
        $assignment.status='dispatching';$assignment.dispatchState='pending';$assignment.updatedAt=[DateTimeOffset]::UtcNow.ToString('o')
        Write-JsonAtomic $assignmentPath $assignment
        $result = Send-Message $config $target.sessionId $target.directory $message $false $receipt $configuredAgent $configuredVariant $configuredModel
        $deliveryAccepted = [string]$result.state -in @('accepted', 'accepted-reconciled')
        $assignment.status=if($deliveryAccepted){'active'}else{'blocked'}
        $assignment.dispatchState=[string]$result.state;$assignment.updatedAt=[DateTimeOffset]::UtcNow.ToString('o')
        $assignment.terminalAt=if($deliveryAccepted){$null}else{$assignment.updatedAt}
        $assignment.note=if($deliveryAccepted){$null}else{"Initial delivery is $($result.state); reconcile the saved receipt. Do not submit a replacement."}
        if($deliveryAccepted -and @(Get-CoordOpenObligations $assignment).Count){$assignment.status='blocked';$assignment.note='Inherited obligations require a named-owner disposition and explicit task-resume before dependent work.'}
        Write-JsonAtomic $assignmentPath $assignment
        $supervision = [ordered]@{ state = 'not-started'; reason = 'Initial assignment delivery was not accepted.' }
        if ($deliveryAccepted -and $assignment.status -eq 'blocked') {
            $supervision=[ordered]@{state='manual';reason='Inherited obligations require explicit disposition before active supervision.'}
        } elseif ($deliveryAccepted -and $NoSupervision) {
            $supervision = [ordered]@{ state = 'disabled'; reason = 'Explicit -NoSupervision opt-out.' }
        } elseif ($deliveryAccepted) {
            $expiry = if ($SupervisionExpiresAt) { $SupervisionExpiresAt } else { [DateTimeOffset]::UtcNow.AddHours(4).ToString('o') }
            try {
                $arm = Invoke-Supervisor @('arm', '-Root', $script:Root, '-Assignment', $TaskId, '-ExpiresAt', $expiry, '-MaxWakes', [string]$SupervisionMaxWakes, '-SourceRevision', [string]$sourceControl.revision, '-TargetRevision', [string]$targetControl.revision)
                $start = Invoke-Supervisor @('start', '-Root', $script:Root, '-Assignment', $TaskId)
                $supervision = [ordered]@{ state = [string]$start.state; expiresAt = $arm.finite.expiresAt; arm = $arm; start = $start }
            } catch {
                $assignment.updatedAt = [DateTimeOffset]::UtcNow.ToString('o')
                $assignment.note = "Assignment delivery was accepted, but automatic supervision failed: $($_.Exception.Message)"
                Write-JsonAtomic $assignmentPath $assignment
                throw
            }
        }
        [ordered]@{ assignment = $assignmentPath; taskId = $TaskId; status = $assignment.status; dispatch = $result; supervision = $supervision } | ConvertTo-Json -Depth 12
    }
    'report' {
        foreach ($required in @('TaskId', 'Status', 'Summary', 'DetailPath')) {
            if (-not (Get-Variable -Name $required -ValueOnly)) { throw "-$required is required." }
        }
        if ($Status -notin @('done', 'blocked', 'clarification')) { throw 'report requires -Status done, blocked, or clarification.' }
        Assert-TaskId $TaskId
        Assert-ShortSummary $Summary
        $detail = Resolve-DetailPath $DetailPath
        $assignment = Read-Assignment $TaskId
        if([string]$assignment.status -in @('closed','handoff-ready','stopped','accepted','paused')){throw 'This assignment is locally stopped/closed/handed off; a late report cannot reopen it.'}
        if($assignment.PSObject.Properties['report']){throw 'A report is already durable. Use its saved receipt/status or report-retry; do not replace evidence or send a duplicate.'}
        $frozenConfig=[pscustomobject]@{coordinator=$assignment.coordinator;lanes=@([pscustomobject]@{name=[string]$assignment.lane;sessionId=[string]$assignment.laneRoute.sessionId;directory=[string]$assignment.laneRoute.directory})}
        $null=Assert-CoordControl $script:StateDir $frozenConfig ([string]$assignment.lane) $SourceRevision
        if($Status -eq 'done' -and @(Get-CoordOpenObligations $assignment).Count){throw 'Unanswered questions block a done result; record an answer or coordinator disposition.'}
        $now = [DateTimeOffset]::UtcNow.ToString('o')
        $assignment.status = $Status
        $assignment.updatedAt = $now
        $assignment.terminalAt = $now
        $assignment.note = "Lane reported $Status."
        Set-ObjectProperty $assignment 'report' ([ordered]@{ status = $Status; summary = $Summary; detailPath = $detail; evidence = (Get-CoordEvidence $detail); reportedAt = $now; receipt = $null; dispatchState = 'pending-validation'; validationState = 'pending' })
        Write-JsonAtomic (Get-AssignmentPath $TaskId) $assignment
        $supervision = Stop-AssignmentSupervision $TaskId
        if ($supervision.error) {
            $assignment.note = "Lane report is durable, but supervision stop failed: $($supervision.error)"
            Write-JsonAtomic (Get-AssignmentPath $TaskId) $assignment
        }
        try {
            $config = Read-Config
            Assert-Session $config $assignment.coordinator.sessionId $assignment.coordinator.directory | Out-Null
        } catch {
            $assignment.report.validationState = 'unavailable'
            $assignment.report.validationError = $_.Exception.Message
            $assignment.note = "Lane report is durable; coordinator route validation is unavailable. Run report-retry after recovery."
            Write-JsonAtomic (Get-AssignmentPath $TaskId) $assignment
            [ordered]@{ taskId = $TaskId; status = $Status; detailPath = $detail; dispatch = [ordered]@{ state = 'pending-validation'; detail = $_.Exception.Message }; supervisionStopped = [bool]$supervision.stopped } | ConvertTo-Json -Depth 10
            break
        }
        $result = Send-ReportNotification $config $assignment
        if ([string]$result.state -notin @('accepted', 'accepted-reconciled')) {
            $assignment.note = "Lane report is durable, but coordinator delivery is $($result.state); reconcile $($assignment.report.receipt) before resending."
        }
        Write-JsonAtomic (Get-AssignmentPath $TaskId) $assignment
        [ordered]@{ taskId = $TaskId; status = $Status; detailPath = $detail; dispatch = $result; supervisionStopped = [bool]$supervision.stopped } | ConvertTo-Json -Depth 10
    }
    'report-retry' {
        if (-not $TaskId) { throw '-TaskId is required.' }
        $assignment = Read-Assignment $TaskId
        if (-not $assignment.PSObject.Properties['report']) { throw "Assignment '$TaskId' has no terminal report to retry." }
        if ([string]$assignment.report.dispatchState -in @('accepted', 'accepted-reconciled')) { throw "Assignment '$TaskId' report is already accepted; do not resend." }
        if ($assignment.report.receipt -and [string]$assignment.report.dispatchState -notin @('pending-validation')) {
            throw "Assignment '$TaskId' report has an uncertain receipt. Reconcile $($assignment.report.receipt) before any deliberate resend."
        }
        try {
            $config = Read-Config
            Assert-Session $config $assignment.coordinator.sessionId $assignment.coordinator.directory | Out-Null
        } catch {
            $assignment.report.validationState = 'unavailable'
            $assignment.report.validationError = $_.Exception.Message
            $assignment.note = "Lane report remains durable; coordinator route validation is unavailable. Retry only after recovery."
            Write-JsonAtomic (Get-AssignmentPath $TaskId) $assignment
            [ordered]@{ taskId = $TaskId; status = [string]$assignment.status; dispatch = [ordered]@{ state = 'pending-validation'; detail = $_.Exception.Message } } | ConvertTo-Json -Depth 10
            break
        }
        $result = Send-ReportNotification $config $assignment
        if ([string]$result.state -notin @('accepted', 'accepted-reconciled')) {
            $assignment.note = "Lane report is durable, but coordinator delivery is $($result.state); reconcile $($assignment.report.receipt) before resending."
        } else {
            $assignment.note = "Lane report $($assignment.report.status) notified to the coordinator."
        }
        $assignment.updatedAt = [DateTimeOffset]::UtcNow.ToString('o')
        Write-JsonAtomic (Get-AssignmentPath $TaskId) $assignment
        [ordered]@{ taskId = $TaskId; status = [string]$assignment.status; dispatch = $result } | ConvertTo-Json -Depth 10
    }
    'assignment-status' {
        if (-not $TaskId) { throw '-TaskId is required.' }
        $assignment = Read-Assignment $TaskId
        if (-not $PSBoundParameters.ContainsKey('Status')) {
            $assignment | ConvertTo-Json -Depth 30
            break
        }
        $statusConfig=Read-Config
        $null=Assert-CoordControl $script:StateDir $statusConfig 'coordinator' $SourceRevision
        $null=Assert-CoordControl $script:StateDir $statusConfig ([string]$assignment.lane) $TargetRevision
        if([string]$assignment.status -in @('closed','handoff-ready','stopped','accepted','paused')){throw 'A stopped/closed/handed-off task cannot be reopened or rewritten through assignment-status.'}
        if($assignment.PSObject.Properties['report']){throw 'A reported task status is durable; use close/handoff or a new bounded assignment.'}
        if($Status -eq 'active'){
            if(-not $Note -or [string]$assignment.dispatchState -notin @('accepted','accepted-reconciled')){throw 'Active status requires a reason and accepted initial dispatch. Use assignment-reconcile for interrupted/uncertain dispatch.'}
            if($assignment.PSObject.Properties['report']){throw 'A reported task requires a new bounded assignment; report evidence is immutable.'}
        }
        $assignment.status = $Status
        $assignment.updatedAt = [DateTimeOffset]::UtcNow.ToString('o')
        if ($Status -eq 'active') { $assignment.terminalAt = $null } else { $assignment.terminalAt = [DateTimeOffset]::UtcNow.ToString('o') }
        $assignment.note = $Note
        Write-JsonAtomic (Get-AssignmentPath $TaskId) $assignment
        if($Status -ne 'active'){$stopped=Stop-AssignmentSupervision $TaskId;if($stopped.error){throw $stopped.error}}
        "assignment $TaskId -> $Status"
    }
    { $_ -in @('assignment-reconcile','report-reconcile') } {
        $assignment=Read-Assignment $TaskId
        $isReport=$Action -eq 'report-reconcile'
        if($isReport){
            if(-not $assignment.PSObject.Properties['report']){throw 'This task has no durable report notification to reconcile.'}
            $receipt=[string]$assignment.report.receipt;$route=$assignment.coordinator
        }else{
            if([string]$assignment.status -notin @('prepared','dispatching','blocked') -or ($assignment.status -eq 'blocked' -and $assignment.dispatchState -in @('accepted','accepted-reconciled')) -or $assignment.PSObject.Properties['report'] -or $assignment.PSObject.Properties['stop'] -or $assignment.PSObject.Properties['closure'] -or $assignment.PSObject.Properties['handoff']){throw 'Only an interrupted/uncertain initial assignment dispatch can be reconciled here.'}
            $receipt=[string]$assignment.dispatchReceipt;$route=$assignment.laneRoute
        }
        if(-not $receipt -or -not(Test-Path -LiteralPath $receipt -PathType Leaf)){
            @{taskId=$TaskId;state='no-receipt';assignmentStatus=[string]$assignment.status;resent=$false;supervisionStarted=$false}|ConvertTo-Json
            break
        }
        Assert-CoordUnlinkedPath $receipt
        if((Split-Path -Parent ([IO.Path]::GetFullPath($receipt))) -ine (Join-Path $script:StateDir 'dispatch')){throw 'Assignment receipt is outside its dispatch store.'}
        $saved=Get-Content -Raw -LiteralPath $receipt|ConvertFrom-Json -DateKind String
        if([string]$saved.sessionId -cne [string]$route.sessionId -or [IO.Path]::GetFullPath([string]$saved.directory) -cne [string]$route.directory -or [string]$saved.marker -notmatch '^\[coord-msg:[a-f0-9]{32}\]$'){throw 'Receipt does not match the frozen assignment route/marker.'}
        if([string]$saved.state -notin @('accepted','accepted-reconciled')){
            $config=Read-Config
            Assert-Session $config $saved.sessionId $saved.directory|Out-Null
            if(Find-Marker $config $saved.sessionId $saved.directory $saved.marker){$saved.state='accepted-reconciled';$saved.acceptedAt=[DateTimeOffset]::UtcNow.ToString('o');$saved.detail='Saved marker observed; no resend.';Write-JsonAtomic $receipt $saved}
        }
        $assignment.updatedAt=[DateTimeOffset]::UtcNow.ToString('o')
        if($isReport){$assignment.report.dispatchState=[string]$saved.state}
        else{
            $assignment.dispatchState=[string]$saved.state
            if([string]$saved.state -in @('accepted','accepted-reconciled')){$assignment.status='active';$assignment.terminalAt=$null;$assignment.note='Recovered accepted initial dispatch. Supervision was not started; inspect/arm deliberately.'}
        }
        Write-JsonAtomic (Get-AssignmentPath $TaskId) $assignment
        @{taskId=$TaskId;state=[string]$saved.state;assignmentStatus=[string]$assignment.status;resent=$false;supervisionStarted=$false}|ConvertTo-Json
    }
    { $_ -in @('assignment-stop','assignment-close','assignment-handoff') } {
        if(-not $Note){throw '-Note is required for an explicit lifecycle decision.'}
        $assignment=Read-Assignment $TaskId
        if([string]$assignment.status -in @('closed','handoff-ready')){throw 'This task already has an immutable close/handoff record.'}
        $now=[DateTimeOffset]::UtcNow.ToString('o')
        if($Action -eq 'assignment-stop'){
            $assignment.status='stopped';$assignment.terminalAt=$now;$assignment.note=$Note;$assignment.updatedAt=$now
            Set-ObjectProperty $assignment 'stop' @{at=$now;reason=$Note;nativeExecutionStopped=$false}
        }else{
            if([string]$assignment.status -notin @('done','blocked','clarification','stopped','accepted')){throw 'Stop or record a terminal report before close/handoff; active work is not silently transferred.'}
            Assert-ShortSummary $Summary
            $evidence=Get-CoordEvidence (Resolve-DetailPath $DetailPath)
            $entry=@{at=$now;reason=$Note;summary=$Summary;evidence=$evidence;previousStatus=[string]$assignment.status;nativeExecutionStopped=$false}
            $remaining=@(Get-CoordOpenObligations $assignment)
            if($remaining.Count){
                if(-not $ToLane){throw 'Unresolved obligations require an explicit -ToLane next owner before closure or handoff.'}
                $owner=Get-CoordRoleRoute (Read-Config) $ToLane
                $entry['remainingObligations']=$remaining;$entry['nextOwner']=@{role=$ToLane;sessionId=[string]$owner.sessionId;directory=[IO.Path]::GetFullPath([string]$owner.directory)}
                $entry['dependentNotifications']='manual required; no automatic notification is claimed'
            }
            if($Action -eq 'assignment-close'){
                Set-ObjectProperty $assignment 'closure' $entry
                $assignment.status='closed'
            }else{
                if(-not $ToLane){throw '-ToLane is required; no recipient is inferred.'}
                $config=Read-Config;$recipient=Get-Lane $config $ToLane
                $entry['recipient']=@{lane=[string]$recipient.name;sessionId=[string]$recipient.sessionId;directory=[IO.Path]::GetFullPath([string]$recipient.directory)}
                $entry['recipientDispatched']=$false;$entry['ownershipTransferred']=$false
                $entry['snapshot']=@{context=(Get-CoordProperty $assignment 'context' $null);questions=@(Get-CoordProperty $assignment 'questions' @());result=(Get-CoordProperty $assignment 'report' $null);brief=(Get-CoordProperty $assignment 'briefEvidence' $null)}
                Set-ObjectProperty $assignment 'handoff' $entry
                $assignment.status='handoff-ready'
            }
            $assignment.terminalAt=$now;$assignment.updatedAt=$now;$assignment.note=$Note
        }
        Write-JsonAtomic (Get-AssignmentPath $TaskId) $assignment
        $stopped=Stop-AssignmentSupervision $TaskId
        @{taskId=$TaskId;status=[string]$assignment.status;supervisionStopped=[bool]$stopped.stopped;supervisionError=$stopped.error;nativeExecutionStopped=$false;recipientDispatched=$false}|ConvertTo-Json
    }
    'evidence-release' {
        if(-not $Note){throw '-Note must explain why this disposable report is no longer needed.'}
        $evidence=Get-CoordEvidence (Resolve-DetailPath $DetailPath)
        $path=Assert-CoordDisposableReport $script:StateDir $evidence.path
        $references=Get-CoordEvidenceReferences $script:StateDir
        if($references.Contains($path)){throw 'This file is referenced by retained assignment/transport/process evidence; release refused.'}
        $release=@{schemaVersion=1;path=$path;sha256=$evidence.sha256;consumedAt=[DateTimeOffset]::UtcNow.ToString('o');note=$Note}
        if($Yes){$releasePath=Get-CoordReleasePath $script:StateDir $path;Assert-CoordUnlinkedPath $releasePath;Write-JsonAtomic $releasePath $release}
        @{mode=if($Yes){'released'}else{'preview'};evidence=$evidence;removed=$false}|ConvertTo-Json -Depth 6
    }
    { $_ -in @('send', 'send-session') } {
        $config = Read-Config
        if ($DetailPath) {
            if ($TextFile) { throw 'Use either -TextFile (legacy full brief) or -DetailPath (pointer) for one send.' }
            Assert-ShortSummary $(if ($Summary) { $Summary } else { $Text })
            $detail = Resolve-DetailPath $DetailPath
            $Text = $(if ($Summary) { $Summary } else { $Text }) + "`n`ndetail: $detail"
        } elseif ($Summary) {
            throw '-Summary requires -DetailPath.'
        }
        if ($TextFile) { $Text = Get-Content -Raw -Encoding UTF8 -LiteralPath $TextFile }
        if (-not $Text) { throw '-Text, -TextFile, or -DetailPath with -Summary is required.' }
        # This is a cooperative role label supplied by the caller, not native identity.
        $sourceRole = if ($From -ceq 'supervisor' -and $ParentHoldsLifecycleLock) { 'coordinator' } else { $From }
        $null = Get-CoordRoleRoute $config $sourceRole
        if ($Action -eq 'send') {
            $target = Get-Lane $config $Lane
            if ([string]$target.sessionId -ceq [string]$config.coordinator.sessionId -and [IO.Path]::GetFullPath([string]$target.directory) -ieq [IO.Path]::GetFullPath([string]$config.coordinator.directory)) { throw 'The lane route also identifies the coordinator; resolve the ambiguous mapping before sending.' }
            Assert-CoordAskEdge $config $sourceRole ([string]$target.name)
            Assert-Session $config $target.sessionId $target.directory @($target.excludedSessionIds) | Out-Null
            $reportCommand = 'pwsh -NoProfile -File ' + (Quote-PowerShellLiteral $PSCommandPath) + ' send-session -Root ' + (Quote-PowerShellLiteral $script:Root) + ' -Session ' + (Quote-PowerShellLiteral ([string]$config.coordinator.sessionId)) + ' -Directory ' + (Quote-PowerShellLiteral ([string]$config.coordinator.directory)) + ' -From ' + (Quote-PowerShellLiteral ([string]$target.name)) + " -Text '<done|blocked|clarification>: <1-3 lines>; report: <unique path>'"
            $Text += "`n`n---`nREPORTING: Output in your own session is not a report. On completion, blocker, or clarification, write details to a unique file under '$script:StateDir\reports', then send a 1-3-line result and absolute path to coordinator session $($config.coordinator.sessionId):`n$reportCommand`nAccepted/enqueued is not completion. Do not report to another session."
            $Session = $target.sessionId
            $Directory = $target.directory
            $sender = $From
        } else {
            if (-not $Session -or -not $Directory) { throw '-Session and -Directory are required for send-session.' }
            if ($sourceRole -cne 'coordinator') {
                $matches = @($config.lanes | Where-Object { [string]$_.sessionId -ceq $Session -and [IO.Path]::GetFullPath([string]$_.directory) -ieq [IO.Path]::GetFullPath($Directory) })
                $isCoordinator = [string]$config.coordinator.sessionId -ceq $Session -and [IO.Path]::GetFullPath([string]$config.coordinator.directory) -ieq [IO.Path]::GetFullPath($Directory)
                if ($isCoordinator -and $matches.Count) { throw 'The destination identifies both a lane and the coordinator; resolve the ambiguous mapping before sending.' }
                if ($isCoordinator) { Assert-CoordAskEdge $config $sourceRole 'coordinator' }
                elseif ($matches.Count -eq 1) { Assert-CoordAskEdge $config $sourceRole ([string]$matches[0].name) }
                else { throw 'A lane send requires an exact registered lane or coordinator route.' }
            }
            Assert-Session $config $Session $Directory | Out-Null
            $sender = $From
        }
        $stamp = Get-Date -Format 'yyyyMMdd-HHmmssfff'
        $receipt = Join-Path $script:StateDir "dispatch\$stamp-$([guid]::NewGuid().ToString('N')).json"
        $message = "[from $sender] $Text"
        if($ReceiptPath){
            if(-not $ParentHoldsLifecycleLock -or -not [IO.Path]::IsPathRooted($ReceiptPath) -or (Split-Path -Parent ([IO.Path]::GetFullPath($ReceiptPath))) -ine (Join-Path $script:StateDir 'dispatch')){throw 'A planned supervision receipt must belong to this exact dispatch store and its parent-held lifecycle operation.'}
            Assert-CoordUnlinkedPath $ReceiptPath
            if(Test-Path -LiteralPath $ReceiptPath){throw 'Planned receipt already exists; reconcile it before any new send.'}
            $receipt=[IO.Path]::GetFullPath($ReceiptPath)
        }
        $configuredAgent = if ($config.policy.PSObject.Properties['agent']) { [string]$config.policy.agent } else { '' }
        $configuredVariant = if ($config.policy.PSObject.Properties['variant']) { [string]$config.policy.variant } else { '' }
        $configuredModel = if ($config.policy.PSObject.Properties['model']) { $config.policy.model } else { $null }
        $result = Send-Message $config $Session $Directory $message ([bool]$Quiet) $receipt $configuredAgent $configuredVariant $configuredModel -SourceRole $sourceRole
        $result | Add-Member -NotePropertyName receipt -NotePropertyValue $receipt
        $result | ConvertTo-Json -Depth 10
    }
    'reconcile' {
        if (-not $ReceiptPath) { throw '-ReceiptPath is required.' }
        $config = Read-Config
        $record = Get-Content -Raw -Encoding UTF8 -LiteralPath $ReceiptPath | ConvertFrom-Json
        if (Find-Marker $config $record.sessionId $record.directory $record.marker) {
            $record.state = 'accepted-reconciled'
            $record.acceptedAt = [DateTimeOffset]::UtcNow.ToString('o')
            $record.detail = 'Unique marker found. Do not resend.'
        } else {
            $record.state = 'not-observed'
            $record.detail = 'Marker not found in the latest 100 messages. This is not proof of nondelivery if history is longer or unavailable.'
        }
        Write-JsonAtomic $ReceiptPath $record
        $record | ConvertTo-Json -Depth 10
    }
    'status' {
        $config = Read-Config
        $rows = foreach ($target in @($config.lanes)) {
            try {
                Assert-Session $config $target.sessionId $target.directory @($target.excludedSessionIds) | Out-Null
                $sessionInfo = Invoke-Api $config GET "/session/$($target.sessionId)" $target.directory $null
                $state = Get-SessionState $sessionInfo
                $updated = [DateTimeOffset]::FromUnixTimeMilliseconds([long]$sessionInfo.time.updated)
                $git = [ordered]@{ branch = $null; head = $null; dirty = $null }
                try {
                    & git -C $target.directory rev-parse --is-inside-work-tree 2>$null | Out-Null
                    if ($LASTEXITCODE -eq 0) {
                        $git.branch = (& git -C $target.directory branch --show-current).Trim()
                        $git.head = (& git -C $target.directory log -1 --format='%h %s').Trim()
                        $git.dirty = @(& git -C $target.directory status --short).Count
                    }
                } catch {}
                [ordered]@{ lane = $target.name; role = $target.role; state = $state; ageMinutes = [math]::Round(([DateTimeOffset]::UtcNow - $updated).TotalMinutes); branch = $git.branch; head = $git.head; dirty = $git.dirty; session = $target.sessionId; directory = $target.directory }
            } catch {
                [ordered]@{ lane = $target.name; role = $target.role; state = 'error'; ageMinutes = $null; session = $target.sessionId; directory = $target.directory; error = $_.Exception.Message }
            }
        }
        if ($Json) { $rows | ConvertTo-Json -Depth 10 } else { $rows | Format-Table -AutoSize }
    }
    'read' {
        $config = Read-Config
        $target = Get-Lane $config $Lane
        Assert-Session $config $target.sessionId $target.directory @($target.excludedSessionIds) | Out-Null
        $messages = @(Invoke-Api $config GET "/session/$($target.sessionId)/message?limit=20" $target.directory $null)
        $last = $messages | Where-Object { $_ -and $_.PSObject.Properties['info'] -and $_.info.role -eq 'assistant' } | Select-Object -Last 1
        if (-not $last) { return }
        $finish = if ($last.info.PSObject.Properties['finish']) { $last.info.finish } else { $null }
        $messageError = if ($last.info.PSObject.Properties['error']) { $last.info.error } else { $null }
        $textParts=@($last.parts | Where-Object { $_ -and $_.PSObject.Properties['type'] -and $_.type -eq 'text' -and $_.PSObject.Properties['text'] } | ForEach-Object { [string]$_.text })
        [ordered]@{ finish = $finish; error = $messageError; text = ($textParts -join "`n") } | ConvertTo-Json -Depth 20
    }
    'monitor' {
        $config = Read-Config
        $now = [DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds()
        $findings = foreach ($target in @($config.lanes)) {
            try {
                $sessions = @((Invoke-Api $config GET "/session?parentID=$([uri]::EscapeDataString($target.sessionId))" $target.directory $null)) + @(Invoke-Api $config GET "/session/$($target.sessionId)" $target.directory $null)
                foreach ($child in $sessions) {
                    $messages = @(Invoke-Api $config GET "/session/$($child.id)/message?limit=10" $target.directory $null)
                    $last = $messages | Where-Object { $_ -and $_.PSObject.Properties['info'] -and $_.info.role -eq 'assistant' } | Select-Object -Last 1
                    $flags = @()
                    if ($last -and $last.info.PSObject.Properties['finish'] -and $last.info.finish -eq 'length') { $flags += 'finish=length' }
                    if ($last -and $last.info.PSObject.Properties['error'] -and $last.info.error) { $flags += "error=$($last.info.error.name)" }
                    foreach ($message in $messages) {
                        if (-not $message -or -not $message.PSObject.Properties['parts']) { continue }
                        foreach ($part in @($message.parts)) {
                            if ($part.type -eq 'tool' -and $part.state.status -eq 'running' -and $part.state.time.start) {
                                $minutes = ($now - [long]$part.state.time.start) / 60000
                                if ($minutes -ge [double]$config.policy.stuckMinutes) { $flags += "$($part.tool)-running-$([math]::Round($minutes))m" }
                            }
                        }
                    }
                    $isHelper = $child.PSObject.Properties['parentID'] -and $child.parentID
                    $sessionState = Get-SessionState $child
                    [ordered]@{ lane = $target.name; session = $child.id; kind = $(if ($isHelper) { 'helper' } else { 'lane' }); state = $sessionState; flags = $flags }
                }
            } catch {
                [ordered]@{ lane = $target.name; session = $target.sessionId; kind = 'lane'; state = 'error'; flags = @($_.Exception.Message) }
            }
        }
        if ($Json) { $findings | ConvertTo-Json -Depth 10 } else { $findings | Format-Table -AutoSize }
    }
    'attach' {
        $config = Read-Config
        $target = Get-Lane $config $Lane
        Format-OpenCodeAttach $config.server.url $target.sessionId $target.directory
    }
    'abort' {
        if (-not $Yes) { throw 'Abort is deliberate. Re-run with -Yes after confirming the exact lane.' }
        $config = Read-Config
        $target = Get-Lane $config $Lane
        Assert-Session $config $target.sessionId $target.directory @($target.excludedSessionIds) | Out-Null
        Invoke-Api $config POST "/session/$($target.sessionId)/interrupt?resume=false" $target.directory @{} 30 | Out-Null
        "interrupt requested for $Lane ($($target.sessionId))"
    }
    'lane-status' {
        if (-not $Lane) { throw '-Lane is required.' }
        Assert-LaneName $Lane
        $line = "{0} | item={1} | next={2} | blocker={3} | jobs={4} | eta={5}" -f ([DateTimeOffset]::Now.ToString('o')), $Item, $Next, $Blocker, $Jobs, $Eta
        $path = Join-Path $script:StateDir "status\$Lane.txt"
        [IO.File]::WriteAllText($path, $line + [Environment]::NewLine, [Text.UTF8Encoding]::new($false))
        $line
    }
    'run-detached' {
        if (-not $CommandPath) { throw '-CommandPath is required.' }
        if (-not $Directory) { $Directory = $script:Root }
        $receipt = Join-Path $script:StateDir "receipts\$(Get-Date -Format 'yyyyMMdd-HHmmssfff')-$([guid]::NewGuid().ToString('N')).json"
        $log = [IO.Path]::ChangeExtension($receipt, '.log')
        $initial = [ordered]@{ schemaVersion = 1; state = 'launching'; command = $CommandPath; arguments = @($CommandArgument); directory = [IO.Path]::GetFullPath($Directory); pid = $null; exitCode = $null; error = $null; startedAt = [DateTimeOffset]::UtcNow.ToString('o'); completedAt = $null; log = $log; inputSnapshot = Get-Snapshot $Directory }
        Write-JsonAtomic $receipt $initial
        $runner = Join-Path $PSScriptRoot 'receipt-runner.ps1'
        $psi = [Diagnostics.ProcessStartInfo]::new()
        $psi.FileName = (Get-Command pwsh).Source
        $psi.UseShellExecute = $true
        $psi.WindowStyle = [Diagnostics.ProcessWindowStyle]::Hidden
        $argumentsJson = if (@($CommandArgument).Count) { ConvertTo-Json -InputObject @($CommandArgument) -Compress } else { '[]' }
        foreach ($arg in @('-NoProfile', '-File', $runner, '-ReceiptPath', $receipt, '-CommandPath', $CommandPath, '-WorkingDirectory', [IO.Path]::GetFullPath($Directory), '-ArgumentsJson', $argumentsJson)) { $psi.ArgumentList.Add($arg) }
        $process = [Diagnostics.Process]::Start($psi)
        [ordered]@{ state = 'launched'; supervisorPid = $process.Id; receipt = $receipt; log = $log; snapshot = $initial.inputSnapshot } | ConvertTo-Json -Depth 20
    }
    'receipt' {
        if (-not $ReceiptPath) { throw '-ReceiptPath is required.' }
        Get-Content -Raw -Encoding UTF8 -LiteralPath $ReceiptPath
    }
    'cleanup' {
        $references=Get-CoordEvidenceReferences $script:StateDir
        $reports=Join-Path $script:StateDir 'reports';Assert-CoordUnlinkedPath $reports
        $cutoff=[DateTimeOffset]::UtcNow.AddDays(-7);$plan=@();$removed=@()
        foreach($file in @(Get-ChildItem -LiteralPath $reports -File -ErrorAction SilentlyContinue)){
            $path=Assert-CoordDisposableReport $script:StateDir $file.FullName
            $releasePath=Get-CoordReleasePath $script:StateDir $path
            $reason=if($references.Contains($path)){'referenced-evidence'}elseif($file.LastWriteTimeUtc -ge $cutoff.UtcDateTime){'recent'}elseif(-not(Test-Path -LiteralPath $releasePath -PathType Leaf)){'release-required'}else{''}
            $release=$null
            if(-not $reason){
                Assert-CoordUnlinkedPath $releasePath
                $release=Get-Content -Raw -LiteralPath $releasePath|ConvertFrom-Json -DateKind String
                if([string]$release.path -cne $path -or [string]$release.sha256 -ine (Get-FileHash -LiteralPath $path).Hash){$reason='changed-since-release'}
            }
            $plan+=@{path=$path;action=if($reason){'retain'}else{'remove'};reason=$reason;sha256=if($release){[string]$release.sha256}else{$null}}
        }
        if($Yes){foreach($cleanupEntry in @($plan|Where-Object action -eq 'remove')){
            $null=Assert-CoordDisposableReport $script:StateDir $cleanupEntry.path
            if((Get-FileHash -LiteralPath $cleanupEntry.path).Hash -ine $cleanupEntry.sha256){throw 'Released evidence changed after cleanup review; deletion stopped.'}
            Remove-Item -LiteralPath $cleanupEntry.path
            $removed+=$cleanupEntry.path
        }}
        @{mode=if($Yes){'applied'}else{'preview'};files=$plan;removed=$removed;dispatchAndProcessEvidenceRetained=$true;note='Only explicitly released, unchanged, unreferenced old report copies are eligible. Task, transport, process and supervision evidence is retained.'}|ConvertTo-Json -Depth 10
    }
}

} finally { if($lifecycleGuard){$lifecycleGuard.Dispose()} }
