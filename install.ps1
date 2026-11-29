[CmdletBinding()]
param(
    [ValidateSet('Project','User')][string]$Scope = 'Project',
    [string]$Target = (Get-Location).Path,
    [string]$UserHome = [Environment]::GetFolderPath('UserProfile'),
    [switch]$Preview
)
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$source = $PSScriptRoot
if ($Scope -eq 'Project') {
    $base = [IO.Path]::GetFullPath($Target)
    if (-not (Test-Path -LiteralPath $base -PathType Container)) { throw 'Target project must exist.' }
    $runtime = Join-Path $base '.coordination-toolkit'
    $openCode = Join-Path $base '.opencode'
} else {
    $homePath = [IO.Path]::GetFullPath($UserHome)
    if (-not (Test-Path -LiteralPath $homePath -PathType Container)) { throw 'UserHome must exist.' }
    $runtime = Join-Path $homePath 'AppData/Local/opencode-coordination-toolkit'
    $openCode = Join-Path $homePath '.config/opencode'
}
$manifestPath = Join-Path $runtime 'install-manifest.json'
$package = Get-Content -Raw -LiteralPath (Join-Path $source 'package-files.json') | ConvertFrom-Json
if ($package.schemaVersion -ne 1) { throw 'Unsupported package file list.' }
$registrationPath = Join-Path $openCode 'shared-message-registration.json'
$sourceWorker = if ($Scope -eq 'User') { Join-Path $openCode 'coordination/runtime/session-mcp-native.ps1' } else { Join-Path $runtime 'mcp/session-mcp-native.ps1' }
$visibleConfigRoot = Join-Path $openCode 'coordination'
$sourceProfile = if ($Scope -eq 'User') { Join-Path $visibleConfigRoot 'bridge.json' } else { Join-Path $runtime 'mcp/config.json' }
if ($Scope -eq 'User' -and (Test-Path -LiteralPath $registrationPath -PathType Leaf)) { try { $old = Get-Content -Raw -LiteralPath $registrationPath | ConvertFrom-Json; if ([string]$old.scriptPath -ceq (Join-Path $runtime 'mcp/session-mcp-native.ps1') -and [string]$old.configPath -like ($visibleConfigRoot + '\*')) { $sourceProfile = [string]$old.configPath } } catch {} }
$registration = [ordered]@{ schemaVersion = 1; scriptPath = $sourceWorker; configPath = $sourceProfile } | ConvertTo-Json -Depth 4
$peerRegistrationPath = Join-Path $openCode 'peer-message-registration.json'
$peerAdapter = if ($Scope -eq 'User') { Join-Path $openCode 'coordination/runtime/adapters/opencode/peer-send.mjs' } else { Join-Path $runtime 'adapters/opencode/peer-send.mjs' }
$peerProfile = if ($Scope -eq 'User') { Join-Path $visibleConfigRoot 'peer-profile.json' } else { Join-Path $runtime 'adapters/opencode/peer-profile.json' }
if ($Scope -eq 'User' -and (Test-Path -LiteralPath $peerRegistrationPath -PathType Leaf)) { try { $old = Get-Content -Raw -LiteralPath $peerRegistrationPath | ConvertFrom-Json; if ([string]$old.adapterPath -ceq (Join-Path $runtime 'adapters/opencode/peer-send.mjs') -and [string]$old.configPath -like ($visibleConfigRoot + '\*')) { $peerProfile = [string]$old.configPath } } catch {} }
$peerRegistration = [ordered]@{ schemaVersion = 1; adapterPath = $peerAdapter; configPath = $peerProfile } | ConvertTo-Json -Depth 4
$files = @(
    foreach ($entry in $package.files) {
        if ($entry.source -notmatch '^[A-Za-z0-9._/-]+$' -or $entry.target -notmatch '^[A-Za-z0-9._/-]+$' -or $entry.source -match '(^|/)\.\.(/|$)' -or $entry.target -match '(^|/)\.\.(/|$)' -or $entry.area -notin @('runtime','opencode')) { throw 'Invalid package file mapping.' }
        $root = if ($entry.area -eq 'runtime') { $runtime } else { $openCode }
        @{ path = (Join-Path $root $entry.target); bytes = [IO.File]::ReadAllBytes((Join-Path $source $entry.source)); area = $entry.area }
    }
    @{ path = $registrationPath; bytes = [Text.Encoding]::UTF8.GetBytes($registration); area = 'opencode' }
    @{ path = $peerRegistrationPath; bytes = [Text.Encoding]::UTF8.GetBytes($peerRegistration); area = 'opencode' }
)
$old = $null
if (Test-Path -LiteralPath $manifestPath) {
    $old = Get-Content -Raw -LiteralPath $manifestPath | ConvertFrom-Json -Depth 20
    if ($old.schemaVersion -ne 2 -or $old.scope -ne $Scope -or $old.runtime -cne $runtime -or $old.openCode -cne $openCode) { throw 'Different or older manifest at target; review before migration.' }
}
$managedPaths = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
foreach ($file in $files) {
    if (-not $managedPaths.Add($file.path)) { throw 'Package file mappings contain a duplicate install target.' }
}
function Test-VisibleUserBridgeBinding([string]$Path) {
    if ($Scope -ne 'User' -or $Path -cne $registrationPath -or -not (Test-Path -LiteralPath $Path -PathType Leaf)) { return $false }
    try { $value = Get-Content -Raw -LiteralPath $Path | ConvertFrom-Json -Depth 10 } catch { return $false }
    $expectedScript = [IO.Path]::GetFullPath($sourceWorker)
    $visibleRoot = [IO.Path]::GetFullPath((Join-Path $openCode 'coordination')) + [IO.Path]::DirectorySeparatorChar
    if ($value.schemaVersion -ne 1 -or [string]$value.scriptPath -cne $expectedScript -or -not [string]$value.configPath) { return $false }
    if (-not [IO.Path]::IsPathRooted([string]$value.configPath)) { return $false }
    $profile = [IO.Path]::GetFullPath([string]$value.configPath)
    return $profile.StartsWith($visibleRoot,[StringComparison]::OrdinalIgnoreCase)
}
function Test-LegacyUserBridgeBinding([string]$Path) {
    if ($Scope -ne 'User' -or $Path -cne $registrationPath -or -not (Test-Path -LiteralPath $Path -PathType Leaf)) { return $false }
    try { $value = Get-Content -Raw -LiteralPath $Path | ConvertFrom-Json -Depth 10 } catch { return $false }
    if (-not [IO.Path]::IsPathRooted([string]$value.configPath)) { return $false }
    $profile = [IO.Path]::GetFullPath([string]$value.configPath)
    return ($value.schemaVersion -eq 1 -and [string]$value.scriptPath -ceq (Join-Path $runtime 'mcp/session-mcp-native.ps1') -and $profile.StartsWith(($visibleConfigRoot + [IO.Path]::DirectorySeparatorChar),[StringComparison]::OrdinalIgnoreCase))
}
function Test-PeerProfileValue([string]$Path, [string]$ExpectedRoot) {
    if(-not [IO.Path]::IsPathRooted($Path) -or -not(Test-Path -LiteralPath $Path -PathType Leaf)){return $false}
    try {$peer=Get-Content -Raw -LiteralPath $Path|ConvertFrom-Json -Depth 10}catch{return $false}
    return ($peer.schemaVersion -eq 1 -and $peer.enabled -is [bool] -and [IO.Path]::IsPathRooted([string]$peer.workspace) -and [IO.Path]::IsPathRooted([string]$peer.stateDirectory) -and [IO.Path]::IsPathRooted([string]$peer.codexPath) -and $peer.recipient -and [string]$peer.recipient.harness -eq 'codex' -and [string]$peer.recipient.alias -and [string]$peer.recipient.threadId -and [IO.Path]::IsPathRooted([string]$peer.recipient.workspace) -and $peer.sourceSessionIds -is [array] -and [IO.Path]::GetFullPath($Path).StartsWith(($ExpectedRoot+[IO.Path]::DirectorySeparatorChar),[StringComparison]::OrdinalIgnoreCase))
}
function Test-ProjectPeerBinding([string]$Path) {
    if($Scope -ne 'Project' -or $Path -cne $peerRegistrationPath -or -not(Test-Path -LiteralPath $Path -PathType Leaf)){return $false}
    try {$value=Get-Content -Raw -LiteralPath $Path|ConvertFrom-Json -Depth 10}catch{return $false}
    $expected=[IO.Path]::GetFullPath((Join-Path $runtime 'adapters/opencode/peer-send.mjs'))
    $root=[IO.Path]::GetFullPath((Join-Path $base '.coordination'))
    if(-not [IO.Path]::IsPathRooted([string]$value.adapterPath)){return $false}
    $adapter=[IO.Path]::GetFullPath([string]$value.adapterPath)
    return ($value.schemaVersion -eq 1 -and $adapter -ceq $expected -and (Test-PeerProfileValue ([string]$value.configPath) $root))
}
function Test-UserBridgeProfile([string]$Path, [object[]]$Entries, [string]$TemplateHash) {
    $profilePaths = @((Join-Path $runtime 'mcp/config.json'), (Join-Path $visibleConfigRoot 'bridge.json'), (Join-Path $visibleConfigRoot 'peer-profile.json'))
    if ($Scope -ne 'User' -or $Path -notin $profilePaths -or -not (Test-Path -LiteralPath $Path -PathType Leaf)) { return $false }
    $entry = @($Entries | Where-Object { $_.path -ceq $Path })
    $current = (Get-FileHash -Algorithm SHA256 -LiteralPath $Path).Hash
    if (($entry.Count -eq 1 -and $current -ceq [string]$entry[0].sha256) -or $current -ceq $TemplateHash) { return $false }
    if ($Path -ceq (Join-Path $visibleConfigRoot 'peer-profile.json')) {
        try {
            $peer = Get-Content -Raw -LiteralPath $Path | ConvertFrom-Json -Depth 10
            return ($peer.schemaVersion -eq 1 -and $peer.enabled -is [bool] -and [IO.Path]::IsPathRooted([string]$peer.workspace) -and [IO.Path]::IsPathRooted([string]$peer.stateDirectory) -and [IO.Path]::IsPathRooted([string]$peer.codexPath) -and $peer.recipient -and [string]$peer.recipient.harness -eq 'codex' -and [string]$peer.recipient.alias -and [string]$peer.recipient.threadId -and [IO.Path]::IsPathRooted([string]$peer.recipient.workspace) -and $peer.sourceSessionIds -is [array])
        } catch { return $false }
    }
    $schema = Join-Path $source 'mcp/config.schema.json'
    try { return ((Get-Content -Raw -LiteralPath $Path) | Test-Json -SchemaFile $schema -ErrorAction Stop) } catch { return $false }
}
$plan = @()
foreach ($file in $files) {
    $entries = @(if ($null -ne $old) { $old.files | Where-Object { $_.path -ceq $file.path } })
    $exists = Test-Path -LiteralPath $file.path
    $current = if ($exists) { (Get-FileHash -Algorithm SHA256 -LiteralPath $file.path).Hash } else { '' }
    $hash = [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData($file.bytes))
    $action = if (Test-ProjectPeerBinding $file.path) { 'preserve-peer-binding' } elseif (Test-LegacyUserBridgeBinding $file.path) { 'migrate-binding' } elseif (Test-VisibleUserBridgeBinding $file.path) { 'preserve-binding' } elseif (Test-UserBridgeProfile $file.path $entries $hash) { 'preserve-profile' } elseif (-not $exists) { 'create' } elseif ($current -ceq $hash) { 'unchanged' } elseif ($entries.Count -eq 1 -and $entries[0].sha256 -ceq $current) { 'update' } else { 'conflict' }
    $plan += [ordered]@{ path = $file.path; sha256 = $hash; action = $action }
}
if ($null -ne $old) {
    $seen = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    foreach ($entry in $old.files) {
        $path = [IO.Path]::GetFullPath([string]$entry.path)
        if (-not $seen.Add($path) -or $path -ceq $manifestPath -or [string]$entry.sha256 -notmatch '^[a-fA-F0-9]{64}$' -or
            -not ($path.StartsWith(($runtime + [IO.Path]::DirectorySeparatorChar), [StringComparison]::OrdinalIgnoreCase) -or
                  $path.StartsWith(($openCode + [IO.Path]::DirectorySeparatorChar), [StringComparison]::OrdinalIgnoreCase))) {
            throw 'Install manifest contains an invalid or duplicate managed path.'
        }
        if ($managedPaths.Contains($path)) { continue }
        $exists = Test-Path -LiteralPath $path -PathType Leaf
        $current = if ($exists) { (Get-FileHash -Algorithm SHA256 -LiteralPath $path).Hash } else { '' }
        $action = if (-not $exists) { 'absent-obsolete' } elseif ($current -ceq [string]$entry.sha256) { 'remove-obsolete' } else { 'keep-modified' }
        $plan += [ordered]@{ path = $path; sha256 = [string]$entry.sha256; action = $action }
    }
}
$result = [ordered]@{ mode = $(if ($Preview) { 'preview' } else { 'installed' }); scope = $Scope; runtime = $runtime; openCode = $openCode; manifest = $manifestPath; registration = $registrationPath; peerRegistration = $peerRegistrationPath; files = $plan; restartRequired = $true }
if ($Preview) { $result | ConvertTo-Json -Depth 10; return }
if (@($plan | Where-Object action -eq 'conflict').Count -gt 0) { throw 'Modified/unmanaged install target; no files written. Preview and review the conflict.' }
foreach ($entry in $plan) { if ($entry.action -eq 'remove-obsolete') { Remove-Item -LiteralPath $entry.path } }
foreach ($file in $files) {
    if (@($plan | Where-Object { $_.path -ceq $file.path -and $_.action -in @('preserve-binding','preserve-peer-binding','preserve-profile') }).Count -eq 1) { continue }
    [IO.Directory]::CreateDirectory((Split-Path -Parent $file.path)) | Out-Null
    $existingHash = if (Test-Path -LiteralPath $file.path -PathType Leaf) { (Get-FileHash -Algorithm SHA256 -LiteralPath $file.path).Hash } else { '' }
    if ($existingHash -cne [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData($file.bytes))) {
        [IO.File]::WriteAllBytes($file.path, $file.bytes)
    }
}
$entries = @($plan | Where-Object { $_.action -notin @('remove-obsolete', 'absent-obsolete', 'preserve-binding', 'preserve-peer-binding', 'migrate-binding', 'preserve-profile') } | ForEach-Object { [ordered]@{ path = $_.path; sha256 = $_.sha256 } })
$manifest = [ordered]@{ schemaVersion = 2; version = (Get-Content -Raw -LiteralPath (Join-Path $source 'VERSION')).Trim(); scope = $Scope; runtime = $runtime; openCode = $openCode; installedAt = [DateTimeOffset]::UtcNow.ToString('o'); files = $entries }
[IO.Directory]::CreateDirectory($runtime) | Out-Null
[IO.File]::WriteAllText($manifestPath, ($manifest | ConvertTo-Json -Depth 10), [Text.UTF8Encoding]::new($false))
$result | ConvertTo-Json -Depth 10
